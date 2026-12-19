#!/usr/bin/env python3
"""一次性签名准备：注册 App ID（主 App 开推送）→ 签发 App Store 描述文件并装到本机。

Xcode 自动签名注册 App ID 时**不会**带推送能力，缺了它的描述文件打出来的包永远拿不到
推送令牌且不报错，所以在第一次构建前用 API 显式开好。
描述文件把团队所有 Distribution 证书都带上，免得挑中一张私钥不在本机的。
实时活动的小组件扩展是单独的 bundle，也要自己的 App ID 和描述文件（不需要推送能力）。

用法：python3 setup-signing.py
"""
import base64, os, sys, urllib.parse
sys.path.insert(0, os.path.dirname(__file__))
from asc import call

TEAM = "YOUR_TEAM_ID"
TARGETS = [
    ("com.example.TetherScreen", "Tether Screen", "TetherScreen App Store", False),
]
_OLD = [
    # bundle id, App ID 名称, 描述文件名, 是否开推送
]

certs = [c["id"] for c in call("GET", "/v1/certificates?filter[certificateType]=DISTRIBUTION,IOS_DISTRIBUTION&limit=50")["data"]]
if not certs:
    sys.exit("没有 Distribution 证书")

for bundle_id, name, profile_name, push in TARGETS:
    print(f"== {bundle_id}")
    found = call("GET", f"/v1/bundleIds?filter[identifier]={bundle_id}&limit=5")["data"]
    found = [b for b in found if b["attributes"]["identifier"] == bundle_id]   # filter 是前缀匹配
    if found:
        bid = found[0]["id"]
        print("App ID 已存在:", bid)
    else:
        bid = call("POST", "/v1/bundleIds", {"data": {"type": "bundleIds", "attributes": {
            "identifier": bundle_id, "name": name, "platform": "IOS", "seedId": TEAM}}})["data"]["id"]
        print("已创建 App ID:", bid)

    if push:
        caps = [c["attributes"]["capabilityType"] for c in call("GET", f"/v1/bundleIds/{bid}/bundleIdCapabilities")["data"]]
        if "PUSH_NOTIFICATIONS" not in caps:
            call("POST", "/v1/bundleIdCapabilities", {"data": {"type": "bundleIdCapabilities",
                "attributes": {"capabilityType": "PUSH_NOTIFICATIONS"},
                "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bid}}}}})
            print("已开启推送能力")
        else:
            print("推送能力已开启")

    # 能力变更后旧描述文件会失效：同名的一律删掉重签
    for p in call("GET", f"/v1/profiles?filter[name]={urllib.parse.quote(profile_name)}&limit=20")["data"]:
        call("DELETE", f"/v1/profiles/{p['id']}")
        print("删除旧描述文件:", p["id"])

    prof = call("POST", "/v1/profiles", {"data": {"type": "profiles",
        "attributes": {"name": profile_name, "profileType": "IOS_APP_STORE"},
        "relationships": {
            "bundleId": {"data": {"type": "bundleIds", "id": bid}},
            "certificates": {"data": [{"type": "certificates", "id": c} for c in certs]}}}})["data"]
    uuid = prof["attributes"]["uuid"]
    d = os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles")
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, uuid + ".mobileprovision"), "wb") as f:
        f.write(base64.b64decode(prof["attributes"]["profileContent"]))
    print(f"描述文件已安装: {profile_name} ({uuid})，含 {len(certs)} 张证书")
