#!/bin/sh
# 每 2 小时：全量测真延迟，切到最快节点
. /etc/homeproxy/scripts/hp_auto_common.sh

if ! wan_ok; then
  log "full: 直连外网不通，跳过"
  exit 1
fi

log "full: 开始全量测速"
pick_best_and_switch
rc=$?
log "full: 结束 rc=$rc"
exit $rc
