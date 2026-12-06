#!/usr/bin/env python3
"""通过阿里云 DNS API 管理 teraai.cn 的解析记录（读取 .env 中的 ALI_KEY/ALI_SECRET）。

用法：
    python3 scripts/alidns-record.py list                      # 列出现有记录
    python3 scripts/alidns-record.py set <RR> <TYPE> <VALUE>   # 存在则更新，不存在则添加
"""

import base64
import hashlib
import hmac
import json
import os
import sys
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path

ROOT_DIR = Path(__file__).resolve().parent.parent
ENV_FILE = ROOT_DIR / ".env"
ENDPOINT = "https://alidns.aliyuncs.com"


def load_env():
    env = {}
    with open(ENV_FILE, "r", encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip().strip('"').strip("'")
    return env


def percent_encode(s):
    return urllib.parse.quote(str(s), safe="~")


def call_api(action, key, secret, params):
    common = {
        "Format": "JSON",
        "Version": "2015-01-09",
        "AccessKeyId": key,
        "SignatureMethod": "HMAC-SHA1",
        "Timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "SignatureVersion": "1.0",
        "SignatureNonce": str(uuid.uuid4()),
        "Action": action,
    }
    all_params = {**common, **params}
    canonical = "&".join(
        f"{percent_encode(k)}={percent_encode(all_params[k])}"
        for k in sorted(all_params)
    )
    string_to_sign = "GET&" + percent_encode("/") + "&" + percent_encode(canonical)
    signature = base64.b64encode(
        hmac.new((secret + "&").encode(), string_to_sign.encode(), hashlib.sha1).digest()
    ).decode()
    url = f"{ENDPOINT}/?Signature={percent_encode(signature)}&{canonical}"
    req = urllib.request.Request(url, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        print(f"HTTP {e.code}: {body}", file=sys.stderr)
        sys.exit(1)


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in ("list", "set"):
        print(__doc__, file=sys.stderr)
        sys.exit(1)

    env = load_env()
    key, secret = env["ALI_KEY"], env["ALI_SECRET"]
    domain = env.get("DOMAIN", "teraai.cn")

    if sys.argv[1] == "list":
        data = call_api("DescribeDomainRecords", key, secret, {
            "DomainName": domain,
            "PageSize": "100",
        })
        for r in data.get("DomainRecords", {}).get("Record", []):
            print(f"{r['RecordId']}\t{r['RR']}\t{r['Type']}\t{r['Value']}\t{r.get('Status','')}")
        return

    # set <RR> <TYPE> <VALUE>
    if len(sys.argv) != 5:
        print("Usage: set <RR> <TYPE> <VALUE>", file=sys.stderr)
        sys.exit(1)
    rr, rtype, value = sys.argv[2], sys.argv[3].upper(), sys.argv[4]

    data = call_api("DescribeDomainRecords", key, secret, {
        "DomainName": domain,
        "RRKeyWord": rr,
        "PageSize": "100",
    })
    existing = None
    for r in data.get("DomainRecords", {}).get("Record", []):
        if r["RR"] == rr and r["Type"] == rtype:
            existing = r
            break

    if existing:
        if existing["Value"] == value:
            print(f"unchanged: {rr} {rtype} {value}")
            return
        call_api("UpdateDomainRecord", key, secret, {
            "RecordId": existing["RecordId"],
            "RR": rr,
            "Type": rtype,
            "Value": value,
        })
        print(f"updated: {rr} {rtype} {existing['Value']} -> {value}")
    else:
        call_api("AddDomainRecord", key, secret, {
            "DomainName": domain,
            "RR": rr,
            "Type": rtype,
            "Value": value,
        })
        print(f"added: {rr} {rtype} {value}")


if __name__ == "__main__":
    main()
