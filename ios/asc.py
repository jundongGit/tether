#!/usr/bin/env python3
"""App Store Connect API 小工具：asc.py <GET|POST|PATCH> <path> [json-body]"""
import json, sys, time, base64, os, urllib.request, urllib.error
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils as asy_utils

KEY_ID = os.environ.get("ASC_KEY_ID", "YOUR_ASC_KEY_ID")
ISSUER_ID = os.environ.get("ASC_ISSUER_ID", "YOUR_ASC_ISSUER_ID")
API = "https://api.appstoreconnect.apple.com"


def token():
    p8 = open(os.path.expanduser(f"~/.appstoreconnect/private_keys/AuthKey_{KEY_ID}.p8"), "rb").read()
    key = serialization.load_pem_private_key(p8, password=None)
    b64 = lambda d: base64.urlsafe_b64encode(d).rstrip(b"=")
    header = {"alg": "ES256", "kid": KEY_ID, "typ": "JWT"}
    payload = {"iss": ISSUER_ID, "iat": int(time.time()), "exp": int(time.time()) + 1200,
               "aud": "appstoreconnect-v1"}
    signing = b64(json.dumps(header, separators=(",", ":")).encode()) + b"." + \
              b64(json.dumps(payload, separators=(",", ":")).encode())
    r, s = asy_utils.decode_dss_signature(key.sign(signing, ec.ECDSA(hashes.SHA256())))
    return (signing + b"." + b64(r.to_bytes(32, "big") + s.to_bytes(32, "big"))).decode()


def call(method, path, body=None):
    req = urllib.request.Request(f"{API}{path}", method=method,
                                 data=json.dumps(body).encode() if body else None)
    req.add_header("Authorization", f"Bearer {token()}")
    if body:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            raw = r.read()
            return json.loads(raw) if raw else {}
    except urllib.error.HTTPError as e:
        raise SystemExit(f"[x] {method} {path} -> {e.code}: {e.read().decode()[:500]}")


if __name__ == "__main__":
    m, p = sys.argv[1], sys.argv[2]
    b = json.loads(sys.argv[3]) if len(sys.argv) > 3 else None
    print(json.dumps(call(m, p, b), ensure_ascii=False, indent=2))
