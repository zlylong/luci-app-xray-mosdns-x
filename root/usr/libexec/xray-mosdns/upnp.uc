#!/usr/bin/ucode
// luci-app-xray-mosdns-x - UPnP port mappings, for direct routing
//
//   upnp.uc watch          daemon: keep the kernel sets in step with the mappings
//   upnp.uc once           one round, then exit
//   upnp.uc print [file]   the nft commands for a lease file
//
// BT and PT clients ask the router for a port mapping (UPnP, NAT-PMP, PCP).
// miniupnpd keeps the mappings in its lease file, one per line:
//
//   TCP:51413:192.168.1.20:51413:1764750000:description
//   protocol, external port, device, its port, when it ends, description
//
// The end is in Unix time, 0 when the mapping has none. From that:
//   upnp_ports   device . protocol . port: what is sent from a mapped port
//                (BT over UDP, DHT, UDP trackers) goes out directly
//   upnp_hosts   devices with one port mapped for TCP and UDP, as BT clients
//                do: outgoing TCP peers have a random source port, so their
//                connections to uncommon ports are told by the device
// The rules using them are in nft.uc.
//
// A mapping must not outlive its lease: each element carries the time it has
// left, at most HOLD seconds, and is renewed here while the mapping is
// there. The kernel drops it by itself when the lease ends, or within HOLD
// when this stops. A mapping that is withdrawn goes on the next round.
'use strict';

import * as fs from 'fs';
import { cursor } from 'uci';

const T = 'inet xray-mosdns';
const INTERVAL = 10;	// seconds between looks at the lease file
const RENEW = 60;	// ... between updates of the sets when nothing changed
const HOLD = 180;	// longest an element lasts without one
const LEASES = '/var/run/miniupnpd.leases';

function lease_file() {
	const u = cursor();
	u.load('upnpd');
	return u.get_first('upnpd', 'upnpd', 'upnp_lease_file') || LEASES;
}

// -> { ports: { 'addr . proto . port': seconds left }, hosts: { addr: seconds } }
function parse(text, now) {
	let ports = {}, hosts = {};
	for (let line in split(text, '\n')) {
		const m = match(line, /^(TCP|UDP):[0-9]+:([0-9.]+):([0-9]+):([0-9]+):/);
		if (!m || length(iptoarr(m[2]) ?? []) != 4 || +m[3] < 1 || +m[3] > 65535)
			continue;
		const end = +m[4];
		const left = end ? min(end - now, HOLD) : HOLD;
		if (left < 1)
			continue;
		const key = `${m[2]} . ${lc(m[1])} . ${+m[3]}`;
		ports[key] = max(ports[key] ?? 0, left);
	}
	for (let key in keys(ports)) {
		const p = split(key, ' . ');
		const udp = ports[`${p[0]} . udp . ${p[2]}`];
		if (p[1] == 'tcp' && udp)
			hosts[p[0]] = max(hosts[p[0]] ?? 0, min(ports[key], udp));
	}
	return { ports, hosts };
}

// both sets replaced in one transaction
function commands(leases) {
	let out = '';
	for (let s in [ [ 'upnp_ports', leases.ports ], [ 'upnp_hosts', leases.hosts ] ]) {
		out += `flush set ${T} ${s[0]}\n`;
		const el = map(sort(keys(s[1])), k => `${k} timeout ${s[1][k]}s`);
		if (length(el))
			out += `add element ${T} ${s[0]} { ${join(', ', el)} }\n`;
	}
	return out;
}

function load(text) {
	const p = fs.popen('nft -f - 2>/dev/null', 'w');
	if (!p)
		return false;
	p.write(text);
	return p.close() == 0;
}

let seen = null;	// the lease file as it was then
let known = null;	// the mappings in the sets, as last logged
let renewed = 0;	// when the sets were last written (monotonic), 0 = not

function round() {
	// no file: no mappings (miniupnpd removes it when it starts)
	const text = fs.readfile(lease_file()) ?? '';
	const clk = clock(true)[0];
	// a renewed lease changes the file too
	if (text === seen && renewed && clk - renewed < RENEW)
		return true;
	const leases = parse(text, time());
	const now = join(', ', sort(keys(leases.ports)));
	// fails while the rules are not loaded: tried again on the next round
	if (!load(commands(leases))) {
		renewed = 0;
		return false;
	}
	renewed = clk;
	seen = text;
	// on stderr: procd logs it
	if (now !== known && (known != null || length(now)))
		warn(length(now) ? `UPnP mappings, sent out directly: ${replace(now, / \. /g, ' ')}\n` : 'no UPnP mappings left\n');
	known = now;
	return true;
}

switch (ARGV[0]) {
case 'watch':
	while (true) {
		round();
		sleep(INTERVAL * 1000);
	}
	break;
case 'once':
	exit(round() ? 0 : 1);
case 'print':
	print(commands(parse(fs.readfile(ARGV[1] ?? lease_file()) ?? '', +(getenv('NOW') ?? time()))));
	break;
default:
	warn('usage: upnp.uc watch | once | print [lease file]\n');
	exit(1);
}
