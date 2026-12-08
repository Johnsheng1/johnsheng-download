#!/usr/bin/env bash
set -euo pipefail

V2BX_DIR="${V2BX_DIR:-/etc/V2bX}"
REMOVE_ALL=0
[ "${1:-}" = "--all" ] && REMOVE_ALL=1
TS=$(date +%Y%m%d%H%M%S)

if [ ! -d "$V2BX_DIR" ]; then
  echo "未找到目录: $V2BX_DIR"
  exit 1
fi

backup_file() {
  local f="$1"
  cp -a "$f" "${f}.bak.${TS}"
  echo "[备份] ${f}.bak.${TS}"
}

# 纯 awk 清理 JSON 的 rules 数组中的 block 规则对象，自动处理逗号，零外部依赖
clean_json_rules() {
  local file="$1"
  local mode="$2"   # sing 或 xray
  local tmp="${file}.tmp.${TS}"

  awk -v mode="$mode" -v remove_all="$REMOVE_ALL" '
  BEGIN {
    in_rules = 0
    depth = 0
    obj = ""
    rule_cnt = 0
    removed = 0
    prefix = ""
    suffix = ""
    stage = 0  # 0: before rules[, 1: inside rules[], 2: after rules]
  }
  {
    line = $0 "\n"
    if (stage == 0) {
      if (match(line, /"rules"[ \t]*:[ \t]*\[/)) {
        prefix = prefix substr(line, 1, RSTART + RLENGTH - 1)
        rest = substr(line, RSTART + RLENGTH)
        stage = 1
        process_rules(rest)
      } else {
        prefix = prefix line
      }
    } else if (stage == 1) {
      process_rules(line)
    } else {
      suffix = suffix line
    }
  }

  function should_drop(txt,   is_block, is_private_only) {
    if (mode == "sing") {
      is_block = (txt ~ /"outbound"[ \t]*:[ \t]*"block"/)
      if (!is_block) return 0
      if (remove_all == 1) return 1
      # 保留纯 ip_is_private: true 的内网防护规则
      if (txt ~ /"ip_is_private"[ \t]*:[ \t]*true/ && txt !~ /"domain/ && txt !~ /"protocol"/) return 0
      return 1
    } else {
      is_block = (txt ~ /"outboundTag"[ \t]*:[ \t]*"block"/)
      if (!is_block) return 0
      if (remove_all == 1) return 1
      # 保留纯内网 IP 屏蔽，清除 domain 和 bittorrent 规则
      if (txt ~ /"ip"[ \t]*:/ && txt !~ /"domain"[ \t]*:/ && txt !~ /"protocol"[ \t]*:/) return 0
      return 1
    }
  }

  function process_rules(s,   i, n, ch, in_str, esc) {
    n = length(s)
    for (i = 1; i <= n; i++) {
      ch = substr(s, i, 1)
      if (depth == 0) {
        if (ch == "{") {
          depth = 1
          obj = "{"
          in_q = 0
          esc_q = 0
        } else if (ch == "]") {
          stage = 2
          suffix = "]" substr(s, i + 1)
          return
        }
      } else {
        obj = obj ch
        if (esc_q) {
          esc_q = 0
        } else if (ch == "\\" && in_q) {
          esc_q = 1
        } else if (ch == "\"") {
          in_q = !in_q
        } else if (!in_q) {
          if (ch == "{") {
            depth++
          } else if (ch == "}") {
            depth--
            if (depth == 0) {
              if (should_drop(obj)) {
                removed++
              } else {
                rule_cnt++
                kept[rule_cnt] = obj
              }
              obj = ""
            }
          }
        }
      }
    }
  }

  END {
    if (stage != 2) {
      # 未匹配到标准 rules 数组，原样退出不破坏文件
      exit 42
    }
    printf "%s", prefix
    if (rule_cnt > 0) {
      printf "\n"
      for (i = 1; i <= rule_cnt; i++) {
        printf "      %s", kept[i]
        if (i < rule_cnt) printf ","
        printf "\n"
      }
      printf "    "
    }
    printf "%s", suffix
    printf "REMOVED=%d\n", removed > "/dev/stderr"
  }
  ' "$file" > "$tmp" 2>"${tmp}.err"
  local rc=$?

  if [ "$rc" -eq 42 ]; then
    rm -f "$tmp" "${tmp}.err"
    echo "[$(basename "$file")] 未检测到 rules 数组，跳过"
    return 0
  elif [ "$rc" -ne 0 ]; then
    rm -f "$tmp" "${tmp}.err"
    echo "[$(basename "$file")] 处理失败，已跳过"
    return 1
  fi

  local removed
  removed=$(awk -F= '/^REMOVED=/{print $2}' "${tmp}.err" 2>/dev/null || echo 0)
  rm -f "${tmp}.err"

  if [ "${removed:-0}" -gt 0 ]; then
    backup_file "$file"
    mv "$tmp" "$file"
    echo "[$(basename "$file")] 已移除 ${removed} 条屏蔽规则"
  else
    rm -f "$tmp"
    echo "[$(basename "$file")] 无需修改"
  fi
}

# 1. sing-box: sing_origin.json
if [ -f "${V2BX_DIR}/sing_origin.json" ]; then
  clean_json_rules "${V2BX_DIR}/sing_origin.json" "sing"
fi

# 2. Xray: route.json
if [ -f "${V2BX_DIR}/route.json" ]; then
  clean_json_rules "${V2BX_DIR}/route.json" "xray"
fi

# 3. Hysteria2: hy2config.yaml
if [ -f "${V2BX_DIR}/hy2config.yaml" ]; then
  if grep -qE '^[[:space:]]*-[[:space:]]*reject\(' "${V2BX_DIR}/hy2config.yaml"; then
    backup_file "${V2BX_DIR}/hy2config.yaml"
    sed -i -E '/^[[:space:]]*-[[:space:]]*reject\(/d' "${V2BX_DIR}/hy2config.yaml"
    echo "[hy2config.yaml] 已移除所有 reject 规则"
  else
    echo "[hy2config.yaml] 无需修改"
  fi
fi

# 4. 重启 V2bX
if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files 2>/dev/null | grep -q '^V2bX\.service'; then
  systemctl restart V2bX
  sleep 2
  echo "[V2bX 状态] $(systemctl is-active V2bX)"
elif command -v V2bX >/dev/null 2>&1; then
  V2bX restart
fi
