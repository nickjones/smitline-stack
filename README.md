# smitline-stack

[Smitline](https://github.com/kaelorlabs/smitline) packaged as a self-contained server app for a homelab: one container on a normal Docker network, behind your own reverse proxy, with Google sign-in. It is built **on top of the unmodified upstream image**, so upgrading means changing one version number.

```text
 at home:  browser ──► HAProxy (TLS, *.joneshome.us) ──┐
 away:     browser ──► Cloudflare ──► tunnel ──────────┤
 SignalWire, Claude ─► Cloudflare ──► tunnel ──────────┤
                                                       ▼
 ┌─ container: smitline ─────────────────────────────────────────────────────────┐
 │  Caddy :8080  (the only listener)                                              │
 │   /twilio/*, /healthz          ─► phone gateway   127.0.0.1:8766   public      │
 │   /mcp, /oauth/*, /.well-known ─► connector        127.0.0.1:8767   public      │
 │   /oauth2/*                    ─► oauth2-proxy     127.0.0.1:4180   Google      │
 │   everything else              ─► Google sign-in, then                          │
 │                                     dashboard      127.0.0.1:8095               │
 │                                     setup page     127.0.0.1:8096               │
 │  control API 127.0.0.1:8765: never routed                                       │
 └────────────────────────────────────────────────────────────────────────────────┘
```

| Path | Who uses it | What protects it |
| --- | --- | --- |
| `/twilio/*`, `/healthz` | SignalWire, for every call | Smitline checks SignalWire's signature on each webhook and a one-time token on each audio stream |
| `/mcp`, `/oauth/*`, `/.well-known/*` | Claude (desktop, web, phone) placing calls for you | Smitline's own OAuth sign-in; every new agent must be approved with your owner passphrase |
| everything else | You, in a browser | Google sign-in, limited to `ALLOWED_EMAILS`; changes must come from a page on this site |

Calls work from anywhere without a VPN: SignalWire and Claude come in through the tunnel, and handing a call to you rings your mobile over the phone network.

**Not included:** meetings (Zoom/Teams/Meet). They start sibling containers on the host network, which does not fit this layout, so the Docker socket is left out on purpose. That also means smitline gets no control of your Docker host.

## Files

| File | What it is |
| --- | --- |
| `Dockerfile` | Upstream image + Caddy + oauth2-proxy, all versions pinned |
| `front/Caddyfile` | Routing, header rewrites, cross-site protection |
| `front/entrypoint.sh` | Starts everything; stops the container if a core process dies |
| `compose.yaml` | The service, on HAProxy's network, reusing your existing `smitline` volume |
| `.env.example` | The settings this stack needs |
| `test/smoke.py` | Checks the routing and sign-in rules; run it after every upgrade |

## Setup

### 1. Retire the old container

The new one uses the same name and the same `smitline` volume, so your keys, contacts and call history carry over.

```bash
docker stop smitline && docker rm smitline
```

If you never created a volume called `smitline`, delete the `external: true` line in `compose.yaml`.

### 2. Google sign-in

In [Google Cloud Console](https://console.cloud.google.com/):

1. Create a project (for example `smitline`).
2. **APIs & Services > OAuth consent screen**: user type **External**, app name `Smitline`, your email as support and developer contact. The default scopes (email, profile) are all it needs. While the app is in **Testing**, only the test users you list can sign in, so add your own Google account there. That is a second allow-list on top of `ALLOWED_EMAILS`.
3. **APIs & Services > Credentials > Create credentials > OAuth client ID**: type **Web application**, authorized redirect URI `https://smitline.joneshome.us/oauth2/callback`. No JavaScript origins.
4. Copy the client ID and secret into `.env`.

### 3. Cloudflare tunnel

In the Cloudflare dashboard, **Zero Trust > Networks > Tunnels > Create a tunnel** (type Cloudflared):

1. Name it `smitline` and copy the token from the install command into `CLOUDFLARE_TUNNEL_TOKEN` in `.env`. You don't need to install anything; the container runs cloudflared itself.
2. Add a **public hostname**: `smitline.joneshome.us`, service type **HTTP**, URL `localhost:8080`. Cloudflare creates the public DNS record.

Don't put a Cloudflare Access policy on it: sign-in happens in the container, and Access would block SignalWire and Claude. If a security feature such as Bot Fight Mode is on for the zone, check that it doesn't challenge `/twilio/*` (calls would fail to connect).

### 4. Build and start

```bash
cp .env.example .env    # fill it in
docker compose build
docker compose up -d
docker compose logs -f  # look for "daemon listening", "connector listening", "serving initial configuration"
docker exec smitline python /opt/front/test/smoke.py
```

Set `name:` under `networks.proxy` in `compose.yaml` to the network your HAProxy container is on.

### 5. At home: HAProxy and BIND

Point the name at HAProxy for LAN clients, so browsing at home doesn't go out to Cloudflare and back. In BIND:

```text
smitline    IN  A   <HAProxy's address>
```

In HAProxy, alongside your other sites:

```haproxy
frontend https
    acl host_smitline hdr(host) -i smitline.joneshome.us
    use_backend smitline if host_smitline

backend smitline
    option forwardfor
    http-request set-header X-Forwarded-Proto https
    timeout tunnel 1h            # live call listening streams stay open
    server smitline smitline:8080 check resolvers docker init-addr libc,none
```

Use whatever `resolvers` section your other container backends use. Only your browser uses this path; SignalWire and Claude always come through Cloudflare.

### 6. Enter smitline's keys

Settings work as before. For keys and other secrets, the one-time setup page now opens through this stack, after Google sign-in:

```bash
docker exec smitline smitline setup secrets --no-open
```

It prints an address like `http://127.0.0.1:8096/setup/AbC...`. Open it as `https://smitline.joneshome.us/setup/AbC...` instead (same path, your host name). The page lasts an hour. Fill in at least:

- the OpenAI key and your SignalWire details, if your old volume doesn't already have them
- **Owner passphrase** under *Remote connector*: 12+ characters. You type it each time you approve a new agent. The connector starts within a minute of it being set; no restart needed.

You don't need to set `SMITLINE_PUBLIC_URL` or `SMITLINE_CONNECTOR_URL`: the container sets both from `SMITLINE_HOSTNAME`.

Then try a rehearsal call to yourself from the dashboard or from your agent.

### 7. Connect Claude

In Claude's settings for connectors, add a custom connector with the URL `https://smitline.joneshome.us/mcp`. Claude opens an approval page from your server: check the app name and return address, enter the owner passphrase, choose **Allow**. Revoke later with `docker exec smitline smitline connector revoke --all`.

## Upgrading smitline

1. Read the upstream [CHANGELOG](https://github.com/kaelorlabs/smitline/blob/main/CHANGELOG.md).
2. Change `SMITLINE_VERSION` in `Dockerfile` and the `image:` tag in `compose.yaml`.
3. `docker compose build && docker compose up -d`
4. `docker exec smitline python /opt/front/test/smoke.py`. To also check signed-in behavior, copy the `_smitline_auth` cookie from your browser and run `COOKIE=... python3 test/smoke.py https://smitline.joneshome.us` from any machine.

What an upstream release could break, and how you'd see it:

| Upstream change | Symptom | Fix |
| --- | --- | --- |
| Dashboard changes its Host or Origin checks | Dashboard shows errors or "Misdirected request" | Adjust the two `header_up` lines in `front/Caddyfile` |
| Gateway or connector paths move | Smoke test fails; calls or the Claude connector fail | Update the path lists in `front/Caddyfile` |
| New public route added upstream | Not reachable from outside (fails safe: it lands behind Google sign-in) | Add it to the public list if you need it |
| Image starts the connector itself | Connector logs "address in use" every minute | Set `SMITLINE_CONNECTOR=0` |

## Security notes

- **Deny by default.** Only the gateway and connector paths skip Google sign-in. Any other path, including ones upstream adds later, requires it.
- **The control API (8765) is never routed** and has no network-facing port. The smoke test checks that from inside the container.
- **Cross-site requests.** The dashboard's own cross-site check expects a loopback Origin, which Caddy has to rewrite. So Caddy enforces the check itself, before rewriting: any change must carry `Origin: https://<your host>`. The dashboard's per-session token check still applies on top. The sign-in cookie is `Secure`, `HttpOnly` and `SameSite=Lax`.
- **Who can sign in** is the allow-list in `ALLOWED_EMAILS` (rewritten at every start and watched for changes), plus Google's test-user list while the consent screen is in Testing.
- **The connector** gives any agent you approve the power to place calls for you and read your call history. Approve only connections you just started yourself.
- **Secrets.** Google's client secret and the tunnel token live in `.env` next to `compose.yaml`; keep it out of git. Smitline's own keys stay in the data volume, as before.

## How this was tested

Before handoff, the stack ran from smitline's v0.3.20 source with Caddy 2.11.9 and oauth2-proxy 7.15.6. Tested:

- every dashboard path, the setup page and the control API's paths redirect to Google when signed out
- Google is asked to send you back to `https://<host>/oauth2/callback`
- `/healthz` reaches the gateway, unsigned webhooks are refused by smitline itself, and audio WebSocket upgrades pass through
- connector metadata is public and issued for the right host, and `/mcp` needs the connector's own sign-in
- signed in (with sign-in stubbed out), the dashboard loads, settings save, keys save through the setup page, and changes from another Origin or with a bad dashboard token are refused
- a core process dying stops the stack, and missing settings stop it with a clear message
- `test/smoke.py` passes on a correct setup and fails on one with the dashboard left open

**Not tested here:** building the image itself (the workspace couldn't download from ghcr.io, Docker Hub or quay.io), a real Google sign-in, the Cloudflare tunnel, and a real call. Your first `docker compose build`, sign-in and rehearsal call cover those.
