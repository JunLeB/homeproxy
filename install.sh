#!/bin/sh
# 一键安装：脚本 + cron
set -e
SRC="$(dirname "$0")"

[ -x /usr/bin/curl ] || apk add curl
[ -x /usr/bin/jq ] || apk add jq

mkdir -p /etc/homeproxy/scripts
cp -f "$SRC/scripts/hp_auto_common.sh" /etc/homeproxy/scripts/
cp -f "$SRC/scripts/hp_check_wan.sh" /etc/homeproxy/scripts/
cp -f "$SRC/scripts/hp_full_test.sh" /etc/homeproxy/scripts/
chmod +x /etc/homeproxy/scripts/hp_*.sh

# 30 分钟保活 + 2 小时全量测速
crontab -l 2>/dev/null | grep -v "homeproxy-auto" > /tmp/ct.tmp || true
echo "*/30 * * * * /etc/homeproxy/scripts/hp_check_wan.sh >/dev/null 2>&1 # homeproxy-auto" >> /tmp/ct.tmp
echo "0 */2 * * * /etc/homeproxy/scripts/hp_full_test.sh >/dev/null 2>&1 # homeproxy-auto" >> /tmp/ct.tmp
crontab /tmp/ct.tmp
rm -f /tmp/ct.tmp

echo "installed. cron:"
crontab -l | grep homeproxy-auto
