# certwarden-pull (Docker)

<img src="icon.svg" alt="certwarden-pull icon" width="96">

Pulls a certificate and its private key from [Cert Warden](https://www.certwarden.com/) on a schedule, checks them,
and writes them to a mounted folder for another container. Made for the
[Remote Keyfile](https://github.com/maxandcheeses/unraid-remote-keyfile) key server's web UI: it writes
`fullchain.pem` and `privkey.pem` (the usual names, as Let's Encrypt's), and the key server serves each new pair from
its next connection, with no restart. The file names are settings, and it can also write other forms (the
certificate and chain apart, one combined PEM file, PKCS#12, fields in a JSON file), so it works for other containers
too: see *Output formats*.

Siblings: `unraid-certwarden-pull` (Unraid plugin), `proxmox-certwarden-pull` (Debian package),
`glinet-certwarden-pull` (GL.iNet KVM). The settings share their names.

## How it works

- At the times in `SCHEDULE` (cron, in the container's `TZ`), plus a random delay of up to `RANDOM_DELAY`, it
  downloads the certificate and the key from Cert Warden's API, one API key each.
- It refuses anything that wouldn't work, and then writes nothing:
  - a key that doesn't belong to the certificate
  - a certificate that doesn't cover every name in `NAMES`
  - a certificate that expires within `MIN_VALID_HOURS`
- It writes only when the certificate changed. Each file is replaced in one step (a new file renamed over the old
  one), so a reader never sees half a file. The private key is mode 600 and belongs to `RUN_UID` (10001, the key
  server's user, by default).
- Every pull is recorded in a state file beside the certificate (`certwarden-pull.json`): when it ran, what came of
  it, the certificate's fingerprint, names and expiry, and when the next pull is. No secrets.
- At start it pulls at once if it never has, if the last pull failed, or if a scheduled pull was missed while it
  was stopped (`RUN_ON_START`). After a failure it tries again after `RETRY_AFTER`.
- The health check fails while the last pull failed or the written certificate has expired.

## With the Remote Keyfile key server

Share one folder: certwarden-pull writes it, the key server reads it (`WEB_CERT`). See `compose.example.yaml`:

```yaml
services:
  keyserver:
    image: ghcr.io/maxandcheeses/remote-keyfile-keyserver:latest
    ports: ["8443:8443", "443:8444"]
    environment:
      SERVER_NAMES: "192.168.1.50"
      WEB_CERT: /web-cert/fullchain.pem   # its key: privkey.pem beside it (WEB_KEY)
    volumes:
      - ./data:/data
      - ./web-cert:/web-cert:ro     # the folder, not the file
  certwarden-pull:
    image: ghcr.io/maxandcheeses/certwarden-pull:latest
    restart: unless-stopped
    environment:
      CW_HOST: certwarden.lan
      CW_CERT: keyserver
      NAMES: keyserver.lan
      SCHEDULE: "0 5 * * *"
    volumes:
      - ./web-cert:/data
      - ./certwarden-pull:/config   # the API keys, set with set-key (below)
```

Then give it the two API keys:

```bash
docker exec -it certwarden-pull certwarden-pull set-key cert   # asks for the certificate's API key (not shown)
docker exec -it certwarden-pull certwarden-pull set-key key    # the private key's; then it pulls at once
```

Mount the **folder**, not the files: a new file replaces the old one by renaming, which a single-file bind mount
wouldn't see. The key is written before the certificate; if the key server catches the new key with the old
certificate, it keeps serving the previous pair until both match. Its API port (the Unraid servers) keeps its own
certificate; only its web UI uses this one, and its page then shows the certificate as managed from outside.

In Cert Warden: a certificate for the name you open the key server by, and an API key for the certificate and one
for its private key (each one's page, *API Keys*). If Cert Warden only lets in listed addresses, add the host
running this container.

## API keys

Three ways, the first found wins:

1. `CW_CERT_APIKEY` / `CW_KEY_APIKEY` in the environment. Simple, but anyone who can run `docker inspect` (or
   read the compose file) sees them.
2. `CW_CERT_APIKEY_FILE` / `CW_KEY_APIKEY_FILE`: files holding them, such as Docker secrets (read at start).
3. Saved with `set-key` in `/config` (mount a folder there): mode 600, readable only by the container's user,
   kept apart from the certificate folder (so the key server never sees them), and used from the next pull, with
   no restart. `set-key` asks for the key without showing it, or reads one line from stdin
   (`docker exec -i ... set-key cert < cert.apikey`); `set-key cert remove` deletes it.

Until both keys are there, each pull fails with a line saying how to set them (the container keeps running).

## Output formats

Set a `*_FILE` for each form you want (blank: none); one pull writes them all. Every one is made before any is
written, so a form that can't be made (a JSON file that isn't JSON, say) leaves all of them as they were. Each file is
replaced in one step; those holding the key get `KEY_MODE`. A changed output setting rewrites them at the next pull.

| Form | Setting | For example |
|---|---|---|
| full chain + key, two PEM files | `CERT_FILE`, `KEY_FILE` (the default) | nginx, Apache 2.4.8+, Traefik, Caddy, Home Assistant, the key server |
| the certificate alone, the chain alone | `LEAF_FILE`, `CHAIN_FILE` | older Apache (`SSLCertificateChainFile`), nginx's `ssl_trusted_certificate`, certbot's `cert.pem`/`chain.pem` |
| one PEM file with both | `COMBINED_FILE` (`COMBINED_ORDER`) | HAProxy, lighttpd, Cockpit (`cert-first`), Webmin, stunnel |
| PKCS#12 (.pfx, .p12) | `PFX_FILE` (`PFX_PASSWORD`, `PFX_NAME`, `PFX_LEGACY`) | Jellyfin, Emby, Plex, Windows/IIS, Java and Tomcat (keystore type PKCS12, alias `PFX_NAME`) |
| fields in a JSON file | `JSON_FILE` (`JSON_*_FIELD`, `JSON_ENCODING`) | an app's JSON config, a Kubernetes-style `tls.crt`/`tls.key` (base64) |

Some recipes:

```yaml
# HAProxy: one file, certificate first
COMBINED_FILE: haproxy.pem
COMBINED_ORDER: cert-first

# Jellyfin / Emby: PKCS#12 with a password (the password from a Docker secret)
CERT_FILE: ""
KEY_FILE: ""
PFX_FILE: jellyfin.pfx
PFX_PASSWORD_FILE: /run/secrets/pfx_password

# Plex, older Windows or Java 8: the older 3DES encryption they can read
PFX_FILE: plex.pfx
PFX_LEGACY: "yes"

# Into an existing JSON config, {"tls": {"cert": "...", "key": "..."}}, the rest of the file kept
JSON_FILE: config.json
JSON_CERT_FIELD: tls/cert
JSON_KEY_FIELD: tls/key

# Kubernetes-style secret data: base64 of the PEM text
JSON_FILE: tls.json
JSON_ENCODING: base64
JSON_CERT_FIELD: tls.crt
JSON_KEY_FIELD: tls.key
```

**JSON**: the fields are set inside the file, and anything else in it is kept (a new file holds only them). A name
with `/` is a field in an object (`tls/cert`), made if missing. A file that isn't a JSON object is never replaced: the
pull fails and says so. With `pem` the value is the PEM text as a string (`\n` line breaks in the JSON); with
`base64` it is that text base64-encoded. The file holds the private key, so it gets `KEY_MODE`; remember that whoever
else writes it then needs to be `RUN_UID`.

**PKCS#12**: the key, the certificate and its chain, under the name `PFX_NAME`. The password is never logged or put
in the state file; `status` shows only whether one is set. With no password, the file is still encrypted, with an
empty one, which most software accepts. Without `PFX_LEGACY` it uses AES-256 (OpenSSL 3's default), which older
Windows (before Server 2019) and Java 8 can't read.

## After a new certificate: other containers

Most software reads its certificate only at start. certwarden-pull can tell it, right after writing new files,
through the Docker socket (mount it):

```yaml
    environment:
      ON_CHANGE_EXEC: "emqx: emqx ctl pem_cache clean all"   # run a command in a container (EMQX: reload, no disconnects)
      ON_CHANGE_RESTART: scrypted                           # or restart containers (Scrypted, Homebridge...)
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
```

- Only after new files are written, never after a refused pull, and not when the certificate is unchanged.
- `ON_CHANGE_EXEC` runs first, then `ON_CHANGE_RESTART`. Each one's output goes to the log.
- If one fails (no such container, or a command exiting non-zero), the pull still counts as done: its files are
  written. The error is logged and shown in `status`, and they are all tried again at the next pull.
- It talks to the Docker Engine API itself (nothing added to the image). When `RUN_UID` isn't root, it keeps the
  socket's group (usually `docker`) after giving up root, and nothing else.
- Mounting the socket gives the container control of Docker on that host, as root. Leave these blank (the default)
  to keep the socket out.

## Settings

| Setting | Default | What |
|---|---|---|
| `CW_HOST` | (required) | Cert Warden's host name: the name on its own certificate, which is checked |
| `CW_PORT` | 4055 | Cert Warden's HTTPS port |
| `CW_PATH` | /certwarden | its base path |
| `CW_IP` | | connect to this address instead of looking `CW_HOST` up (the certificate is still checked against `CW_HOST`) |
| `CW_CA_FILE` | | the CA of Cert Warden's certificate, if it is your own (mount it); else the usual public CAs |
| `CW_CERT` | (required) | the certificate's name in Cert Warden |
| `CW_KEY` | `CW_CERT` | the private key's name in Cert Warden |
| `CW_CERT_APIKEY`, `CW_KEY_APIKEY` | | their API keys (see *API keys*); or `CW_CERT_APIKEY_FILE`, `CW_KEY_APIKEY_FILE`: files holding them |
| `CONFIG_DIR` | /config | where `set-key` saves the API keys (mount a folder there) |
| `NAMES` | | names the certificate must cover (spaces or commas; a wildcard certificate covers its subdomains) |
| `MIN_VALID_HOURS` | 24 | refuse a certificate that expires sooner |
| `SCHEDULE` | `0 5 * * *` | five cron fields (`*`, lists, ranges, steps), `@daily`, `@weekly`..., or `disabled` (pull only when asked) |
| `TZ` | UTC | the time zone `SCHEDULE` is read in, such as `America/New_York` |
| `RANDOM_DELAY` | 15m | up to this long after each scheduled time (`0`, `90s`, `15m`, `1h`) |
| `RETRY_AFTER` | 1h | after a failed pull, try again this soon (`0`: wait for the schedule) |
| `RUN_ON_START` | missed | `missed`: pull at start if it never has, the last pull failed, or a scheduled one was missed; `always`; `never` |
| `DATA_DIR` | /data | the mounted folder everything is written to |
| `CERT_FILE` | fullchain.pem | the certificate with its chain (mode 644; blank: none) |
| `KEY_FILE` | privkey.pem | its private key (`KEY_MODE`; blank: none) |
| `LEAF_FILE` | | the certificate alone, without its chain (mode 644; blank: none) |
| `CHAIN_FILE` | | the chain alone: the certificates after it (mode 644; blank: none) |
| `COMBINED_FILE` | | the key and the full chain in one PEM file (`KEY_MODE`; blank: none) |
| `COMBINED_ORDER` | key-first | `key-first` or `cert-first` (the full chain, then the key) |
| `PFX_FILE` | | a PKCS#12 file: key, certificate and chain (`KEY_MODE`; blank: none) |
| `PFX_PASSWORD` | | its password (blank: none); or `PFX_PASSWORD_FILE`: a file holding it (read at start) |
| `PFX_NAME` | `CW_CERT` | its friendly name (the alias, for Java) |
| `PFX_LEGACY` | no | `yes`: 3DES and SHA-1, for older Windows, Java 8 and Plex |
| `JSON_FILE` | | a JSON file to set the fields below in, keeping the rest (blank: none) |
| `JSON_CERT_FIELD` | cert | the field for the full chain (`a/b`: field `b` in object `a`; blank: none) |
| `JSON_KEY_FIELD` | key | the field for the private key (blank: none) |
| `JSON_CHAIN_FIELD`, `JSON_LEAF_FIELD` | | fields for the chain alone and for the certificate alone (blank: none) |
| `JSON_ENCODING` | pem | `pem`: the PEM text as a string; `base64`: the PEM text, base64-encoded |
| `ON_CHANGE_EXEC` | | after new files: `container: command` to run in another container; several split by `;` (quotes as in a shell) |
| `ON_CHANGE_RESTART` | | after new files: containers to restart (spaces or commas) |
| `DOCKER_SOCKET` | /var/run/docker.sock | where the Docker socket is mounted, for the two above |
| `STATE_FILE` | certwarden-pull.json | the record of the last pull |
| `KEY_MODE` | 600 | the mode of files holding the key (600 or 640) |
| `RUN_UID`, `RUN_GID` | 10001 | the user the files belong to (the key server's, by default); it starts as root only to hand them the folder |

## Commands

```bash
docker exec -it certwarden-pull certwarden-pull set-key cert   # save an API key (cert or key; asked, hidden)
docker exec certwarden-pull certwarden-pull pull      # pull now (the running scheduler does it, and says what came of it)
docker exec certwarden-pull certwarden-pull status    # settings (API keys shown only as set), the last pull, the next one
docker exec certwarden-pull certwarden-pull next 5    # the next scheduled times, to check SCHEDULE
docker logs certwarden-pull                           # every pull, by schedule or by hand
```

To try other settings without touching the running one, start a one-off container with them:
`docker run --rm -e ... -v ./web-cert:/data ghcr.io/maxandcheeses/certwarden-pull pull`.

## Development

```bash
python3 -m pyflakes certwarden-pull
shellcheck tests/smoke/run.sh tests/smoke/gen-certs.sh
tests/smoke/run.sh     # Docker, about a minute: against a mock Cert Warden, and with the key server if its source
                       # is beside this repo (../unraid-remote-keyfile, or KEYSERVER_DIR)
```

To release: set `VERSION` in `certwarden-pull`, commit, and push a tag `v<VERSION>`. The Release workflow runs the
smoke test, then publishes `ghcr.io/maxandcheeses/certwarden-pull:<VERSION>` and `:latest` (amd64 and arm64).

## License

[GPL-3.0](LICENSE)
