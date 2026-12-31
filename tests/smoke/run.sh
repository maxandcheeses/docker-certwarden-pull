#!/bin/bash
# Smoke test: the image against a mock Cert Warden (Docker, about a minute). With the Remote Keyfile key server's
# source beside this repo (or KEYSERVER_DIR), also checks that the key server serves what was pulled, at once.
set -euo pipefail
cd "$(dirname "$0")/../.."
REPO=$PWD
KEYSERVER_DIR=${KEYSERVER_DIR:-$REPO/../unraid-remote-keyfile/keyserver}
T=cwp-smoke NET=cwp-smoke-net PKI=cwp-smoke-pki OUT=cwp-smoke-out OUT2=cwp-smoke-out2 CFG=cwp-smoke-cfg IMG=cwp-smoke:test
fails=0

cleanup() {
  docker rm -f $T-mock $T-pull $T-ks $T-cfg $T-target >/dev/null 2>&1 || true
  docker network rm $NET >/dev/null 2>&1 || true
  docker volume rm $PKI $OUT $OUT2 $CFG >/dev/null 2>&1 || true
}
trap cleanup EXIT
cleanup

ok() { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; fails=$((fails + 1)); }
expect() {  # description pattern output
  if grep -qE -- "$2" <<<"$3"; then ok "$1"; else bad "$1" "expected /$2/, got: $(head -c 400 <<<"$3")"; fi
}
is() { local d=$1; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
until_ok() {  # description command...: up to 30 s
  local d=$1; shift
  for _ in $(seq 60); do "$@" >/dev/null 2>&1 && { ok "$d"; return 0; }; sleep 0.5; done
  bad "$d"
}

ENV=(-e CW_HOST=certwarden.test -e CW_CA_FILE=/smoke/pki/ca.crt -e CW_CERT=node -e CW_CERT_APIKEY=smoke-cert-key
     -e CW_KEY_APIKEY=smoke-privkey-key -e NAMES=node.smoke.test -e "SCHEDULE=0 5 * * *" -e RANDOM_DELAY=0 -e RETRY_AFTER=0)
X() { docker exec "$T-pull" certwarden-pull "$@" 2>&1; }      # a command in the running container (pull: by its scheduler)
R() { docker run --rm --network $NET "${ENV[@]}" -v $PKI:/smoke:ro -v $OUT:/data "$@" $IMG pull 2>&1 || true; }   # one-off, other settings
serve() {  # scenario: what the mock hands out from now on
  docker exec $T-mock sh -c "cp /smoke/pki/$1/fullchain.pem /smoke/mock/certificates/node.pem && cp /smoke/pki/$1/privkey.pem /smoke/mock/privatekeys/node.pem"
}
fp_of() { docker exec $T-pull sh -c "openssl x509 -noout -fingerprint -sha256 -in $1 | cut -d= -f2"; }
written() { fp_of /data/fullchain.pem; }
requests() { docker exec $T-mock sh -c 'wc -l < /smoke/mock/requests.log'; }

echo "== building"
docker build -q -t $IMG . >/dev/null
docker network create $NET >/dev/null
docker volume create $PKI >/dev/null; docker volume create $OUT >/dev/null
docker run --rm -v $PKI:/smoke -v "$REPO/tests/smoke:/t:ro" --entrypoint sh $IMG -c \
  'apk add -q --no-cache bash >/dev/null && bash /t/gen-certs.sh'
docker run -d --name $T-mock --network $NET --network-alias certwarden.test -v $PKI:/smoke -v "$REPO/tests/smoke:/t:ro" \
  --entrypoint python3 $IMG /t/mock-certwarden.py >/dev/null
until_ok "mock Cert Warden is up" docker exec $T-mock test -f /smoke/mock/ready
serve good
GOOD=$(docker exec $T-mock sh -c "openssl x509 -noout -fingerprint -sha256 -in /smoke/pki/good/fullchain.pem | cut -d= -f2")
RENEWED=$(docker exec $T-mock sh -c "openssl x509 -noout -fingerprint -sha256 -in /smoke/pki/renewed/fullchain.pem | cut -d= -f2")

echo "== first start: pulls at once"
docker run -d --name $T-pull --network $NET "${ENV[@]}" -v $PKI:/smoke:ro -v $OUT:/data $IMG >/dev/null
until_ok "the first pull wrote fullchain.pem" docker exec $T-pull test -s /data/fullchain.pem
until_ok "...and recorded it" sh -c "docker exec $T-pull cat /data/certwarden-pull.json | grep -q '\"result\": \"written\"'"
is "fullchain.pem holds the good certificate" [ "$(written)" = "$GOOD" ]
expect "fullchain.pem: the full chain, no key" "^-----BEGIN CERTIFICATE-----.*CERTIFICATE.*CERTIFICATE-----$" \
  "$(docker exec $T-pull cat /data/fullchain.pem | tr -d '\n')"
expect "privkey.pem: only the key" "^-----BEGIN PRIVATE KEY-----[A-Za-z0-9+/=]*-----END PRIVATE KEY-----$" "$(docker exec $T-pull cat /data/privkey.pem | tr -d '\n')"
expect "both belong to 10001 (the key server's user): fullchain 644, privkey 600" "^10001 10001 644 10001 10001 600$" \
  "$(docker exec $T-pull stat -c '%u %g %a' /data/fullchain.pem /data/privkey.pem | tr '\n' ' ' | sed 's/ $//')"
expect "no combined file by default" "^no$" "$(docker exec $T-pull sh -c 'ls /data/*.pem | grep -qv -e fullchain -e privkey && echo yes || echo no')"
expect "the process runs as 10001" "^10001$" "$(docker exec $T-pull sh -c 'stat -c %u /proc/1')"
expect "the state file has no secrets" "^0$" "$(docker exec $T-pull grep -c -e smoke-cert-key -e smoke-privkey-key -e 'PRIVATE' /data/certwarden-pull.json || true)"
expect "health: ok" "^ok: written" "$(X health)"
expect "the log names the next pull" "next pull 20" "$(docker logs $T-pull 2>&1)"

echo "== pulls by hand"
expect "the same certificate again: unchanged" "unchanged: node" "$(X pull)"
expect "a by-hand pull shows in the container's log too" "unchanged: node .*\(by hand\)" "$(docker logs $T-pull 2>&1)"
serve renewed
expect "a renewed certificate is written" "^written: node.smoke.test, alt.smoke.test" "$(X pull)"
is "...fullchain.pem now holds it" [ "$(written)" = "$RENEWED" ]

echo "== refused: nothing is written"
serve wrongsan
expect "a certificate for other names" "doesn't cover node.smoke.test \(it names other.smoke.test\)" "$(X pull || true)"
is "...fullchain.pem unchanged" [ "$(written)" = "$RENEWED" ]
expect "...health fails" "last pull failed" "$(X health || true)"
expect "...status shows it" "result|failed: the certificate doesn't cover" "$(X status)"
serve mismatch
expect "a key that doesn't match" "doesn't belong to the certificate" "$(X pull || true)"
serve expiring
expect "a certificate about to expire" "expires within 24 hours" "$(X pull || true)"
serve good
expect "a wrong API key" "HTTP 401 \(wrong API key\)" "$(R -e CW_CERT_APIKEY=nope)"
expect "an untrusted Cert Warden" "isn't trusted" "$(R -e CW_CA_FILE=)"
is "...fullchain.pem still unchanged after all that" [ "$(written)" = "$RENEWED" ]

echo "== connecting"
MOCK_IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" $T-mock)
expect "CW_IP: connect to an address, check the name" "wrote node" "$(R -e CW_HOST=pinned.certwarden.test -e "CW_IP=$MOCK_IP")"
expect "API keys from files (CW_*_APIKEY_FILE)" "unchanged: node" "$(R -e CW_CERT_APIKEY= -e CW_KEY_APIKEY= \
  -e CW_CERT_APIKEY_FILE=/smoke/mock/certificates/node.apikey -e CW_KEY_APIKEY_FILE=/smoke/mock/privatekeys/node.apikey)"
expect "a by-hand pull in the container" "^unchanged: node" "$(X pull)"
expect "health is ok again" "^ok: unchanged" "$(X health)"

echo "== restarts"
n=$(requests)
docker restart $T-pull >/dev/null
until_ok "after a restart it waits for the schedule" sh -c "docker logs --since 30s $T-pull 2>&1 | grep -q 'next pull'"
is "...without pulling" [ "$(requests)" = "$n" ]
serve wrongsan
X pull >/dev/null 2>&1 || true
serve good
docker restart $T-pull >/dev/null
until_ok "a restart after a failed pull pulls at once" sh -c "docker logs --since 30s $T-pull 2>&1 | grep -q '(last pull failed)'"
docker restart $T-pull >/dev/null
expect "a pull asked right after a restart is not lost (it waits for the scheduler)" "^unchanged: node" "$(X pull)"

echo "== settings"
C() { docker run --rm "${ENV[@]}" -v $PKI:/smoke:ro "$@" 2>&1 || true; }   # a one-off command
expect "next: the schedule's next times" "05:00:00.*05:00:00" "$(C $IMG next 2 | tr '\n' ' ')"
expect "a bad SCHEDULE is refused" "SCHEDULE: 5 cron fields" "$(C -e 'SCHEDULE=0 5 *' $IMG next)"
expect "a missing API key: status says how to set it" "private key API key: no API key for the private key yet: set it with" "$(C -e CW_KEY_APIKEY= $IMG status)"
expect "status never shows the API keys" "^[^s]*$|API keys set" "$(X status | grep -c smoke- || true)"
expect "COMBINED_FILE only: a one-off pull" "wrote node" "$(R -e CERT_FILE= -e KEY_FILE= -e COMBINED_FILE=web.pem -e STATE_FILE=other.json)"
expect "COMBINED_FILE: key first, then the full chain, mode 600" "^-----BEGIN PRIVATE KEY-----.*CERTIFICATE.*CERTIFICATE.*600$" \
  "$(docker exec $T-pull sh -c 'cat /data/web.pem; stat -c %a /data/web.pem' | tr -d '\n')"

echo "== output formats"
D() { docker exec $T-pull sh -c "$1" 2>&1; }   # a shell command beside the written files
expect "a folder it can't write in: an error, not a crash" "ERROR can't write in /data/ro as uid 10001.*the files are unchanged" \
  "$(D 'mkdir -m 755 /data/ro'; R -e CERT_FILE=ro/fullchain.pem -e KEY_FILE=ro/privkey.pem -e STATE_FILE=ro.json)"
D 'mkdir -p /data/fmt && chown 10001:10001 /data/fmt && printf "{\"keep\": 1, \"tls\": {\"other\": \"x\"}}\n" > /data/fmt/app.json && printf "[1]\n" > /data/fmt/bad.json'
FMT=(-e CERT_FILE=fmt/fullchain.pem -e KEY_FILE=fmt/privkey.pem -e LEAF_FILE=fmt/cert.pem -e CHAIN_FILE=fmt/chain.pem
     -e COMBINED_FILE=fmt/haproxy.pem -e COMBINED_ORDER=cert-first -e PFX_FILE=fmt/web.pfx -e PFX_PASSWORD=smoke-pfx-pass
     -e JSON_FILE=fmt/app.json -e JSON_CERT_FIELD=tls/cert -e JSON_KEY_FIELD=tls/key -e JSON_CHAIN_FIELD=tls/chain
     -e STATE_FILE=fmt/state.json)
expect "all formats at once: a one-off pull" "wrote node .*fmt/privkey.pem, fmt/cert.pem, fmt/chain.pem, fmt/fullchain.pem, fmt/haproxy.pem, fmt/web.pfx, fmt/app.json" "$(R "${FMT[@]}")"
expect "LEAF_FILE: the certificate alone" "^1 $GOOD$" "$(D 'grep -c BEGIN /data/fmt/cert.pem; openssl x509 -noout -fingerprint -sha256 -in /data/fmt/cert.pem | cut -d= -f2' | tr '\n' ' ' | sed 's/ $//')"
expect "CHAIN_FILE: the CA after it, not the certificate" "^Smoke Test CA$" "$(D 'openssl x509 -noout -subject -nameopt multiline -in /data/fmt/chain.pem | sed -n "s/ *commonName *= //p"')"
expect "COMBINED_ORDER=cert-first: the chain, then the key" "^-----BEGIN CERTIFICATE-----.*CERTIFICATE-----.*-----BEGIN PRIVATE KEY-----.*KEY-----$" "$(D 'cat /data/fmt/haproxy.pem' | tr -d '\n')"
expect "PFX_FILE: opens with PFX_PASSWORD, holds the certificate, mode 600" "^$GOOD 600$" \
  "$(D 'openssl pkcs12 -in /data/fmt/web.pfx -passin pass:smoke-pfx-pass -nokeys -clcerts | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2; stat -c %a /data/fmt/web.pfx' | tr '\n' ' ' | sed 's/ $//')"
is "...and its key matches" [ "$(D 'openssl pkcs12 -in /data/fmt/web.pfx -passin pass:smoke-pfx-pass -nocerts -nodes | openssl pkey -pubout')" = "$(D 'openssl pkey -pubout -in /data/fmt/privkey.pem')" ]
JQ="import json,sys; d=json.load(open('/data/fmt/app.json')); t=d['tls']"
expect "JSON_FILE: merged into the file, the rest kept, PEM text with line breaks" "^1 x True True True$" \
  "$(D "python3 -c \"$JQ; print(d['keep'], t['other'], t['cert']==open('/data/fmt/fullchain.pem').read(), t['key'].startswith('-----BEGIN PRIVATE KEY-----\n'), t['chain']==open('/data/fmt/chain.pem').read())\"")"
expect "the PFX password is not in the state file" "^0$" "$(D 'cat /data/fmt/state.json' | grep -c -e smoke-pfx-pass -e smoke-cert-key || true)"
expect "a second pull reads every format back: unchanged" "unchanged: node" "$(R "${FMT[@]}")"
expect "PKCS#12 and JSON alone (no PEM files) also read back" "unchanged: node" "$(R -e CERT_FILE= -e KEY_FILE= -e PFX_FILE=fmt/web.pfx \
  -e PFX_PASSWORD=smoke-pfx-pass -e JSON_FILE=fmt/app.json -e JSON_CERT_FIELD=tls/cert -e JSON_KEY_FIELD=tls/key -e JSON_CHAIN_FIELD=tls/chain \
  -e STATE_FILE=fmt/state2.json; R -e CERT_FILE= -e KEY_FILE= -e PFX_FILE=fmt/web.pfx -e PFX_PASSWORD=smoke-pfx-pass -e JSON_FILE=fmt/app.json \
  -e JSON_CERT_FIELD=tls/cert -e JSON_KEY_FIELD=tls/key -e JSON_CHAIN_FIELD=tls/chain -e STATE_FILE=fmt/state2.json)"
expect "a changed output setting rewrites the files" "wrote node" "$(R "${FMT[@]}" -e COMBINED_ORDER=key-first)"
expect "a new PFX_PASSWORD: the old file doesn't open, so it is rewritten" "wrote node" "$(R "${FMT[@]}" -e COMBINED_ORDER=key-first -e PFX_PASSWORD=other-pass)"
expect "PFX_LEGACY=yes, no password: 3DES, which old Windows and Java read" "pbeWithSHA1And3-KeyTripleDES-CBC" \
  "$(R -e CERT_FILE= -e KEY_FILE= -e PFX_FILE=fmt/legacy.pfx -e PFX_LEGACY=yes -e STATE_FILE=fmt/state3.json >/dev/null; D 'openssl pkcs12 -in /data/fmt/legacy.pfx -passin pass: -info -noout 2>&1')"
expect "JSON_ENCODING=base64: base64 of the PEM text, flat fields" "^True True$" \
  "$(R -e CERT_FILE= -e KEY_FILE= -e JSON_FILE=fmt/k8s.json -e JSON_ENCODING=base64 -e JSON_CERT_FIELD=tls.crt -e JSON_KEY_FIELD=tls.key \
     -e STATE_FILE=fmt/state4.json >/dev/null; D "python3 -c \"import json,base64; d=json.load(open('/data/fmt/k8s.json')); \
print(base64.b64decode(d['tls.crt']).decode()==open('/data/fmt/fullchain.pem').read(), base64.b64decode(d['tls.key']).startswith(b'-----BEGIN PRIVATE KEY'))\"")"
expect "a JSON file that isn't an object is left alone, and nothing is written" "not an object.*the files are unchanged" \
  "$(R -e CERT_FILE=fmt/new.pem -e KEY_FILE= -e JSON_FILE=fmt/bad.json -e STATE_FILE=fmt/state5.json)"
is "...not even the other files" D '! test -e /data/fmt/new.pem && grep -qx "\[1\]" /data/fmt/bad.json'
expect "two settings naming one file are refused" "fullchain.pem is named by two settings" "$(R -e LEAF_FILE=fullchain.pem)"
expect "status shows the formats, never the PFX password" "PKCS#12: name node, password set \(PFX_PASSWORD\).*JSON \(pem\): tls/cert = full chain" \
  "$(C "${FMT[@]}" $IMG status | tr '\n' ' ')"

echo "== after a new certificate: other containers (Docker socket)"
SOCK=${DOCKER_SOCK:-/var/run/docker.sock}
docker run -d --name $T-target --entrypoint sleep $IMG 3600 >/dev/null
started() { docker inspect -f '{{.State.StartedAt}}' $T-target; }
H() { R -v "$SOCK:/var/run/docker.sock" -e STATE_FILE="$1/state.json" -e CERT_FILE="$1/fullchain.pem" -e KEY_FILE="$1/privkey.pem" "${@:2}"; }
out=$(H hook1 -e "ON_CHANGE_EXEC=$T-target: touch /tmp/hooked; $T-target: echo cache cleared")
expect "ON_CHANGE_EXEC: runs in the container after writing (as uid 10001, through the socket's group)" "wrote node.*ran in $T-target: touch /tmp/hooked.*ran in $T-target: echo cache cleared: cache cleared" "$(tr '\n' ' ' <<<"$out")"
is "...the command really ran there" docker exec $T-target test -f /tmp/hooked
out=$(H hook1 -e "ON_CHANGE_EXEC=$T-target: touch /tmp/hooked2")
# shellcheck disable=SC2016  # $1 is the inner bash's
is "...not again when the certificate is unchanged" bash -c '[[ $1 == *"unchanged: node"* && $1 != *"ran in"* ]]' _ "$out"
is "...(nothing ran)" docker exec $T-target sh -c '! test -e /tmp/hooked2'
expect "a missing container: the files are still written, the error is logged" "wrote node.*ERROR after the new certificate: $T-nope: no such container \(trying again at the next pull\)" \
  "$(H hook2 -e "ON_CHANGE_EXEC=$T-nope: true" | tr '\n' ' ')"
expect "...status shows it" "after the last change: .*FAILED: $T-nope: no such container" "$(D 'cat /data/hook2/state.json'; C -v $OUT:/data -e STATE_FILE=hook2/state.json -e "ON_CHANGE_EXEC=$T-nope: true" $IMG status | tr '\n' ' ')"
expect "...and it is tried again at the next pull, although unchanged" "unchanged: node.*ran in $T-target: true" "$(H hook2 -e "ON_CHANGE_EXEC=$T-target: true" | tr '\n' ' ')"
expect "a command that fails: its exit code" "ERROR after the new certificate: $T-target: sh -c 'echo nope; exit 3' exited 3: nope" \
  "$(H hook3 -e "ON_CHANGE_EXEC=$T-target: sh -c 'echo nope; exit 3'")"
before=$(started)
expect "ON_CHANGE_RESTART: restarts the container" "wrote node.*restarted $T-target" "$(H hook4 -e ON_CHANGE_RESTART=$T-target | tr '\n' ' ')"
is "...it really restarted" [ "$(started)" != "$before" ]
expect "no socket mounted: says how to mount it" "can't use the Docker socket /var/run/docker.sock: .*mount it" \
  "$(R -e STATE_FILE=hook5/state.json -e CERT_FILE=hook5/fullchain.pem -e KEY_FILE=hook5/privkey.pem -e ON_CHANGE_RESTART=$T-target)"
expect "a bad ON_CHANGE_EXEC is refused" "ON_CHANGE_EXEC: container: command" "$(C -e 'ON_CHANGE_EXEC=just a command' $IMG status)"

echo "== API keys set with set-key (no keys in the environment)"
docker volume create $CFG >/dev/null; docker volume create $OUT2 >/dev/null
NOKEYS=()   # ENV without the two API keys (and the -e before each)
for ((i = 0; i < ${#ENV[@]}; i += 2)); do case ${ENV[i+1]} in CW_CERT_APIKEY=*|CW_KEY_APIKEY=*) ;; *) NOKEYS+=("${ENV[i]}" "${ENV[i+1]}") ;; esac; done
docker run -d --name $T-cfg --network $NET "${NOKEYS[@]}" -v $PKI:/smoke:ro -v $OUT2:/data -v $CFG:/config $IMG >/dev/null
until_ok "without keys it keeps running and says how to set them" sh -c "docker logs $T-cfg 2>&1 | grep -q 'no API key for the certificate yet: set it with: docker exec -it <container> certwarden-pull set-key cert'"
is "...and is still up" [ "$(docker inspect -f '{{.State.Running}}' $T-cfg)" = true ]
expect "status: the keys are not set" "certificate API key: no API key" "$(docker exec $T-cfg certwarden-pull status)"
expect "set-key cert (from stdin)" "saved the certificate's API key in /config/cert.apikey.*now the private key's: certwarden-pull set-key key" \
  "$(echo smoke-cert-key | docker exec -i $T-cfg certwarden-pull set-key cert 2>&1 | tr '\n' ' ')"
expect "set-key key: then pulls at once, through the running scheduler" "pulling with it now.*written: node.smoke.test" \
  "$(echo smoke-privkey-key | docker exec -i $T-cfg certwarden-pull set-key key 2>&1 | tr '\n' ' ')"
expect "...which is in the container's log" "wrote node .*\(by hand\)" "$(docker logs $T-cfg 2>&1)"
expect "the saved keys belong to 10001, mode 600, in a 700 folder" "^10001 600 10001 600 10001 700$" \
  "$(docker exec $T-cfg stat -c '%u %a' /config/cert.apikey /config/key.apikey /config | tr '\n' ' ' | sed 's/ $//')"
expect "status: where each key comes from" "certificate API key: set \(/config/cert.apikey\)" "$(docker exec $T-cfg certwarden-pull status)"
expect "an empty key is refused" "nothing saved" "$(echo | docker exec -i $T-cfg certwarden-pull set-key cert 2>&1 || true)"
expect "a key in the environment wins, and set-key says so" "CW_CERT_APIKEY is set in the container's environment" \
  "$(echo x | docker exec -i -e CW_CERT_APIKEY=smoke-cert-key $T-pull certwarden-pull set-key cert 2>&1 || true)"
expect "...and warns when /config isn't a mounted folder" "is not a mounted folder" \
  "$(echo x | docker exec -i -e CW_CERT_APIKEY=smoke-cert-key $T-pull certwarden-pull set-key cert 2>&1 || true)"
expect "set-key cert remove" "removed the certificate's API key" "$(docker exec $T-cfg certwarden-pull set-key cert remove)"
expect "...then a pull says it is missing" "no API key for the certificate yet" "$(docker exec $T-cfg certwarden-pull pull 2>&1 || true)"

if [ -f "$KEYSERVER_DIR/keyserver.py" ]; then
  echo "== with the key server (WEB_CERT)"
  docker build -q -t $T-ks:test "$KEYSERVER_DIR" >/dev/null
  docker run -d --name $T-ks --network $NET -e SERVER_NAMES=keyserver.test -e WEB_CERT=/web-cert/fullchain.pem \
    -v $OUT:/web-cert:ro $T-ks:test >/dev/null
  served() { docker exec $T-pull sh -c "echo | openssl s_client -connect $T-ks:8444 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2"; }
  until_ok "the key server serves fullchain.pem + privkey.pem on its web UI" sh -c "[ \"\$(docker exec $T-pull sh -c \"echo | openssl s_client -connect $T-ks:8444 2>/dev/null | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2\")\" = '$GOOD' ]"
  expect "...and says so at start" "web UI certificate: node.smoke.test.*from WEB_CERT /web-cert/fullchain.pem" "$(docker logs $T-ks 2>&1)"
  expect "...its API port keeps its own certificate" "CN ?= ?keyserver.test" \
    "$(docker exec $T-pull sh -c "echo | openssl s_client -connect $T-ks:8443 2>/dev/null | openssl x509 -noout -subject")"
  serve renewed
  X pull >/dev/null
  is "a new pull is served from the next connection, no restart" [ "$(served)" = "$RENEWED" ]
  expect "the key server's web-cert command refuses (WEB_CERT manages it)" "comes from WEB_CERT" \
    "$(docker exec $T-ks keyserver web-cert remove 2>&1 || true)"
else
  echo "== key server source not found at $KEYSERVER_DIR: skipping the WEB_CERT checks"
fi

echo
if [ "$fails" != 0 ]; then echo "smoke test: $fails failure(s)"; docker logs $T-pull 2>&1 | tail -n 20; exit 1; fi
echo "smoke test passed"
