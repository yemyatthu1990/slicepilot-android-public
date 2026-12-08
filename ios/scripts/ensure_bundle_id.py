#!/usr/bin/env python3
"""Ensure explicit iOS Bundle ID world.yemyat.slicepilot exists in App Store Connect."""

from __future__ import annotations

import base64
import json
import subprocess
import sys
import time
import urllib.error
import urllib.request


def b64url(b: bytes) -> str:
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode("ascii")


def make_jwt(key_path: str, key_id: str, issuer_id: str) -> str:
    now = int(time.time())
    header = b64url(
        json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}, separators=(",", ":")).encode()
    )
    payload = b64url(
        json.dumps(
            {"iss": issuer_id, "iat": now - 10, "exp": now + 600, "aud": "appstoreconnect-v1"},
            separators=(",", ":"),
        ).encode()
    )
    signing_input = f"{header}.{payload}".encode("ascii")
    der = subprocess.check_output(["openssl", "dgst", "-sha256", "-sign", key_path], input=signing_input)

    if der[0] != 0x30:
        raise ValueError("Unexpected ECDSA DER signature header")
    idx = 2 if der[1] < 0x80 else 2 + (der[1] & 0x7F)
    if der[idx] != 0x02:
        raise ValueError("Unexpected ECDSA DER r marker")
    r_len = der[idx + 1]
    r = der[idx + 2 : idx + 2 + r_len].lstrip(b"\x00").rjust(32, b"\x00")
    idx = idx + 2 + r_len
    if der[idx] != 0x02:
        raise ValueError("Unexpected ECDSA DER s marker")
    s_len = der[idx + 1]
    s = der[idx + 2 : idx + 2 + s_len].lstrip(b"\x00").rjust(32, b"\x00")
    return f"{header}.{payload}.{b64url(r + s)}"


def asc(token: str, method: str, path: str, body: dict | None = None) -> dict:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(
        f"https://api.appstoreconnect.apple.com{path}",
        data=data,
        method=method,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        return json.loads(resp.read().decode("utf-8"))


def main() -> int:
    if len(sys.argv) != 4:
        print("usage: ensure_bundle_id.py <key_path> <key_id> <issuer_id>", file=sys.stderr)
        return 2

    key_path, key_id, issuer_id = sys.argv[1], sys.argv[2], sys.argv[3]
    bundle_id = "world.yemyat.slicepilot"
    token = make_jwt(key_path, key_id, issuer_id)

    try:
        res = asc(token, "GET", f"/v1/bundleIds?filter[identifier]={bundle_id}")
        existing = [
            x for x in res.get("data", []) if x.get("attributes", {}).get("identifier") == bundle_id
        ]
        if existing:
            print(f"Bundle ID {bundle_id} already registered: {existing[0]['id']}")
            return 0

        created = asc(
            token,
            "POST",
            "/v1/bundleIds",
            {
                "data": {
                    "type": "bundleIds",
                    "attributes": {
                        "identifier": bundle_id,
                        "name": "SlicePilot",
                        "platform": "IOS",
                    },
                }
            },
        )
        print(f"Registered Bundle ID {bundle_id}: {created['data']['id']}")
        return 0
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "ignore")[:400]
        print(f"note: bundleId check/register returned HTTP {e.code}: {body}")
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
