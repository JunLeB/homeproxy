# homeproxy-auto

HomeProxy 节点的**自动保活与最优切换**，纯 OpenWrt 运行，不引入独立二进制。

## 功能

| 任务 | 频率 | 行为 |
|---|---|---|
| 主节点保活 | 每 30 分钟 | 用 Clash API 测当前主节点延迟；异常则立刻全量测速并切换到最快的可用节点 |
| 全量测速 | 每 2 小时 | 对所有节点测代理真延迟，自动切到最快 |

## 依赖

- HomeProxy（推荐 itv3 定制版，自带节点页测速按钮）
- `sing-box`（HomeProxy 自带）
- `curl`、`jq`（`apk add curl jq`）
- HomeProxy 的 **Clash API 必须开启**：

```
homeproxy.config.clash_api_enabled=1
homeproxy.config.clash_api_external_controller=127.0.0.1:9090
```

## 安全设计

1. **只读测速**：只调用 Clash API，不监听端口、不改路由和防火墙
2. **宽带故障不误切**：直连外网（ping 公网 DNS）不通时判定为宽带问题，不做节点切换
3. **切换带备份回滚**：切换前备份 `/etc/config/homeproxy`，切换后 5 秒验证代理可用，失败自动还原
4. **幂等**：已是当前节点则跳过，不重复 reload

## 安装

```sh
# 上传本仓库到路由器后
sh install.sh
```

或手动：

```sh
mkdir -p /etc/homeproxy/scripts
cp scripts/*.sh /etc/homeproxy/scripts/
chmod +x /etc/homeproxy/scripts/hp_*.sh
```

cron 由 `install.sh` 写入：

```
*/30 * * * * /etc/homeproxy/scripts/hp_check_wan.sh
0 */2 * * * /etc/homeproxy/scripts/hp_full_test.sh
```

## 手动测试

```sh
# 看所有节点延迟
/etc/homeproxy/scripts/hp_full_test.sh
tail -30 /var/log/homeproxy-auto.log

# 只检查主节点
/etc/homeproxy/scripts/hp_check_wan.sh
```

## 配置

环境变量（在脚本开头或 `/etc/profile` 中覆盖）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `HP_API` | `http://127.0.0.1:9090` | Clash API 地址 |
| `HP_TEST_URL` | `http://www.gstatic.com/generate_204` | 测速 URL |
| `HP_TIMEOUT_MS` | `3000` | 单节点超时 |
| `HP_LOG` | `/var/log/homeproxy-auto.log` | 日志路径 |

## 注意

- **HomeProxy 没有导入节点时不要启用**：`dns_redirect=1` 会把全网 DNS 劫持到空的 sing-box，导致解析全超时
- 节点名（label）变化时切换会失败，日志会显示 `找不到节点 [xxx]`
