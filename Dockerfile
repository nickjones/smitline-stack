# Smitline as a self-contained server app: the unmodified upstream image, plus
#   - Caddy: the only listener (port 8080), routing and header rewrites
#   - oauth2-proxy: Google sign-in for the dashboard and setup page
#   - cloudflared (already in the upstream image): an optional named tunnel
#
# Pin every version. Bump SMITLINE_VERSION on purpose, then run test/smoke.sh.
ARG SMITLINE_VERSION=0.3.20
ARG CADDY_VERSION=2.11.9
ARG OAUTH2_PROXY_VERSION=v7.15.6

FROM caddy:${CADDY_VERSION} AS caddy
FROM quay.io/oauth2-proxy/oauth2-proxy:${OAUTH2_PROXY_VERSION} AS oauth2proxy

FROM ghcr.io/kaelorlabs/smitline:${SMITLINE_VERSION}
COPY --from=caddy /usr/bin/caddy /usr/local/bin/caddy
COPY --from=oauth2proxy /bin/oauth2-proxy /usr/local/bin/oauth2-proxy
COPY front/ /opt/front/
COPY test/ /opt/front/test/
RUN chmod 755 /opt/front/entrypoint.sh

ENV FRONT_PORT=8080
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD python -c "import urllib.request,sys; urllib.request.urlopen('http://127.0.0.1:8080/healthz', timeout=4)" || exit 1

# -g: a stop signal reaches every process, so calls in progress get smitline's shutdown grace.
ENTRYPOINT ["/usr/bin/tini", "-g", "--", "/opt/front/entrypoint.sh"]
