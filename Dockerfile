# certwarden-pull: pulls a certificate and key from Cert Warden on a schedule, into a mounted folder.
FROM python:3.13-alpine
ARG VERSION=dev
LABEL org.opencontainers.image.title="certwarden-pull" \
      org.opencontainers.image.description="Pulls a certificate and its key from Cert Warden on a schedule, for another container (such as the Remote Keyfile key server)" \
      org.opencontainers.image.source="https://github.com/maxandcheeses/docker-certwarden-pull" \
      org.opencontainers.image.version="$VERSION" \
      net.unraid.docker.icon="https://raw.githubusercontent.com/maxandcheeses/docker-certwarden-pull/main/icon-unraid.png"
RUN apk add --no-cache openssl tzdata \
 && install -d -m 755 /data \
 && install -d -m 700 /config
COPY certwarden-pull /usr/local/bin/certwarden-pull
RUN chmod 755 /usr/local/bin/certwarden-pull
# /data: what it writes (shared with the key server). /config: API keys saved with set-key (mount a folder there;
# not a VOLUME, so a forgotten mount is noticed by set-key instead of landing in an anonymous volume).
ENV DATA_DIR=/data CONFIG_DIR=/config
VOLUME /data
# Fails while the last pull failed or the written certificate has expired (see certwarden-pull health).
HEALTHCHECK --interval=5m --timeout=10s --start-period=2m CMD ["certwarden-pull", "health"]
# Starts as root only to make /data writable for RUN_UID (default 10001, the key server's user), then drops to it.
ENTRYPOINT ["certwarden-pull"]
CMD ["run"]
