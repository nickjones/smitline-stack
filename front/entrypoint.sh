#!/bin/bash
# Starts the front layer next to upstream Smitline, all in one container:
#   upstream entrypoint (daemon + dashboard), the remote connector, oauth2-proxy, Caddy,
#   and cloudflared when CLOUDFLARE_TUNNEL_TOKEN is set.
# If any of the core processes stops, the container stops and Docker restarts it.
set -euo pipefail

UPSTREAM=${UPSTREAM_ENTRYPOINT:-/app/docker/entrypoint.sh}
CADDYFILE=${CADDYFILE:-/opt/front/Caddyfile}
APP_USER=${APP_USER-app}

# With a command (`docker run ... setup secrets`), run that smitline command and nothing else.
if [[ $# -gt 0 ]]; then
  exec "$UPSTREAM" "$@"
fi

fail() { echo "smitline-front: $*" >&2; exit 64; }

[[ -n "${SMITLINE_HOSTNAME:-}" ]] || fail 'set SMITLINE_HOSTNAME, such as smitline.example.com'
[[ "$SMITLINE_HOSTNAME" =~ ^[A-Za-z0-9.-]+$ ]] || fail 'SMITLINE_HOSTNAME must be a bare host name, with no scheme, port or path'
[[ -n "${GOOGLE_CLIENT_ID:-}" && -n "${GOOGLE_CLIENT_SECRET:-}" ]] || fail 'set GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET'
[[ -n "${ALLOWED_EMAILS:-}" ]] || fail 'set ALLOWED_EMAILS: the Google accounts that may sign in, comma-separated'

DATA=${SMITLINE_ROOT:-/data}
FRONT="$DATA/.front"
mkdir -p "$FRONT"
# Hand a fresh volume to the app user now (upstream does the same, but in parallel with
# the processes below, which would then find /data unreadable on the first start).
if [[ -n "$APP_USER" && "$(stat -c %U "$DATA")" != "$APP_USER" ]]; then
  chown -R "$APP_USER:$APP_USER" "$DATA"
  chmod 700 "$DATA"
fi
chmod 700 "$FRONT"

# Who may sign in: one address per line. Nobody else, whatever their domain.
tr ',' '\n' <<<"$ALLOWED_EMAILS" | tr -d ' \t\r' | tr '[:upper:]' '[:lower:]' | grep -v '^$' >"$FRONT/allowed-emails"

# The cookie secret signs sign-in sessions. Kept in the data volume, so restarts keep you signed in.
if [[ -z "${OAUTH2_COOKIE_SECRET:-}" ]]; then
  if [[ ! -s "$FRONT/cookie-secret" ]]; then
    python3 -c 'import secrets; print(secrets.token_hex(16))' >"$FRONT/cookie-secret"
  fi
  OAUTH2_COOKIE_SECRET=$(cat "$FRONT/cookie-secret")
fi
chmod 600 "$FRONT"/*
if [[ -n "$APP_USER" ]]; then chown -R "$APP_USER:$APP_USER" "$FRONT"; fi

# Smitline's public addresses. The process environment wins over /data/.env.
PUBLIC="https://$SMITLINE_HOSTNAME"
export SMITLINE_PUBLIC_URL="$PUBLIC" SMITLINE_CONNECTOR_URL="$PUBLIC"

as_app() {
  if [[ -n "$APP_USER" ]]; then
    setpriv --reuid="$APP_USER" --regid="$APP_USER" --init-groups env HOME="/home/$APP_USER" "$@"
  else
    "$@"
  fi
}

pids=()

# Upstream drops to the app user by itself.
"$UPSTREAM" &
pids+=($!)

OAUTH2_PROXY_PROVIDER=google \
OAUTH2_PROXY_CLIENT_ID="$GOOGLE_CLIENT_ID" \
OAUTH2_PROXY_CLIENT_SECRET="$GOOGLE_CLIENT_SECRET" \
OAUTH2_PROXY_COOKIE_SECRET="$OAUTH2_COOKIE_SECRET" \
OAUTH2_PROXY_COOKIE_NAME=_smitline_auth \
OAUTH2_PROXY_COOKIE_SECURE=true \
OAUTH2_PROXY_COOKIE_SAMESITE=lax \
OAUTH2_PROXY_COOKIE_EXPIRE="${SESSION_LIFETIME:-168h}" \
OAUTH2_PROXY_AUTHENTICATED_EMAILS_FILE="$FRONT/allowed-emails" \
OAUTH2_PROXY_REDIRECT_URL="$PUBLIC/oauth2/callback" \
OAUTH2_PROXY_HTTP_ADDRESS=127.0.0.1:4180 \
OAUTH2_PROXY_REVERSE_PROXY=true \
OAUTH2_PROXY_TRUSTED_PROXY_IPS=127.0.0.1/32 \
OAUTH2_PROXY_PROMPT=select_account \
OAUTH2_PROXY_UPSTREAMS=static://202 \
OAUTH2_PROXY_SKIP_PROVIDER_BUTTON=true \
OAUTH2_PROXY_SET_XAUTHREQUEST=true \
OAUTH2_PROXY_REQUEST_LOGGING=false \
  as_app "${OAUTH2_PROXY_BIN:-oauth2-proxy}" &
pids+=($!)

SMITLINE_HOSTNAME="$SMITLINE_HOSTNAME" as_app "${CADDY_BIN:-caddy}" run --config "$CADDYFILE" --adapter caddyfile &
pids+=($!)

if [[ -n "${CLOUDFLARE_TUNNEL_TOKEN:-}" ]]; then
  TUNNEL_TOKEN="$CLOUDFLARE_TUNNEL_TOKEN" as_app "${CLOUDFLARED_BIN:-cloudflared}" tunnel --no-autoupdate run &
  pids+=($!)
fi

# The remote connector refuses to start until its passphrase is set (setup page, or
# SMITLINE_CONNECTOR_PASSPHRASE). Keep trying, so setting it later needs no restart;
# it is not a core process, so it never takes the container down.
if [[ "${SMITLINE_CONNECTOR:-1}" != 0 ]]; then
  (
    while true; do
      as_app node "${CONNECTOR_SCRIPT:-/app/packages/mcp/src/remote.mjs}" || true
      sleep "${CONNECTOR_RETRY_SECONDS:-60}"
    done
  ) &
fi

status=0
wait -n "${pids[@]}" || status=$?
echo "smitline-front: a core process stopped (exit $status); stopping the container" >&2
# Nonzero even when it exited cleanly, so restart: on-failure brings the stack back too.
exit $(( status == 0 ? 1 : status ))
