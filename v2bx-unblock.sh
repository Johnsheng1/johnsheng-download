#!/usr/bin/env bash
set -euo pipefail

V2BX_DIR="${V2BX_DIR:-/etc/V2bX}"
REMOVE_ALL="${1:-}"
TS=$(date +%Y%m%d%H%M%S)

if [ ! -d "$V2BX_DIR" ]; then
  echo "未找到目录: $V2BX_DIR"
  exit 1
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "需要 python3 来安全处理 JSON，请先安装 python3"
  exit 1
fi

python3 - "$V2BX_DIR" "$REMOVE_ALL" "$TS" <<'PY'
import json, os, shutil, sys, re

v2bx_dir, mode, ts = sys.argv[1], sys.argv[2], sys.argv[3]
remove_all = (mode == "--all")

def backup(path):
    bak = f"{path}.bak.{ts}"
    shutil.copy2(path, bak)
    print(f"[备份] {bak}")

# 1. 清理 sing-box 配置: sing_origin.json
sing_path = os.path.join(v2bx_dir, "sing_origin.json")
if os.path.isfile(sing_path):
    with open(sing_path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    rules = cfg.get("route", {}).get("rules", [])
    new_rules = []
    removed = 0
    for r in rules:
        if r.get("outbound") == "block":
            if remove_all:
                removed += 1
                continue
            # 保留纯内网 IP 防护，清除域名正则/BT/协议等审计屏蔽
            if r.get("ip_is_private") is True and len(r.keys()) <= 2:
                new_rules.append(r)
            else:
                removed += 1
        else:
            new_rules.append(r)
    if removed > 0:
        backup(sing_path)
        cfg["route"]["rules"] = new_rules
        with open(sing_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=2, ensure_ascii=False)
            f.write("\n")
        print(f"[sing_origin.json] 已移除 {removed} 条屏蔽规则")
    else:
        print("[sing_origin.json] 无需修改")

# 2. 清理 Xray 配置: route.json
route_path = os.path.join(v2bx_dir, "route.json")
if os.path.isfile(route_path):
    with open(route_path, "r", encoding="utf-8") as f:
        cfg = json.load(f)
    rules = cfg.get("rules", [])
    new_rules = []
    removed = 0
    for r in rules:
        if r.get("outboundTag") == "block":
            if remove_all:
                removed += 1
                continue
            # 保留纯内网 IP 屏蔽，清除域名和 bittorrent 屏蔽
            if "ip" in r and "domain" not in r and "protocol" not in r:
                new_rules.append(r)
            else:
                removed += 1
        else:
            new_rules.append(r)
    if removed > 0:
        backup(route_path)
        cfg["rules"] = new_rules
        with open(route_path, "w", encoding="utf-8") as f:
            json.dump(cfg, f, indent=2, ensure_ascii=False)
            f.write("\n")
        print(f"[route.json] 已移除 {removed} 条屏蔽规则")
    else:
        print("[route.json] 无需修改")

# 3. 清理 Hysteria2 配置: hy2config.yaml
hy2_path = os.path.join(v2bx_dir, "hy2config.yaml")
if os.path.isfile(hy2_path):
    with open(hy2_path, "r", encoding="utf-8") as f:
        lines = f.readlines()
    new_lines = [ln for ln in lines if not re.match(r"^\s*-\s*reject\(", ln)]
    removed = len(lines) - len(new_lines)
    if removed > 0:
        backup(hy2_path)
        with open(hy2_path, "w", encoding="utf-8") as f:
            f.writelines(new_lines)
        print(f"[hy2config.yaml] 已移除 {removed} 条 reject 规则")
    else:
        print("[hy2config.yaml] 无需修改")
PY

if systemctl list-unit-files | grep -q '^V2bX\.service'; then
  systemctl restart V2bX
  sleep 2
  echo "[V2bX 状态] $(systemctl is-active V2bX)"
elif command -v V2bX >/dev/null 2>&1; then
  V2bX restart
fi
