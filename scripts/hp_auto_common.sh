#!/bin/sh
# HomeProxy 自动测速 / 保活 / 切换 公共库
# 依赖: curl, jq (apk add curl jq)

API="${HP_API:-http://127.0.0.1:9090}"
TEST_URL="${HP_TEST_URL:-http://www.gstatic.com/generate_204}"
TIMEOUT_MS="${HP_TIMEOUT_MS:-3000}"
LOG="${HP_LOG:-/var/log/homeproxy-auto.log}"

log(){ echo "$(date '+%F %T') $*" >> "$LOG"; }

auth_header(){
  secret=$(uci -q get homeproxy.config.clash_api_secret)
  [ -n "$secret" ] && printf '%s' "-H|Authorization: Bearer $secret"
}

api_get(){
  secret=$(uci -q get homeproxy.config.clash_api_secret)
  if [ -n "$secret" ]; then
    curl -s -m 8 -H "Authorization: Bearer $secret" "$API$1"
  else
    curl -s -m 8 "$API$1"
  fi
}

# 列出所有代理节点名（排除内置组）
list_nodes(){
  api_get /proxies | jq -r '.proxies | to_entries[]
    | select(.value.type != "Selector" and .value.type != "URLTest"
             and .value.type != "Direct" and .value.type != "Block"
             and .value.type != "DNS" and .value.type != "Reject")
    | .key' 2>/dev/null
}

# 测单个节点延迟，输出毫秒；失败输出 99999
delay_of(){
  name="$1"
  enc=$(printf '%s' "$name" | jq -sRr @uri)
  resp=$(api_get "/proxies/$enc/delay?url=$TEST_URL&timeout=$TIMEOUT_MS")
  d=$(printf '%s' "$resp" | jq -r '.delay // empty' 2>/dev/null)
  if [ -n "$d" ]; then echo "$d"; else echo 99999; fi
}

# 找到 label 对应的 UCI section
section_of(){
  uci show homeproxy 2>/dev/null | grep -F "label='$1'" | head -1 | sed "s/^homeproxy\.\([^=]*\)=.*/\1/"
}

# 切换主节点（带备份和回滚）
switch_to(){
  name="$1"
  sec=$(section_of "$name")
  [ -z "$sec" ] && { log "switch: 找不到节点 [$name]"; return 1; }
  [ "$(uci -q get homeproxy.config.main_node)" = "$sec" ] && { log "switch: 已是 [$name]，跳过"; return 0; }

  cp -f /etc/config/homeproxy /tmp/homeproxy.bak.auto 2>/dev/null
  uci set homeproxy.config.main_node="$sec" || return 1
  uci commit homeproxy
  /etc/init.d/homeproxy reload >/dev/null 2>&1
  sleep 5
  # 验证：代理端口能通
  if curl -s -m 8 -x "http://127.0.0.1:$(uci -q get homeproxy.infra.mixed_port || echo 5330)" \
       -o /dev/null "$TEST_URL" 2>/dev/null; then
    log "switch: OK -> $name ($sec)"
    return 0
  fi
  log "switch: [$name] 切换后不通，回滚"
  cp -f /tmp/homeproxy.bak.auto /etc/config/homeproxy 2>/dev/null
  uci commit homeproxy
  /etc/init.d/homeproxy reload >/dev/null 2>&1
  return 1
}

# 全量测速并切到最快
pick_best_and_switch(){
  tmp=$(mktemp)
  list_nodes | while IFS= read -r n; do
    [ -z "$n" ] && continue
    d=$(delay_of "$n")
    echo "$d	$n" >> "$tmp"
  done
  sort -n "$tmp" | head -5 | while IFS="	" read -r d n; do
    log "cand: ${d}ms  $n"
  done
  best=$(sort -n "$tmp" | head -1 | cut -f2)
  bestd=$(sort -n "$tmp" | head -1 | cut -f1)
  rm -f "$tmp"
  [ -z "$best" ] && { log "pick: 无可用节点"; return 1; }
  log "pick: 最快 $best (${bestd}ms)"
  switch_to "$best"
}

# 主节点健康检查
main_healthy(){
  sec=$(uci -q get homeproxy.config.main_node)
  [ -z "$sec" ] && return 1
  name=$(uci -q get "homeproxy.$sec.label")
  [ -z "$name" ] && return 1
  d=$(delay_of "$name")
  [ "$d" -lt 99999 ] 2>/dev/null && return 0
  return 1
}

# 直连外网是否正常（排除宽带故障）
wan_ok(){
  for t in 223.5.5.5 119.29.29.29 114.114.114.114; do
    ping -c 2 -W 3 "$t" >/dev/null 2>&1 && return 0
  done
  return 1
}
