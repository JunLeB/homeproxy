#!/bin/sh
# 每 30 分钟：主节点健康检查，异常则自动换到最快的
. /etc/homeproxy/scripts/hp_auto_common.sh

# 直连都不通 = 宽带问题，不做切换
if ! wan_ok; then
  log "check: 直连外网不通，跳过（宽带问题）"
  exit 0
fi

if main_healthy; then
  log "check: 主节点正常"
  exit 0
fi

log "check: 主节点异常，开始重新测速"
pick_best_and_switch
exit $?
