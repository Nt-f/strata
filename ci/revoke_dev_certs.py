#!/usr/bin/env python3
"""Revoke Apple *Development* signing certificates before a CI archive.

Every signed archive on a fresh GitHub runner makes a new development certificate (cloud signing
only covers distribution), so the account eventually hits Apple's certificate limit and archiving
fails. Distribution certificates are never touched.

Uses the App Store Connect API with the CI key: env ASC_KEY_PATH (.p8), ASC_KEY_ID, ASC_ISSUER_ID.
Standard library + the openssl CLI only (ES256 JWT).
"""
import base64
import json
import os
import subprocess
import sys
import time
import urllib.request

DEV_TYPES = {"DEVELOPMENT", "IOS_DEVELOPMENT"}
API = "https://api.appstoreconnect.apple.com/v1"


def b64url(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


def der_to_raw(sig: bytes) -> bytes:
    """ECDSA DER (SEQUENCE{INTEGER r, INTEGER s}) -> 64-byte r||s as JWS ES256 wants."""
    assert sig[0] == 0x30
    i = 2 if sig[1] < 0x80 else 2 + (sig[1] & 0x7F)
    out = b""
    for _ in range(2):
        assert sig[i] == 0x02
        n = sig[i + 1]
        v = sig[i + 2:i + 2 + n].lstrip(b"\x00")
        out += v.rjust(32, b"\x00")
        i += 2 + n
    return out


def token(key_path: str, key_id: str, issuer: str) -> str:
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    now = int(time.time())
    payload = {"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}
    signing_input = (b64url(json.dumps(header, separators=(",", ":")).encode()) + "." +
                     b64url(json.dumps(payload, separators=(",", ":")).encode())).encode()
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path], input=signing_input,
                         capture_output=True, check=True).stdout
    return signing_input.decode() + "." + b64url(der_to_raw(der))


def call(method: str, url: str, tok: str):
    req = urllib.request.Request(url, method=method, headers={"Authorization": f"Bearer {tok}"})
    with urllib.request.urlopen(req, timeout=60) as r:
        body = r.read()
        return json.loads(body) if body else None


def main() -> int:
    tok = token(os.environ["ASC_KEY_PATH"], os.environ["ASC_KEY_ID"], os.environ["ASC_ISSUER_ID"])
    certs, url = [], f"{API}/certificates?limit=200"
    while url:
        page = call("GET", url, tok)
        certs += page.get("data", [])
        url = page.get("links", {}).get("next")
    dev = [c for c in certs if c["attributes"].get("certificateType") in DEV_TYPES]
    print(f"{len(certs)} certificates, {len(dev)} development")
    failed = 0
    for c in dev:
        a = c["attributes"]
        try:
            call("DELETE", f"{API}/certificates/{c['id']}", tok)
            print(f"revoked {a.get('certificateType')} '{a.get('name')}' (expires {a.get('expirationDate', '?')[:10]})")
        except Exception as e:  # keep going: one stuck certificate shouldn't block the rest
            failed += 1
            print(f"could not revoke {c['id']}: {e}", file=sys.stderr)
    if failed:
        print(f"{failed} could not be revoked; archiving anyway", file=sys.stderr)
    return 0          # never fail the build here: the archive step reports real signing problems


if __name__ == "__main__":
    sys.exit(main())
