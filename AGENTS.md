# AGENTS.md

Guidance for AI coding agents working in this repo: **certwarden-pull for Docker**. It pulls a certificate and its
key from the Cert Warden API on a schedule and writes them to a mounted folder, by default as `fullchain.pem` and
`privkey.pem`, for the Remote Keyfile key server's web UI (`WEB_CERT` there). See `README.md` for users. Siblings:
`unraid-certwarden-pull`, `proxmox-certwarden-pull`, `glinet-certwarden-pull`: keep setting names and behaviour in
step where they overlap.

## Layout

```
certwarden-pull          the tool (Python stdlib + the openssl CLI); the image's entrypoint
Dockerfile               python:3.13-alpine + openssl + tzdata
compose.example.yaml     beside the key server, sharing ./web-cert
tests/smoke/             run.sh (Docker), mock-certwarden.py (same as the siblings'), gen-certs.sh (test PKI)
```

## Rules

- Nothing site-specific in code, examples or tests: examples use `certwarden.lan`, `keyserver.lan`, `192.168.1.x`;
  tests use `.test` names.
- API keys: `api_key()` is the only reader: `CW_*_APIKEY`, else `*_FILE` (read at start, while root, then cached),
  else `CONFIG_DIR` (`set-key` writes it, mode 600 in a 700 folder, re-read on every pull). Never log or print them
  or put them in the state file; `status` says only where each comes from. `openssl()` strips them from its env.
  A missing key fails the pull with how to set it; it must never stop the container.
- Never write anything that failed `check()`. Every output file is written by `write_file` (temp file in the same
  folder, fsync, rename), key files with `KEY_MODE`, the key before the certificate, the combined file last.
- The container starts as root only to chown `DATA_DIR` (and our own files in it, never anything else there) to
  `RUN_UID`/`RUN_GID`, then drops. `status`, `health` and `next` never chown.
- `run` (PID 1) is the only process that pulls inside the container: `pull` from `docker exec` sends it SIGUSR1 and
  waits for the state file (`trigger` "by hand" and `next_run_at` set) to print the result. That keeps every pull in
  the container's log and never two at once. A `pull` with no scheduler running (a one-off `docker run ... pull`)
  pulls itself; the flock in /tmp guards that case.
- TLS: `VERIFY_X509_STRICT` is cleared on purpose, so a home-made CA without key usage works as it does with curl
  in the siblings. The chain and `CW_HOST` are still checked, also when connecting to `CW_IP`.
- New setting: read and check it in `settings()`, show it in `status` if useful, add it to the README table.

## Checks before finishing

```bash
python3 -m pyflakes certwarden-pull
shellcheck tests/smoke/run.sh tests/smoke/gen-certs.sh
tests/smoke/run.sh     # must end "smoke test passed"
```

The smoke test waits with `until_ok`, never fixed sleeps. With the key server's source beside this repo it also
checks the key server serves each pulled pair at once (`WEB_CERT`); keep that part working.
