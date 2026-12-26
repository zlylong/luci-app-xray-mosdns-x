#!/usr/bin/ucode
// luci-app-xray-mosdns-x - configuration generator
// Generates xray.json, mosdns.yaml, nft.rules and nft-flush-dns.rules.
//
// usage: gen-config.uc [-o outdir] [-c uci-confdir] [-g geoip.dat]
//                      [-l lan-device]... [-n] [-x xray-version]
//   -g  geoip.dat to extract kernel sets from (default: global.geo_dir)
//   -n  do not resolve node hostnames (bypass set is then IP literals only)
//   -x  the Xray version to write for, e.g. 26.12.22 (default: asked of
//       global.xray_bin)
'use strict';

import * as fs from 'fs';
import { fail, note, ipver, uniq_list, yaml, hash } from 'xray_mosdns.util';
import { load, plan as make_plan } from 'xray_mosdns.config';
import * as xray from 'xray_mosdns.xray';
import * as mosdns from 'xray_mosdns.mosdns';
import * as nft from 'xray_mosdns.nft';
import { country_cached } from 'xray_mosdns.geoip';

let opt = {
	out: '/var/etc/xray-mosdns',
	confdir: null,
	geoip: null,	// default: <global.geo_dir>/geoip.dat
	lan: [],
	resolve: true,
	xray: null,	// default: what the program says
};

for (let i = 0; i < length(ARGV); i++) {
	switch (ARGV[i]) {
	case '-o': opt.out = ARGV[++i]; break;
	case '-c': opt.confdir = ARGV[++i]; break;
	case '-g': opt.geoip = ARGV[++i]; break;
	case '-l': push(opt.lan, ARGV[++i]); break;
	case '-n': opt.resolve = false; break;
	case '-x': opt.xray = ARGV[++i] ?? ''; break;
	default:
		fail(`unknown argument '${ARGV[i]}'`);
	}
}

// ---------------------------------------------------------------- environment
// logical interface names ("lan") -> kernel devices ("br-lan")
function lan_devices(cfg) {
	let devs = [ ...opt.lan, ...cfg.global.lan_devices ];
	if (length(devs))
		return uniq_list(devs);

	let ubus = null;
	try {
		ubus = require('ubus').connect();
	}
	catch (e) {
		ubus = null;
	}
	for (let ifname in cfg.global.lan_ifaces) {
		const st = ubus?.call(`network.interface.${ifname}`, 'status');
		const dev = st?.l3_device ?? st?.device;
		if (dev)
			push(devs, dev);
		else
			note(`interface '${ifname}' has no device yet`);
	}
	if (!length(devs)) {
		note('no LAN device found, falling back to br-lan');
		devs = [ 'br-lan' ];
	}
	return uniq_list(devs);
}

// The router's public addresses, for ECS: those of the interfaces holding
// the default routes. A private or shared one (another router in front,
// carrier-grade NAT) tells a resolver nothing about where we are: none then.
// Also the interfaces to watch: a new address (a PPPoE redial) needs a new
// config. Without one found, every interface that is not LAN or loopback.
function public4(a) {
	const o = map(split(a ?? '', '.'), n => +n);
	if (length(o) != 4)
		return false;
	return !(o[0] == 0 || o[0] == 10 || o[0] == 127 || o[0] >= 224
		|| (o[0] == 100 && o[1] >= 64 && o[1] < 128) || (o[0] == 169 && o[1] == 254)
		|| (o[0] == 172 && o[1] >= 16 && o[1] < 32) || (o[0] == 192 && o[1] == 168));
}

function wan_addresses(cfg) {
	let res = { v4: null, v6: null, ifaces: [] };
	if (!opt.resolve)
		return res;	// the tests: no ubus, no network
	let ubus = null;
	try {
		ubus = require('ubus').connect();
	}
	catch (e) {
		ubus = null;
	}
	const ifs = ubus?.call('network.interface', 'dump')?.interface ?? [];
	const is_default = (i, target) => length(filter(i.route ?? [], r => r.target == target && r.mask == 0)) > 0;
	for (let i in ifs) {
		if (!i.up || !match(i.interface ?? '', /^[A-Za-z0-9_-]+$/))
			continue;
		if (!res.v4 && is_default(i, '0.0.0.0'))
			for (let a in i['ipv4-address'] ?? [])
				if (public4(a.address)) {
					res.v4 = a.address;
					push(res.ifaces, i.interface);
					break;
				}
		if (!res.v6 && is_default(i, '::'))
			for (let a in i['ipv6-address'] ?? [])
				if (match(lc(a.address ?? ''), /^[23][0-9a-f]{0,3}:/)) {
					res.v6 = a.address;
					push(res.ifaces, i.interface);
					break;
				}
	}
	if (!length(res.ifaces))
		res.ifaces = map(filter(ifs, i => match(i.interface ?? '', /^[A-Za-z0-9_-]+$/)
			&& i.interface != 'loopback' && !(i.interface in cfg.global.lan_ifaces)), i => i.interface);
	res.ifaces = uniq_list(res.ifaces);
	return res;
}

// Best effort only: these addresses keep LAN clients that talk to a node
// directly out of the proxy. Nothing breaks when a lookup fails. The names
// are looked up all at once, so a slow resolver costs one timeout, not one
// per node.
function node_ips(cfg, plan) {
	let res = { v4: [], v6: [] };
	let names = {};		// host name -> the nodes using it
	function add(ip) {
		const v = ipver(ip);
		if (v == 4)
			push(res.v4, ip);
		else if (v == 6)
			push(res.v6, ip);
	}
	for (let name in plan.needed) {
		const addr = plan.by_name[name].address;
		if (!addr)
			continue;
		if (ipver(addr))
			add(addr);
		else if (opt.resolve && match(addr, /^[A-Za-z0-9._-]+$/)) {
			if (!names[addr])
				names[addr] = [];
			push(names[addr], name);
		}
	}

	const hosts = keys(names);
	if (length(hosts)) {
		// one background lookup per name, each answer line prefixed with the name
		// (names are checked above to hold nothing the shell would interpret)
		const cmd = join(' ', map(hosts, h => `(resolveip -t 3 '${h}' 2>/dev/null | sed 's/^/${h} /') &`)) + ' wait';
		let answered = {};
		const p = fs.popen(cmd, 'r');
		if (p) {
			for (let line in split(p.read('all') ?? '', '\n')) {
				const f = split(trim(line), /\s+/);
				if (length(f) == 2 && (f[0] in hosts) && ipver(f[1])) {
					answered[f[0]] = true;
					add(f[1]);
				}
			}
			p.close();
		}
		for (let h in hosts)
			if (!answered[h])
				note(`node ${join(', ', names[h])}: could not resolve '${h}' (continuing)`);
	}
	res.v4 = uniq_list(res.v4);
	res.v6 = uniq_list(res.v6);
	return res;
}

for (let dev in opt.lan)
	if (!match(dev, /^[A-Za-z0-9._@-]+$/))
		fail(`invalid device name '${dev}'`);

// The oldest Xray that takes what is written here: outbound settings
// without "vnext" / "servers" (VLESS since 25.9.10, the others 25.10.15).
const XRAY_MIN = [ 25, 10, 15 ];
// from here on Xray blocks with a "freedom" firewall rule (xray.uc)
const XRAY_FIREWALL = [ 26, 12, 22 ];

// Xray's version as [ year, month, day ], from the first line of
// "xray version" ("Xray 26.12.22 (Xray, ...") or from -x. null when there
// is none to read (no program yet, another build's wording): what is
// written then is what every version takes.
function xray_version(bin) {
	let text = opt.xray;
	if (text == null) {
		// the path is checked by load(): no character the shell would interpret
		const p = fs.popen(`'${bin}' version 2>/dev/null`, 'r');
		if (p) {
			text = split(p.read('all') ?? '', '\n')[0];
			p.close();
		}
	}
	const m = match(text ?? '', /^(Xray )?([0-9]+)\.([0-9]+)\.([0-9]+)([^0-9.]|$)/);
	return m ? [ +m[2], +m[3], +m[4] ] : null;
}

function at_least(v, want) {
	for (let i = 0; i < 3; i++)
		if (v[i] != want[i])
			return v[i] > want[i];
	return true;
}

// ---------------------------------------------------------------- generate
const cfg = load(opt.confdir);
if (!opt.geoip)
	opt.geoip = `${cfg.global.geo_dir}/geoip.dat`;

// as configured: the watcher tries the backup itself (ordered groups)
const probe_urls = [ cfg.global.probe_url, cfg.global.probe_url_backup ];
// For the groups Xray probes, the group watcher switches to the backup
// probe target by writing this file
const PROBE_STATE = '/var/run/xray-mosdns-probe';
if (cfg.global.probe_url_backup && trim(fs.readfile(PROBE_STATE) ?? '') == 'backup')
	cfg.global.probe_url = cfg.global.probe_url_backup;
const plan = make_plan(cfg);

fs.mkdir(opt.out);
if (!fs.stat(opt.out))
	fail(`cannot create ${opt.out}`);

// said here with the versions, rather than by Xray about a node's settings
const xver = xray_version(cfg.global.xray_bin);
if (xver && !at_least(xver, XRAY_MIN))
	fail(`Xray ${join('.', xver)} is too old: ${join('.', XRAY_MIN)} or newer is needed (the update page installs the newest)`);

let env = {
	lan_devices: lan_devices(cfg),
	node_ips: node_ips(cfg, plan),
	geoip: null,
	xray_firewall: xver != null && at_least(xver, XRAY_FIREWALL),
};
for (let dev in env.lan_devices)
	if (!match(dev, /^[A-Za-z0-9._@-]+$/))
		fail(`invalid device name '${dev}'`);

// address ranges behind a geoip:<tag> rule value, parsed once per geoip.dat
let geoip_seen = {};
env.geoip = function(tag) {
	tag = lc(tag);
	if (!(tag in geoip_seen)) {
		geoip_seen[tag] = country_cached(opt.geoip, tag, `${opt.out}/geoip-${tag}.json`);
		if (!geoip_seen[tag])
			note(`geoip:${tag} not found in ${opt.geoip}: that rule is applied by Xray only`);
	}
	return geoip_seen[tag];
};

// mosdns refuses to start when a data provider's file is missing: the
// start script has adlist.uc ensure make the merged blocklists (from the
// lists there are) before mosdns starts, once this configuration is the
// one in use; nothing is written there from here

function write(name, data) {
	const tmp = `${opt.out}/.${name}.tmp`;
	if (fs.writefile(tmp, data) == null || !fs.rename(tmp, `${opt.out}/${name}`))
		fail(`cannot write ${opt.out}/${name}: ${fs.error()}`);
}

// ECS: the addresses given, else the router's own
let ecs_ifaces = [];
if (cfg.dns.ecs) {
	if (cfg.dns.ecs_ip)
		cfg.dns.ecs_addr = cfg.dns.ecs_ip;
	else {
		const w = wan_addresses(cfg);
		ecs_ifaces = w.ifaces;
		cfg.dns.ecs_addr = (w.v4 || w.v6) ? { v4: w.v4, v6: w.v6 } : null;
		if (!cfg.dns.ecs_addr)
			note('dns.ecs: the router has no public address (yet): ECS stays off until one of its WAN interfaces comes up with one');
	}
}

const xconf = xray.build(cfg, plan, env);
write('xray.json', sprintf('%.J\n', xconf));
// The routing rules alone, as Xray's API takes them (xray-rules.sh), and a
// name for everything else of xray.json: Xray is restarted when that
// changes, and only then. Rules go into the running Xray.
write('xray-rules.json', sprintf('%.J\n', { routing: { rules: xconf.routing.rules } }));
write('xray.restart', hash(sprintf('%J', { ...xconf, routing: { ...xconf.routing, rules: null } })) + '\n');
const mconf = mosdns.build(cfg, plan);
write('mosdns.yaml', '# generated by luci-app-xray-mosdns-x, do not edit\n' +
	yaml(mconf.conf));
// the rules' own names, a file per rule, and which there are (rule-files.sh
// copies them to where mosdns-x reads them); what the learned addresses
// depend on (the start script flushes them when it changes)
for (let name, text in mconf.files)
	write(name, text);
write('rule-files.list', join('', map(sort(keys(mconf.files)), n => n + '\n')));
write('dns-rules.sum', mconf.sig + '\n');
write('nft.rules', nft.build(cfg, plan, env));
write('nft-flush-dns.rules', nft.flush_dns(cfg));
// only rewritten when it changes: the watchdog re-applies the rule when this file is newer
const redir = nft.dns_redirect(cfg, env);
if (fs.readfile(`${opt.out}/nft-dns-on.rules`) != redir.on)
	write('nft-dns-on.rules', redir.on);
write('nft-dns-off.rules', redir.off);
// what the group watcher and the status page need to talk to the balancers
write('groups.json', sprintf('%.J\n', map(filter(plan.groups, grp => length(grp.members) > 0), grp => ({
	name: grp.name, remarks: grp.remarks, tag: grp.tag, strategy: grp.strategy, failback: grp.failback,
	// "udp": the member's own transport is UDP (the watcher may ask those at another pace)
	members: map(grp.members, m => (plan.by_name[m]?.type == 'hysteria2')
		? { name: m, tag: plan.tag(m), udp: true } : { name: m, tag: plan.tag(m) }),
	fallback: grp.fallback_tag,
}))));
// The values everything else has to use while these files are in effect.
// The start script, fw.sh, the watchdog and the status page read them from
// here rather than from UCI, so a reload that falls back to the previous
// files falls back to the previous ports, mark and table as well. Every
// value is validated above; section names are UCI identifiers.
const g = cfg.global;
write('runtime.env', join('\n', [
	'# generated by luci-app-xray-mosdns-x: the values the files next to this one were made with',
	`XRAY_BIN='${g.xray_bin}'`,
	`MOSDNS_BIN='${cfg.dns.mosdns_bin}'`,
	`GEO_DIR='${g.geo_dir}'`,
	`TPROXY_PORT=${g.tproxy_port}`,
	`API_PORT=${g.api_port}`,
	`SOCKS_PORT=${g.socks_port}`,
	`DNS_PORT=${cfg.dns.listen_port}`,
	`STATS_PORT=${cfg.dns.stats_port}`,
	`LOG_DAYS=${g.log_days}`,
	`QUERY_LOG_MAX=${cfg.dns.query_log_size * 1048576}`,
	`DNS_REDIRECT=${cfg.dns.redirect ? 1 : 0}`,
	`DNS_WATCH=${(cfg.dns.redirect && cfg.dns.fallback) ? 'manage' : 'log-only'}`,
	`FWMARK=${g.fwmark}`,
	`ROUTE_TABLE=${g.route_table}`,
	`IPV6=${g.ipv6 ? 1 : 0}`,
	`KERNEL_SPLIT=${g.kernel_split ? 1 : 0}`,
	`UPNP_DIRECT=${g.upnp_direct ? 1 : 0}`,
	`DEFAULT_ACTION=${g.default_action}`,
	// the group watcher's pace and whether it may switch to the backup probe
	`PROBE_INTERVAL=${g.probe_interval}`,
	`PROBE_INTERVAL_UDP=${g.probe_interval_udp ?? ''}`,
	`PROBE_BACKUP=${g.probe_url_backup ? 1 : 0}`,
	// the watcher's own probes (ordered groups): the inbound and where to ask
	`PROBE_PORT=${plan.probe ? plan.probe.port : ''}`,
	`PROBE_URL='${probe_urls[0]}'`,
	`PROBE_URL_BACKUP='${probe_urls[1] ?? ''}'`,
	`MAIN_TARGET='${match(g.main_target ?? '', /^[A-Za-z0-9_-]+$/) ? g.main_target : ''}'`,
	// ECS from the router's own address: the interfaces whose new address needs a new config
	`ECS_IFACES='${join(' ', ecs_ifaces)}'`,
]) + '\n');

note(sprintf('config generated in %s (main=%s default=%s rules=%d nodes=%d lan=%s split=%s geoip=%s)',
	opt.out, plan.main, plan.default_class, length(plan.rules), length(plan.needed),
	join(',', env.lan_devices), cfg.global.kernel_split ? 'kernel' : 'xray',
	join(',', keys(geoip_seen)) || '-'));
