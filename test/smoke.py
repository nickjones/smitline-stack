#!/usr/bin/env python3
"""Checks the routing and sign-in rules of a running stack. Run it after every image bump.

  docker exec smitline python /opt/front/test/smoke.py         # inside the container
  python3 test/smoke.py https://smitline.joneshome.us          # through HAProxy or Cloudflare
  COOKIE=<value of _smitline_auth> python3 test/smoke.py URL   # also check while signed in

Standard library only. Never follows redirects, so it sees what a browser would be told.
"""
import json
import os
import socket
import sys
import urllib.error
import urllib.parse
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)
BASE = (sys.argv[1] if len(sys.argv) > 1 else 'http://127.0.0.1:8080').rstrip('/')
HOST = os.environ.get('SMITLINE_HOSTNAME') or urllib.parse.urlsplit(BASE).hostname
LOCAL = urllib.parse.urlsplit(BASE).hostname in ('127.0.0.1', 'localhost')
failures = 0


def request(path, method='GET', body=None, headers=None):
    headers = dict(headers or {})
    if LOCAL:
        headers['Host'] = HOST  # what HAProxy or Cloudflare would pass on
    req = urllib.request.Request(BASE + path, data=body, method=method, headers=headers)
    try:
        with OPENER.open(req, timeout=10) as response:
            return response.status, dict(response.headers), response.read().decode('utf-8', 'replace')
    except urllib.error.HTTPError as error:
        return error.code, dict(error.headers), error.read().decode('utf-8', 'replace')


def check(name, ok, detail=''):
    global failures
    print(('ok    ' if ok else 'FAIL  ') + name + ('' if ok else f': {detail}'))
    failures += 0 if ok else 1


for path in ('/', '/calls', '/api/calls', '/api/bootstrap', '/setup/anything', '/v1/calls'):
    status, headers, _ = request(path)
    location = headers.get('Location', '')
    check(f'signed out: {path} asks for Google sign-in',
          status == 302 and '/oauth2/start' in location, f'{status} {location}')

status, headers, _ = request('/oauth2/start?rd=/')
location = headers.get('Location', '')
check('sign-in goes to Google', status == 302 and location.startswith('https://accounts.google.com/'),
      f'{status} {location[:80]}')
check('Google sends you back to this host',
      urllib.parse.quote(f'https://{HOST}/oauth2/callback', safe='') in location, location[:160])

status, _, body = request('/healthz')
check('phone gateway reachable (/healthz)', status == 200, f'{status} {body[:80]}')

status, _, body = request('/twilio/status/call-0000000000000001', 'POST', b'probe=1',
                          {'Content-Type': 'application/x-www-form-urlencoded'})
check('unsigned webhook refused by smitline itself', status == 403 and 'invalid signature' in body,
      f'{status} {body[:80]}')

status, _, body = request('/.well-known/oauth-authorization-server')
try:
    issuer = json.loads(body).get('issuer')
except ValueError:
    issuer = None
check('connector metadata public, issued for this host', status == 200 and issuer == f'https://{HOST}',
      f'{status} issuer={issuer}')

status, _, body = request('/mcp', 'POST', b'{}', {'Content-Type': 'application/json'})
check('connector needs its own sign-in (/mcp)', status == 401, f'{status} {body[:80]}')

cookie = os.environ.get('COOKIE')
if cookie:
    jar = {'Cookie': f'_smitline_auth={cookie}'}
    status, _, body = request('/api/bootstrap', headers=jar)
    check('signed in: dashboard API works', status == 200 and '"token"' in body, f'{status} {body[:80]}')
    status, _, body = request('/api/setup/save', 'POST', b'{}',
                              {**jar, 'Origin': 'https://evil.example', 'Content-Type': 'application/json'})
    check('signed in: cross-site change refused', status == 403, f'{status} {body[:80]}')

if LOCAL:
    # The control API must answer on loopback only, never on the container's network address.
    try:
        address = socket.gethostbyname(socket.gethostname())
    except OSError:
        address = None
    if address and not address.startswith('127.'):
        try:
            socket.create_connection((address, 8765), timeout=2).close()
            check(f'control API not reachable on {address}:8765', False, 'port is open')
        except OSError:
            check(f'control API not reachable on {address}:8765', True)

print()
if failures:
    print(f'{failures} check(s) failed')
    sys.exit(1)
print('all checks passed')
