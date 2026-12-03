// luci-app-xray-mosdns-x - nftables ruleset
//
// The ruleset is written so that `nft -f` can be re-applied at any time:
// chains and static sets are flushed and refilled inside one transaction,
// while the *_dns sets (filled by mosdns from DNS answers) are only declared,
// never flushed here. That keeps them in step with the mosdns cache across
// reloads; they are flushed separately when the DNS rules change.
//
// Sets: bypass4/6 (never proxied), ipg4_N/ipg6_N (IP rules, in rule order),
// direct4_dns/proxy4_dns and their v6 twins (filled by mosdns), upnp_ports /
// upnp_hosts (filled by upnp.uc from the router's UPnP port mappings),
// upnp_peers (filled by the rules here: whom a mapped port talks to).
//
// Flows for an address that is in the proxy set only (resolved for a proxied
// name and for nothing else) go to an Xray inbound of their own when the
// plan has one (config.uc, dns_inbound): chain do_tproxy_dns, and a second
// conntrack mark bit so that every packet of the flow gets there.
//
// Packet path (prerouting, mangle priority):
//   1. only traffic entering from the LAN devices is considered
//   2. flows already handed to Xray keep going there (conntrack mark)
//   3. flows already decided as direct are left alone (not "new")
//   4. a new flow is classified once, by destination address
'use strict';

import { ipver, note } from 'xray_mosdns.util';

export const TABLE = 'xray-mosdns';

const RESERVED4 = [
	'0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8', '169.254.0.0/16',
	'172.16.0.0/12', '192.168.0.0/16', '224.0.0.0/4', '240.0.0.0/4',
];
const RESERVED6 = [ '::/127', 'fc00::/7', 'fe80::/10', 'ff00::/8' ];

const DNS_SETS = [ 'direct4_dns', 'direct6_dns', 'proxy4_dns', 'proxy6_dns' ];
const DNS_TIMEOUT = '3d';
// fixed number of ordered IP-rule groups, so the ruleset can always be re-applied in place
const IP_GROUPS = 8;

function split_family(list) {
	let r = { v4: [], v6: [] };
	for (let a in list) {
		const v = ipver(a);
		if (v == 4)
			push(r.v4, a);
		else if (v == 6)
			push(r.v6, a);
	}
	return r;
}

function quoted(devs) {
	return join(', ', map(devs, d => `"${d}"`));
}

// The router resolves through mosdns too when its traffic is proxied:
// otherwise names it looks up would never reach the kernel sets, and blocked
// names would come back poisoned. Queries mosdns itself sends to dnsmasq
// carry the self mark and are left alone.
function router_dns(cfg) {
	return !!cfg.global.proxy_router && cfg.dns.redirect;
}

function router_redirect_rule(cfg) {
	return `meta mark != ${cfg.global.self_mark} fib daddr type local meta l4proto { tcp, udp } th dport 53 counter redirect to :${cfg.dns.listen_port}`;
}

function redirect_rule(d, lan) {
	return `iifname { ${lan} } meta l4proto { tcp, udp } th dport 53 counter redirect to :${d.listen_port}`;
}

export function build(cfg, plan, env) {
	const g = cfg.global, d = cfg.dns;
	const T = `inet ${TABLE}`;
	const mark = g.fwmark;
	const lan = quoted(env.lan_devices);
	let out = [];
	// the inbound for proxied names: its conntrack bit is the lowest one the
	// mark does not use
	const dns_in = plan.dns_inbound;
	let dns_bit = 1;
	while (dns_bit & +mark)
		dns_bit <<= 1;
	const dbit = sprintf('0x%x', dns_bit), dboth = sprintf('0x%x', dns_bit | +mark);

	// one chain per device inbound: same exemptions as everyone else, then its own port
	let dev_chains = [];
	for (let inb in plan.device_inbounds) {
		let c = [
			'fib daddr type != unicast return',
			'ip daddr @bypass4 return',
			'ip6 daddr @bypass6 return',
			`meta nfproto ipv4 meta l4proto { tcp, udp } meta mark set ${mark} tproxy ip to :${inb.port} counter accept`,
		];
		if (g.ipv6)
			push(c, `meta nfproto ipv6 meta l4proto { tcp, udp } meta mark set ${mark} tproxy ip6 to :${inb.port} counter accept`);
		else
			push(c, 'return');
		push(dev_chains, [ `dev_${inb.port}`, c ]);
	}

	// ------------------------------------------------------------ set contents
	let bypass = split_family([ ...g.bypass_ips, ...env.node_ips.v4, ...env.node_ips.v6 ]);

	// IP rules keep their order: consecutive rules of one kind share a group,
	// and the groups are tested in sequence. "proxy" here means "must reach
	// Xray", which also covers blocked destinations.
	let groups = [];
	for (let r in plan.rules) {
		if (r.type != 'ip')
			continue;
		const kind = (r.class == 'direct') ? 'direct' : 'proxy';
		let grp = groups[length(groups) - 1];
		if (!grp || grp.kind != kind) {
			grp = { kind, v4: [], v6: [] };
			push(groups, grp);
		}
		const lit = split_family(r.values);
		push(grp.v4, ...lit.v4);
		push(grp.v6, ...lit.v6);
		for (let v in r.values) {
			const m = match(v, /^geoip:([A-Za-z0-9_-]+)$/);
			if (!m || lc(m[1]) == 'private')
				continue;	// negated / private tags stay Xray-only
			const set = g.kernel_split ? env.geoip(m[1]) : null;
			if (set) {
				push(grp.v4, ...set.v4);
				push(grp.v6, ...set.v6);
			}
		}
	}
	// a trailing group that only repeats the default decides nothing
	while (length(groups) && groups[length(groups) - 1].kind == plan.default_class)
		pop(groups);
	// More groups than slots: fold the tail into the last slot of the same
	// kind. That moves those addresses ahead of any group of the other kind
	// in between, so it goes in the log; Xray still sees every rule in order.
	let folded = 0, dropped = 0;
	while (length(groups) > IP_GROUPS) {
		const extra = pop(groups);
		let placed = false;
		for (let i = IP_GROUPS - 1; i >= 0; i--) {
			if (groups[i].kind == extra.kind) {
				push(groups[i].v4, ...extra.v4);
				push(groups[i].v6, ...extra.v6);
				placed = true;
				break;
			}
		}
		placed ? folded++ : dropped++;
	}
	if (folded || dropped)
		note(`ip rules: more direct/proxy alternations than the kernel's ${IP_GROUPS} slots; ` +
		     `${folded} group(s) merged into an earlier one of the same kind` +
		     (dropped ? `, ${dropped} left out of the kernel sets` : '') +
		     ': an address matched by rules of both kinds may be decided differently in the kernel ' +
		     '(merge or reorder IP rules, or set kernel_split 0)');

	let static_sets = {
		bypass4: [ 'ipv4_addr', [ ...RESERVED4, ...bypass.v4 ] ],
		bypass6: [ 'ipv6_addr', [ ...RESERVED6, ...bypass.v6 ] ],
	};
	for (let i = 0; i < IP_GROUPS; i++) {
		static_sets[`ipg4_${i}`] = [ 'ipv4_addr', groups[i]?.v4 ?? [] ];
		static_sets[`ipg6_${i}`] = [ 'ipv6_addr', groups[i]?.v6 ?? [] ];
	}

	// ------------------------------------------------------------ objects
	push(out, `add table ${T}`);
	push(out, `add chain ${T} prerouting { type filter hook prerouting priority mangle; policy accept; }`);
	push(out, `add chain ${T} do_tproxy`);
	push(out, `add chain ${T} do_tproxy_dns`);
	push(out, `add chain ${T} dns_redirect { type nat hook prerouting priority dstnat - 5; policy accept; }`);
	push(out, `add chain ${T} input_guard { type filter hook input priority filter - 5; policy accept; }`);
	// the router's own connections: marked here, re-routed to lo by the policy
	// rule, and picked up by prerouting like everything else
	push(out, `add chain ${T} output { type route hook output priority mangle; policy accept; }`);
	push(out, `add chain ${T} out_mark`);
	push(out, `add chain ${T} out_mark_dns`);
	push(out, `add chain ${T} dns_redirect_out { type nat hook output priority dstnat - 5; policy accept; }`);
	// With the DNS watchdog the redirect chain belongs to it: it is declared
	// here but neither flushed nor filled, so re-applying this file can never
	// point LAN DNS at a mosdns that is not answering.
	const watched = (d.redirect && d.fallback);
	for (let c in [ 'prerouting', 'do_tproxy', 'do_tproxy_dns', 'dns_redirect', 'input_guard', 'output', 'out_mark', 'out_mark_dns', 'dns_redirect_out' ])
		if (!(watched && (c == 'dns_redirect' || c == 'dns_redirect_out')))
			push(out, `flush chain ${T} ${c}`);

	// Device chains come and go with the configuration. A chain cannot be
	// deleted while prerouting still jumps to it, so prerouting is flushed
	// first (above) and stale dev_* chains are removed by fw.sh after loading.
	for (let dc in dev_chains) {
		push(out, `add chain ${T} ${dc[0]}`);
		push(out, `flush chain ${T} ${dc[0]}`);
	}

	for (let name in keys(static_sets)) {
		const s = static_sets[name];
		push(out, `add set ${T} ${name} { type ${s[0]}; flags interval; auto-merge; }`);
		push(out, `flush set ${T} ${name}`);
		if (length(s[1]))
			push(out, `add element ${T} ${name} { ${join(', ', s[1])} }`);
	}
	for (let name in DNS_SETS) {
		const t = (index(name, '6') >= 0) ? 'ipv6_addr' : 'ipv4_addr';
		push(out, `add set ${T} ${name} { type ${t}; flags timeout; timeout ${DNS_TIMEOUT}; }`);
	}
	if (g.upnp_direct) {
		push(out, `add set ${T} upnp_ports { type ipv4_addr . inet_proto . inet_service; flags timeout; }`);
		push(out, `add set ${T} upnp_hosts { type ipv4_addr; flags timeout; }`);
		push(out, `add set ${T} upnp_peers { type ipv4_addr . ipv4_addr . inet_service; size 65536; flags dynamic,timeout; timeout 2h; }`);
	}

	// ------------------------------------------------------------ rules
	// The decision for a new flow, by destination address. Used for traffic
	// entering from the LAN and, with a different "proxy" verdict, for the
	// router's own connections.
	// `named`: the verdict for an address in the proxy set only
	// `upnp`: what port mappings send out directly (LAN traffic only)
	function classify(proxy, named, upnp) {
		let r = [
			'fib daddr type != unicast return',
			'ip daddr @bypass4 return',
			'ip6 daddr @bypass6 return',
		];
		if (!g.ipv6)
			push(r, 'meta nfproto ipv6 return');
		// sent from a port the device had mapped: ahead of the rules, which
		// go by destination and cannot tell a BT peer or tracker
		//
		// BT clients connect to peers over TCP as well, from any port. They
		// try UDP from the mapped port first, then TCP to the same address
		// and port: those are learned, and count while the device has its
		// mapping. Learning is a rule of its own, since a full set ends the
		// rule it is in.
		if (upnp) {
			const peer = 'ip saddr . ip daddr . th dport';
			push(r, `ip saddr . meta l4proto . th sport @upnp_ports update @upnp_peers { ${peer} }`);
			push(r, 'ip saddr . meta l4proto . th sport @upnp_ports return comment "from a UPnP mapped port"');
			push(r, `meta l4proto tcp ip saddr @upnp_hosts ${peer} @upnp_peers update @upnp_peers { ${peer} } return comment "TCP to a peer of a mapped port"`);
		}
		if (!g.kernel_split) {
			push(r, proxy);
			return r;
		}
		// addresses mosdns resolved for a domain rule are the most specific
		// information available, so they are tested before the IP rules.
		// An address learned for both a direct and a proxied name, typically
		// one CDN address serving many sites, cannot be decided by address:
		// such flows go to Xray, which matches the sniffed name against the
		// same rules. Without sniffing Xray could not tell them apart either,
		// and the direct set keeps precedence.
		const shared = 'comment "learned for a direct and a proxied name"';
		if (g.sniffing)
			push(r, `ip daddr @direct4_dns ip daddr @proxy4_dns ${proxy} ${shared}`);
		push(r, 'ip daddr @direct4_dns return');
		push(r, `ip daddr @proxy4_dns ${named}`);
		if (g.ipv6) {
			if (g.sniffing)
				push(r, `ip6 daddr @direct6_dns ip6 daddr @proxy6_dns ${proxy} ${shared}`);
			push(r, 'ip6 daddr @direct6_dns return');
			push(r, `ip6 daddr @proxy6_dns ${named}`);
		}
		for (let i = 0; i < length(groups); i++) {
			const verdict = (groups[i].kind == 'direct') ? 'return' : proxy;
			if (length(groups[i].v4))
				push(r, `ip daddr @ipg4_${i} ${verdict}`);
			if (g.ipv6 && length(groups[i].v6))
				push(r, `ip6 daddr @ipg6_${i} ${verdict}`);
		}
		// only a guess, so it is left to what no rule above claimed
		if (upnp && length(g.upnp_tcp_ports) && plan.default_class != 'direct')
			push(r, `ip saddr @upnp_hosts tcp dport { ${join(', ', g.upnp_tcp_ports)} } return comment "device with a UPnP mapping, ports given by hand"`);
		push(r, (plan.default_class == 'direct') ? 'return' : proxy);
		return r;
	}

	let pre = [];
	if (g.proxy_router) {
		if (dns_in)
			push(pre, `iifname "lo" meta mark ${mark} ct mark & ${dbit} == ${dbit} goto do_tproxy_dns comment "router traffic, to a proxied name"`);
		push(pre, `iifname "lo" meta mark ${mark} goto do_tproxy comment "router traffic, marked in output"`);
	}
	push(pre, `iifname != { ${lan} } return`);
	push(pre, 'meta l4proto != { tcp, udp } return');
	if (d.redirect)
		push(pre, 'meta l4proto { tcp, udp } th dport 53 return comment "handled by dns_redirect"');
	// Per-device targets. Matched on every packet, ahead of the per-flow logic
	// below: a device's UDP has to reach the same Xray inbound for the whole
	// exchange, and a MAC match is stateless, so no flow memory is needed.
	const l4 = { 'tcp,udp': '', tcp: 'meta l4proto tcp ', udp: 'meta l4proto udp ' };
	for (let dev in plan.devices) {
		const src = `ether saddr { ${join(', ', dev.macs)} } ${l4[dev.network]}`;
		push(pre, (dev.class == 'direct')
			? `${src}return comment "device ${dev.name}: direct"`
			: `${src}goto dev_${dev.inbound.port} comment "device ${dev.name}"`);
	}

	if (dns_in)
		push(pre, `ct mark & ${dbit} == ${dbit} goto do_tproxy_dns`);
	push(pre, `ct mark & ${mark} == ${mark} goto do_tproxy`);
	push(pre, 'ct state != new return');
	push(pre, ...classify('goto do_tproxy', dns_in ? 'goto do_tproxy_dns' : 'goto do_tproxy', g.upnp_direct));

	let tp = [
		`ct mark set ct mark | ${mark}`,
		`meta nfproto ipv4 meta l4proto { tcp, udp } meta mark set ${mark} tproxy ip to :${g.tproxy_port} counter accept comment "xray-mosdns"`,
	];
	if (g.ipv6)
		push(tp, `meta nfproto ipv6 meta l4proto { tcp, udp } meta mark set ${mark} tproxy ip6 to :${g.tproxy_port} counter accept comment "xray-mosdns-v6"`);
	let tpd = [];
	if (dns_in) {
		tpd = [
			`ct mark set ct mark | ${dboth}`,
			`meta nfproto ipv4 meta l4proto { tcp, udp } meta mark set ${mark} tproxy ip to :${dns_in.port} counter accept comment "xray-mosdns: a proxied name"`,
		];
		if (g.ipv6)
			push(tpd, `meta nfproto ipv6 meta l4proto { tcp, udp } meta mark set ${mark} tproxy ip6 to :${dns_in.port} counter accept comment "xray-mosdns-v6: a proxied name"`);
	}

	// ------------------------------------------------------------ router traffic
	let outc = [], outm = [], outmd = [], redir_out = [];
	if (g.proxy_router) {
		const protos = (g.proxy_router == 'tcp') ? 'tcp' : '{ tcp, udp }';
		outc = [
			`meta mark ${g.self_mark} return comment "sent by Xray or mosdns"`,
			`meta l4proto != ${protos} return`,
			// the router's lookups go to mosdns through dns_redirect_out, or stay with dnsmasq
			'meta l4proto { tcp, udp } th dport 53 return',
			// Xray's answers to LAN clients belong to flows that prerouting marked;
			// re-routing them to lo would lose them (the client never gets the SYN-ACK)
			'ct direction reply return comment "Xray answering a LAN client"',
			`ct mark & ${mark} == ${mark} goto out_mark`,
			'ct state != new return',
			...classify('goto out_mark', dns_in ? 'goto out_mark_dns' : 'goto out_mark'),
		];
		outm = [
			`ct mark set ct mark | ${mark}`,
			`meta mark set ${mark}`,
		];
		// later packets of such a flow take out_mark: the bit stays on it
		if (dns_in)
			outmd = [
				`ct mark set ct mark | ${dboth}`,
				`meta mark set ${mark}`,
			];
		if (router_dns(cfg) && !watched)
			push(redir_out, router_redirect_rule(cfg));
	}

	let redir = [];
	let guard = [
		// the tproxy listener is only ever reached through the tproxy rule
		`iifname != "lo" fib daddr type local meta l4proto { tcp, udp } th dport { ${join(', ', [ g.tproxy_port, ...map(plan.device_inbounds, i => i.port), ...(dns_in ? [ dns_in.port ] : []) ])} } drop`,
	];
	if (d.redirect) {
		if (!watched)
			push(redir, redirect_rule(d, lan));
		push(guard, `iifname != { "lo", ${lan} } meta l4proto { tcp, udp } th dport ${d.listen_port} drop`);
	}

	push(out, `table ${T} {`);
	for (let c in [ [ 'prerouting', pre ], [ 'do_tproxy', tp ], [ 'do_tproxy_dns', tpd ], ...dev_chains, [ 'dns_redirect', redir ], [ 'input_guard', guard ],
	                [ 'output', outc ], [ 'out_mark', outm ], [ 'out_mark_dns', outmd ], [ 'dns_redirect_out', redir_out ] ]) {
		push(out, `\tchain ${c[0]} {`);
		for (let r in c[1])
			push(out, `\t\t${r}`);
		push(out, '\t}');
	}
	push(out, '}');

	return join('\n', out) + '\n';
};

// the two states of the redirect chain, for the DNS watchdog
export function dns_redirect(cfg, env) {
	const T = `inet ${TABLE}`;
	const flush = `flush chain ${T} dns_redirect\nflush chain ${T} dns_redirect_out\n`;
	let on = flush + `add rule ${T} dns_redirect ${redirect_rule(cfg.dns, quoted(env.lan_devices))}\n`;
	if (router_dns(cfg))
		on += `add rule ${T} dns_redirect_out ${router_redirect_rule(cfg)}\n`;
	return { on, off: flush };
};

// applied after nft.rules whenever the DNS rules (mosdns.yaml) changed
// What a change of the DNS rules makes stale. With sniffing only the direct
// sets: a flow that reaches Xray is decided by the name it carries and the
// rules as they are now, so an address left in a proxy set does no harm,
// while emptying those sets would send every client that still holds an
// answer for a proxied name out directly until it asks again. An address
// left in a direct set never reaches Xray, so those have to go. Without
// sniffing Xray cannot correct anything: all of them.
export function flush_dns(cfg) {
	const sets = cfg?.global?.sniffing ? filter(DNS_SETS, s => index(s, 'direct') == 0) : DNS_SETS;
	return join('\n', map(sets, s => `flush set inet ${TABLE} ${s}`)) + '\n';
};
