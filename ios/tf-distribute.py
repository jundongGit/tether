#!/usr/bin/env python3
"""等构建处理完成 → 关闭测试员邮件通知 → 分配到内部测试组。

TestFlight 每次上传都给测试员发邮件，来源是 buildBetaDetails.autoNotifyEnabled。
这里在分配之前先把它关掉，所以更新会静默出现在 TestFlight App 里，不再发邮件。
"""
import json, sys, time, base64, os, urllib.request, urllib.error
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, utils as asy_utils

APP_ID, BUILD_VERSION, GROUP_NAME, KEY_ID, ISSUER_ID = sys.argv[1:6]
API = "https://api.appstoreconnect.apple.com/v1"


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
        detail = e.read().decode()[:300]
        raise SystemExit(f"[✗] {method} {path} 失败 {e.code}: {detail}")


build_id = None
for attempt in range(1, 21):
    builds = call("GET", f"/builds?filter%5Bapp%5D={APP_ID}&limit=10")
    match = [b for b in builds.get("data", []) if b["attributes"]["version"] == BUILD_VERSION]
    if match:
        state = match[0]["attributes"]["processingState"]
        print(f"    [{attempt}] {BUILD_VERSION} -> {state}")
        if state == "VALID":
            build_id = match[0]["id"]
            break
        if state in ("FAILED", "INVALID"):
            raise SystemExit(f"[✗] 构建处理失败：{state}")
    else:
        print(f"    [{attempt}] 构建尚未出现")
    time.sleep(60)

if not build_id:
    raise SystemExit("[✗] 等待超时，构建仍未处理完成")

# 关闭邮件通知（必须在分配到测试组之前）
details = call("GET", f"/buildBetaDetails?filter%5Bbuild%5D={build_id}")
for d in details.get("data", []):
    if d["attributes"].get("autoNotifyEnabled"):
        call("PATCH", f"/buildBetaDetails/{d['id']}",
             {"data": {"type": "buildBetaDetails", "id": d["id"],
                       "attributes": {"autoNotifyEnabled": False}}})
        print("[✓] 已关闭测试员邮件通知")
    else:
        print("[✓] 邮件通知本就是关闭的")

groups = call("GET", f"/apps/{APP_ID}/betaGroups?limit=50")
group = next((g for g in groups.get("data", []) if g["attributes"]["name"] == GROUP_NAME), None)
if not group:
    raise SystemExit(f"[✗] 找不到测试组「{GROUP_NAME}」")

# 内部组开了「自动获得所有构建」时，Apple 不允许手动分配（422），也不需要
if group["attributes"].get("isInternalGroup") and group["attributes"].get("hasAccessToAllBuilds"):
    print(f"[✓]「{GROUP_NAME}」自动获得所有构建，测试员可在 TestFlight 中更新（无邮件）")
else:
    call("POST", f"/betaGroups/{group['id']}/relationships/builds",
         {"data": [{"type": "builds", "id": build_id}]})
    print(f"[✓] 已分配给「{GROUP_NAME}」，测试员可在 TestFlight 中更新（无邮件）")
