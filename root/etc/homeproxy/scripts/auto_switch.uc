#!/usr/bin/ucode
'use strict';

/*
 * HomeProxy 自动保活与最优节点切换
 * 用法：
 *   auto_switch.uc keepalive   仅检查主节点，异常时才全量测速并切换
 *   auto_switch.uc full        全量测速所有节点，切到最快
 *
 * SPDX-License-Identifier: GPL-2.0-only
 */

import { popen } from 'fs';
import { cursor } from 'uci';
import { urlencode } from 'luci.http';
import { build_outbound_tag_map, get_outbound_tag } from '/etc/homeproxy/scripts/outbound_tag.uc';

const TEST_URL = 'https://www.gstatic.com/generate_204';
const DELAY_TIMEOUT_MS = 5000;
const FETCH_TIMEOUT_MS = 30000;
const MAX_CANDIDATES = 400;

let hp = cursor();
let mode = ARGV[0] || 'keepalive';

function shellquote(s) {
	return `'${replace(s, "'", "'\\''")}'`;
}

function log(msg) {
	system(sprintf('logger -t homeproxy-auto %s', shellquote(msg)));
}

function controllerBase() {
	let raw = hp.get('homeproxy', 'config', 'clash_api_external_controller') || '127.0.0.1:9090';
	let parts = split(raw, ':');
	let port = int(parts[1] || 9090);
	if (port < 1 || port > 65535) return null;
	return 'http://127.0.0.1:' + port;
}

function apiGet(path) {
	let base = controllerBase();
	if (!base) return null;
	let secret = hp.get('homeproxy', 'config', 'clash_api_secret') || '';
	let cmd = sprintf('/usr/bin/wget -qO- -T %d --no-proxy %s %s',
		int((FETCH_TIMEOUT_MS + 999) / 1000),
		secret ? sprintf('--header %s', shellquote('Authorization: Bearer ' + secret)) : '',
		shellquote(base + path));
	let fd = popen(cmd + ' 2>/dev/null');
	if (!fd) return null;
	let out = '';
	for (let line = fd.read('line'); length(line); line = fd.read('line')) out += line;
	fd.close();
	try { return json(trim(out)); } catch (e) { return null; }
}

function proxyDelay(name) {
	let path = sprintf('/proxies/%s/delay?timeout=%d&url=%s',
		replace(urlencode(name), /\+/g, '%20'), DELAY_TIMEOUT_MS, urlencode(TEST_URL));
	let resp = apiGet(path);
	if (!resp || resp.delay == null) return 99999;
	return int(resp.delay);
}

// 直连外网是否可用（判定宽带故障，避免误切换）
function wanOk() {
	for (let host in [ '223.5.5.5', '119.29.29.29', '114.114.114.114' ]) {
		if (system(sprintf('ping -c 2 -W 3 -q %s >/dev/null 2>&1', shellquote(host))) === 0)
			return true;
	}
	return false;
}

function listNodeSections() {
	let out = [];
	hp.foreach('homeproxy', 'node', (s) => {
		let label = s.label;
		if (type(label) === 'string' && length(label))
			push(out, { section: s['.name'], label: label });
	});
	return out;
}

function currentSection() {
	return hp.get('homeproxy', 'config', 'main_node') || '';
}

function switchTo(section, label) {
	if (currentSection() === section) { log(sprintf('already on %s', label)); return true; }
	system('cp -f /etc/config/homeproxy /tmp/homeproxy.auto.bak 2>/dev/null');
	hp.set('homeproxy', 'config', 'main_node', section);
	hp.commit('homeproxy');
	system('/etc/init.d/homeproxy reload >/dev/null 2>&1');
	system('sleep 6');
	// 通过 mixed 端口验证代理链路
	let port = hp.get('homeproxy', 'infra', 'mixed_port') || '5330';
	let code = system(sprintf(
		'http_proxy=%s https_proxy=%s wget -q -O /dev/null -T 8 %s >/dev/null 2>&1',
		shellquote('http://127.0.0.1:' + port), shellquote('http://127.0.0.1:' + port),
		shellquote(TEST_URL)));
	if (code === 0) {
		log(sprintf('switch ok -> %s (%s)', label, section));
		return true;
	}
	log(sprintf('switch failed -> %s (%s), rollback', label, section));
	system('cp -f /tmp/homeproxy.auto.bak /etc/config/homeproxy 2>/dev/null');
	hp.commit('homeproxy');
	system('/etc/init.d/homeproxy reload >/dev/null 2>&1');
	return false;
}

function pickBest() {
	let nodes = listNodeSections();
	if (!length(nodes)) { log('no nodes configured'); return null; }
	if (length(nodes) > MAX_CANDIDATES) nodes = slice(nodes, 0, MAX_CANDIDATES);
	let best = null, bestDelay = 99999;
	for (let n in nodes) {
		let d = proxyDelay(n.label);
		if (d < bestDelay) { bestDelay = d; best = n; }
	}
	if (!best || bestDelay >= 99999) { log('no reachable node'); return null; }
	log(sprintf('fastest: %s %dms', best.label, bestDelay));
	return best;
}

function main() {
	if (!wanOk()) { log('direct internet down, skip'); return 0; }

	if (mode === 'full') {
		let best = pickBest();
		if (!best) return 1;
		switchTo(best.section, best.label);
		return 0;
	}

	// keepalive：只测主节点
	let sec = currentSection();
	if (!sec) { log('no main_node, run full'); let b = pickBest(); if (b) switchTo(b.section, b.label); return 0; }
	let s = hp.get('homeproxy', sec, 'label');
	if (type(s) !== 'string' || !length(s)) { log('main_node has no label'); return 1; }
	let d = proxyDelay(s);
	if (d < 99999) { log(sprintf('main ok: %s %dms', s, d)); return 0; }
	log(sprintf('main dead: %s, 全量测速', s));
	let best = pickBest();
	if (!best) return 1;
	switchTo(best.section, best.label);
	return 0;
}

exit(main());
