#!/usr/bin/ucode
'use strict';

/*
 * HomeProxy 自动保活与最优节点切换
 *
 *   auto_switch.uc keepalive   只探测主节点；异常时才升级为全量测速
 *   auto_switch.uc full        逐节点切换并测速，切到延迟最低的节点
 *
 * 测速复用官方后端 `ubus call luci.homeproxy_tcping node_tcping`（与 LuCI 测速按钮
 * 同一路径），节点 -> outbound tag 映射、Clash API 鉴权、1 秒节流都由官方实现负责。
 *
 * 注意：gfwlist / bypass_mainland_china 模式下运行时只加载主节点，其余节点
 * 属于 "unloaded"，因此全量测速必须逐个切换主节点再测。
 *
 * SPDX-License-Identifier: GPL-2.0-only
 */

import { popen } from 'fs';
import { cursor } from 'uci';

const COOLDOWN_MS = 1100;      /* 官方后端强制 1 秒节流 */
const RELOAD_TIMEOUT_S = 25;   /* reload 后等待 Clash API 恢复 */
const FAIL_DELAY = 99999;
const LOCK_DIR = '/var/run/homeproxy/auto_switch.lock';

const hp = cursor();

function logmsg(msg) {
	system(sprintf("logger -t homeproxy-auto '%s'",
		replace(replace(msg, "'", ""), "\n", " ")));
}

function nap(ms) {
	/* busybox sleep 不接受小数，毫秒级走 usleep */
	if (ms % 1000 === 0)
		system(sprintf('sleep %d', int(ms / 1000)));
	else
		system(sprintf('sleep %d', int((ms + 999) / 1000)));   /* busybox sleep 只吃整秒 */
}

function shq(s) {
	return `'${replace(s, "'", "'\\''")}'`;
}

/* ---------- 互斥锁：keepalive 与 full 不并发 ---------- */

function lockAge() {
	let fd = popen('cat ' + LOCK_DIR + '/ts 2>/dev/null');
	if (!fd) return 99999;
	let out = trim(fd.read('all') || '');
	fd.close();
	let v = int(out);
	return v > 0 ? v : 99999;
}

function acquireLock() {
	if (system(sprintf('mkdir %s 2>/dev/null', LOCK_DIR)) !== 0) {
		if ((time() - lockAge()) < 1800)
			return false;
		system('rm -rf ' + LOCK_DIR);          /* 残留锁超 30 分钟视为失效 */
		if (system(sprintf('mkdir %s 2>/dev/null', LOCK_DIR)) !== 0)
			return false;
	}
	system(sprintf('echo %d > %s/ts', time(), LOCK_DIR));
	return true;
}

function releaseLock() {
	system('rm -rf ' + LOCK_DIR);
}

/* ---------- 官方测速后端 ---------- */

function tcping(section) {
	let payload = sprintf('{"section":"%s"}', section);
	let fd = popen(sprintf('ubus call luci.homeproxy_tcping node_tcping %s 2>/dev/null', shq(payload)));
	if (!fd)
		return { status: 'error', error: 'ubus unavailable' };
	let out = fd.read('all');
	fd.close();
	let res = null;
	try { res = json(trim(out)); } catch (e) { return { status: 'error', error: 'bad json' }; }
	if (!res)
		return { status: 'error', error: 'empty response' };
	if (res.result !== true)
		return { status: 'retry', error: res.error || 'backend refused' };
	return res;
}

function probe(section) {
	for (let attempt = 0; attempt < 3; attempt++) {
		let r = tcping(section);
		if (r.status === 'retry') {
			nap(COOLDOWN_MS + 300);
			continue;
		}
		let node = r.node;
		if (node && node.status === 'ok' && node.delay != null)
			return int(node.delay);
		return FAIL_DELAY;
	}
	return FAIL_DELAY;
}

/* ---------- 节点与切换 ---------- */

function nodeSections() {
	let out = [];
	hp.foreach('homeproxy', 'node', (s) => {
		if (type(s.label) === 'string' && length(s.label))
			push(out, { section: s['.name'], label: s.label });
	});
	return out;
}

function currentNode() {
	let v = hp.get('homeproxy', 'config', 'main_node');
	return (type(v) === 'string' && v !== 'nil') ? v : '';
}

function currentLabel() {
	let sec = currentNode();
	if (!sec) return '';
	return hp.get('homeproxy', sec, 'label') || '';
}

function apiUp() {
	let raw = hp.get('homeproxy', 'config', 'clash_api_external_controller') || '127.0.0.1:9090';
	let parts = split(raw, ':');
	let port = int(parts[1] || 9090);
	let secret = hp.get('homeproxy', 'config', 'clash_api_secret') || '';
	let hdr = secret ? sprintf('--header %s', shq('Authorization: Bearer ' + secret)) : '';
	return system(sprintf('/usr/bin/wget -qO- -T 3 %s http://127.0.0.1:%d/version >/dev/null 2>&1', hdr, port)) === 0;
}

function reload() {
	system('/etc/init.d/homeproxy reload >/dev/null 2>&1');
	for (let i = 0; i < RELOAD_TIMEOUT_S; i++) {
		if (apiUp())
			return true;
		nap(1000);
	}
	return false;
}

function applyNode(section) {
	hp.set('homeproxy', 'config', 'main_node', section);
	hp.commit('homeproxy');
	hp.load('homeproxy');
}

function rollback(prev) {
	if (!prev) return;
	applyNode(prev);
	reload();
}

/* 切到目标节点并验证延迟，失败回滚 */
function switchAndVerify(section, label) {
	let prev = currentNode();
	applyNode(section);
	if (!reload()) {
		logmsg(sprintf('switch to %s: reload timeout, rollback', label));
		rollback(prev);
		return FAIL_DELAY;
	}
	let d = probe(section);
	if (d < FAIL_DELAY) {
		logmsg(sprintf('switch ok -> %s (%dms)', label, d));
		return d;
	}
	logmsg(sprintf('switch to %s failed (%dms), rollback', label, d));
	rollback(prev);
	return FAIL_DELAY;
}

/* ---------- 直连存活（宽带故障时不误切） ---------- */

function wanOk() {
	for (let host in [ '223.5.5.5', '119.29.29.29', '114.114.114.114' ]) {
		if (system(sprintf('ping -c 2 -W 3 -q %s >/dev/null 2>&1', shq(host))) === 0)
			return true;
	}
	return false;
}

/* ---------- 全量测速（先定义，keepalive 会引用） ---------- */

function full() {
	let nodes = nodeSections();
	if (!length(nodes)) {
		logmsg('no nodes configured');
		return 1;
	}

	let start = currentNode();
	let start_label = currentLabel();
	let best = null, best_delay = FAIL_DELAY, measured = [];

	for (let n in nodes) {
		let d;
		if (n.section === start)
			d = probe(n.section);            /* 已加载的节点直接测 */
		else
			d = switchAndVerify(n.section, n.label);

		push(measured, sprintf('%s=%d', n.label, d));
		if (d < best_delay) {
			best = n;
			best_delay = d;
		}
	}

	logmsg('full result: ' + join(', ', measured));

	if (!best) {
		logmsg('all nodes unreachable, restore ' + (start_label || start));
		rollback(start);
		return 1;
	}

	if (currentNode() !== best.section)
		switchAndVerify(best.section, best.label);

	logmsg(sprintf('best: %s (%dms)', best.label, best_delay));
	return 0;
}

/* ---------- 保活 ---------- */

function keepalive() {
	let sec = currentNode();
	if (!sec) {
		logmsg('no main_node, escalate to full');
		return full();
	}

	let d = probe(sec);
	if (d < FAIL_DELAY) {
		logmsg(sprintf('main ok: %s %dms', currentLabel(), d));
		return 0;
	}

	logmsg(sprintf('main dead: %s, escalate to full', currentLabel()));
	return full();
}

/* ---------- main ---------- */

let mode = ARGV[0] || 'keepalive';

if (!wanOk()) {
	logmsg('direct internet down, skip (WAN issue)');
	exit(0);
}

if (!acquireLock()) {
	logmsg('another auto_switch is running, skip');
	exit(0);
}

let rc = 1;
try {
	rc = (mode === 'full') ? full() : keepalive();
} catch (e) {
	logmsg('exception: ' + e);
	rc = 1;
}

releaseLock();
exit(rc);
