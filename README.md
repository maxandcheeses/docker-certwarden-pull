# certwarden-pull (Docker)

Pulls a certificate and its private key from [Cert Warden](https://www.certwarden.com/) on a schedule, checks them,
and writes them to a mounted folder for another container. Made for the
[Remote Keyfile](https://github.com/maxandcheeses/unraid-remote-keyfile) key server's web UI: it writes
`fullchain.pem` and `privkey.pem` (the usual names, as Let's Encrypt's), and the key server serves each new pair from
its next connection, with no restart. The file names are settings, so it works for other containers too.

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
| `COMBINED_FILE` | | also the key followed by the full chain in one file, for software that wants that (blank: none) |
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
