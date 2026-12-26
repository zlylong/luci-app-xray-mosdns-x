// luci-app-xray-mosdns-x - Xray configuration (returned as a plain object)
'use strict';

import { fail, hash } from 'xray_mosdns.util';

function stream_settings(n) {
	let st = { network: n.transport, security: 'none' };
	const sni = n.sni ?? n.address;
	const host = n.host ?? n.sni ?? n.address;

	if (n.tls) {
		st.security = 'tls';
		// allowInsecure was removed from Xray 26.x; do not emit it
		st.tlsSettings = { serverName: sni, fingerprint: n.fingerprint };
	}

	switch (n.transport) {
	case 'tcp':
		break;
	case 'ws':
		// "host" by its own key: every Xray this plugin runs on reads it, and
		// 26.12.22 announces the end of the Host entry in "headers"
		st.wsSettings = { path: n.path, host };
		break;
	case 'grpc':
		st.grpcSettings = { serviceName: n.service_name };
		break;
	case 'http':
	case 'h2':
		// Xray has no HTTP/2 transport any more (26.11.9 and 26.12.22 both
		// refuse "network": "http"), and a config with it would stop the
		// whole service at Xray's own check. Name the node here instead.
		fail(`node ${n.name}: transport '${n.transport}' (HTTP/2) is not in Xray any more; use xhttp if the server offers it`);
	case 'xhttp':
		st.xhttpSettings = { path: n.path, host };
		break;
	default:
		fail(`node ${n.name}: unsupported transport '${n.transport}'`);
	}
	return st;
}

// The node address is passed through as configured. Xray resolves a
// hostname itself on every dial (router resolver -> domestic upstream),
// so start-up no longer depends on DNS being reachable and a changed
// node IP is picked up without regenerating the configuration.
function outbound(n, tag) {
	if (!n.address)
		fail(`node ${n.name}: empty address`);

	switch (n.type) {
	case 'hysteria2':
		// Xray >= 26: protocol "hysteria" + hysteria transport (Hysteria2 compatible)
		if (!n.password)
			fail(`hysteria2 node ${n.name} needs password`);
		return {
			tag,
			protocol: 'hysteria',
			settings: { version: 2, address: n.address, port: n.port },
			streamSettings: {
				network: 'hysteria',
				security: 'tls',
				tlsSettings: { serverName: n.sni ?? n.address, alpn: [ 'h3' ] },
				hysteriaSettings: { version: 2, auth: n.password },
			},
		};
	case 'vless':
		if (!n.uuid)
			fail(`vless node ${n.name} needs uuid`);
		return {
			tag,
			protocol: 'vless',
			// Flat outbound settings: Xray 26.12.22 removed the nested
			// "vnext" form, and 26.x before it already took this one.
			settings: { address: n.address, port: n.port, id: n.uuid, encryption: 'none', flow: n.flow },
			streamSettings: stream_settings(n),
		};
	case 'vmess':
		if (!n.uuid)
			fail(`vmess node ${n.name} needs uuid`);
		return {
			tag,
			protocol: 'vmess',
			settings: { address: n.address, port: n.port, id: n.uuid, security: 'auto' },
			streamSettings: stream_settings(n),
		};
	case 'trojan':
		if (!n.password)
			fail(`trojan node ${n.name} needs password`);
		return {
			tag,
			protocol: 'trojan',
			settings: { address: n.address, port: n.port, password: n.password },
			streamSettings: stream_settings(n),
		};
	case 'shadowsocks':
		if (!n.password)
			fail(`shadowsocks node ${n.name} needs password`);
		return {
			tag,
			protocol: 'shadowsocks',
			settings: { address: n.address, port: n.port, method: n.method, password: n.password },
			streamSettings: stream_settings(n),
		};
	}
	fail(`node ${n.name}: unsupported node type '${n.type}'`);
}

// Where blocked connections end. Xray 26.12.22 does this with a "freedom"
// outbound whose firewall refuses everything, and announces the end of
// "blackhole". An Xray before that does not know "firewall", ignores it
// and would send the lot out directly: it gets "blackhole", and so does
// one whose version could not be read (26.12.22 still takes it).
// The redirect is for the same reason: an older Xray run on files written
// for a newer one (the program put back, the service not restarted) dials
// a closed local port instead of the destination. One that knows
// "firewall" applies it before anything else and never dials.
function block_outbound(env) {
	if (!env.xray_firewall)
		return { tag: 'block', protocol: 'blackhole' };
	return {
		tag: 'block',
		protocol: 'freedom',
		settings: {
			redirect: '127.0.0.1:1',
			// what Xray itself makes of "blackhole": closed at once, nothing logged
			firewall: [ { action: 'block', delay: 0, logLevel: 'none' } ],
		},
	};
}

// How a group strategy maps onto an Xray balancer.
//  fastest: leastLoad picks the member with the best probe results
//  ordered: the group watcher probes the members itself and holds the
//           group on one by overriding the balancer (groups.uc). leastLoad
//           with nothing probed for it selects no member, so without an
//           override (none usable, or Xray has just started) the
//           balancer's fallback applies.
function strategy(grp) {
	switch (grp.strategy) {
	case 'roundrobin': return { type: 'roundRobin' };
	case 'random':     return { type: 'random' };
	}
	return { type: 'leastLoad' };
}

export function build(cfg, plan, env) {
	const g = cfg.global;

	// ------------------------------------------------------------ outbounds
	let outbounds = [];
	for (let name in plan.needed)
		push(outbounds, outbound(plan.by_name[name], plan.tag(name)));
	push(outbounds, { tag: 'direct', protocol: 'freedom' });

	// With router traffic proxied, whatever Xray itself sends has to be
	// recognisable or it would be fed straight back into Xray.
	if (g.proxy_router) {
		for (let o in outbounds) {
			o.streamSettings ??= {};
			o.streamSettings.sockopt = { ...(o.streamSettings.sockopt ?? {}), mark: +g.self_mark };
		}
	}
	push(outbounds, block_outbound(env));

	// ------------------------------------------------------------ rules
	let rules = [
		{ type: 'field', inboundTag: [ 'api' ], outboundTag: 'api' },
		{ type: 'field', ip: [ 'geoip:private' ], outboundTag: 'direct' },
	];
	// the watcher's probes: each account to the node of its name, nothing else
	if (plan.probe) {
		for (let t in plan.probe.nodes)
			push(rules, { type: 'field', inboundTag: [ plan.probe.tag ], user: [ t ], outboundTag: t });
		push(rules, { type: 'field', inboundTag: [ plan.probe.tag ], outboundTag: 'block' });
	}
	const node_ips = [ ...env.node_ips.v4, ...env.node_ips.v6 ];
	if (length(node_ips))
		push(rules, { type: 'field', ip: node_ips, outboundTag: 'direct' });

	// The internal SOCKS inbound exists so that mosdns (and the connectivity
	// check) can reach things through the proxy. Without this rule its
	// traffic would fall through the rule table like any other, and with a
	// direct default the "foreign" DNS upstream would be queried directly.
	if (plan.main_class == 'proxy')
		push(rules, { type: 'field', inboundTag: [ 'socks-in' ], ...plan.target('main') });

	// per-device targets come before every rule
	for (let inb in plan.device_inbounds)
		push(rules, { type: 'field', inboundTag: [ inb.tag ], ...plan.target(inb.target) });

	// rules in list order; presets such as "mainland direct" are ordinary rules
	for (let r in plan.rules) {
		let rule = { type: 'field' };
		switch (r.type) {
		case 'domain':
			// subscribed blocklists are answered by mosdns; Xray has no such list
			rule.domain = filter(r.values, v => index(v, 'adlist:') != 0);
			if (!length(rule.domain))
				continue;
			break;
		case 'ip':      rule.ip = r.values; break;
		case 'port':
			if (r.network)
				rule.network = r.network;
			// all ports of one protocol: the protocol says it
			if (!r.network || r.raw != '1-65535')
				rule.port = r.raw;
			break;
		// until 1.0.13; uci-defaults makes port rules of them
		case 'network': rule.network = r.raw; break;
		case 'app':
			for (let m in r.matches)
				push(rules, { ...rule, ...m, ...plan.target(r.outbound) });
			continue;
		}
		push(rules, { ...rule, ...plan.target(r.outbound) });
	}

	// Connections to addresses resolved for a proxied name only (see
	// config.uc, dns_inbound), which no rule above claimed: one with a name
	// sniffed is another site on the same address and goes by the default,
	// as before; one without is taken as the proxied name's. The "protocol"
	// of a rule is what was sniffed, so the first rule is how to say "a name
	// was seen". Without sniffing nothing ever is.
	if (plan.dns_inbound) {
		const from = { type: 'field', inboundTag: [ plan.dns_inbound.tag ] };
		if (g.sniffing)
			push(rules, { ...from, protocol: [ 'http', 'tls', 'quic' ], outboundTag: 'direct' });
		push(rules, { ...from, ...plan.target(plan.dns_inbound.target) });
	}

	// default: whatever no rule claimed
	push(rules, {
		type: 'field', network: 'tcp,udp',
		...(plan.default_class == 'proxy' ? plan.target('main') : { outboundTag: 'direct' }),
	});

	// ------------------------------------------------------------ inbounds
	const sniffing = g.sniffing
		? { enabled: true, destOverride: [ 'http', 'tls', 'quic' ], routeOnly: true }
		: null;

	let tproxy_in = {
		tag: 'tproxy-in',
		port: g.tproxy_port,
		protocol: 'tunnel',
		listen: g.ipv6 ? '::' : '0.0.0.0',
		// followRedirect: use the packet's original destination. Without it the
		// inbound forwards everything to its own (empty) target address.
		// "network" is the key Xray reads; an unknown key is ignored silently and
		// leaves the inbound TCP only
		settings: { network: 'tcp,udp', followRedirect: true },
		streamSettings: { sockopt: { tproxy: 'tproxy' } },
	};
	let socks_in = {
		tag: 'socks-in',
		port: g.socks_port,
		protocol: 'socks',
		listen: '127.0.0.1',
		settings: { udp: true, auth: 'noauth' },
	};
	if (sniffing) {
		tproxy_in.sniffing = sniffing;
		socks_in.sniffing = sniffing;
	}

	// one extra tproxy inbound per device target; nftables steers the devices' packets to it
	let device_in = map(plan.device_inbounds, function(inb) {
		let o = { ...tproxy_in, tag: inb.tag, port: inb.port };
		return o;
	});

	// The access log (a line per connection, into the system log) only at
	// debug and info: otherwise it pushes everything else out of logd's
	// small buffer within the hour.
	let log = { loglevel: g.log_level };
	if (!(g.log_level in [ 'debug', 'info' ]))
		log.access = 'none';

	if (plan.dns_inbound)
		push(device_in, { ...tproxy_in, tag: plan.dns_inbound.tag, port: plan.dns_inbound.port });

	let conf = {
		log: log,
		inbounds: [
			tproxy_in,
			...device_in,
			socks_in,
			// for the group watcher's probes only: an account per probed node
			...(plan.probe ? [ {
				tag: plan.probe.tag, listen: '127.0.0.1', port: plan.probe.port, protocol: 'socks',
				settings: { auth: 'password', accounts: map(plan.probe.nodes, t => ({ user: t, pass: 'probe' })) },
			} ] : []),
			{
				tag: 'api', listen: '127.0.0.1', port: g.api_port,
				protocol: 'dokodemo-door', settings: { address: '127.0.0.1' },
			},
		],
		outbounds,
		stats: {},
		// RoutingService: lets the group watcher and the UI read and pin balancer choices
		api: { tag: 'api', services: [ 'StatsService', 'RoutingService' ] },
		policy: { system: {
			statsInboundUplink: true, statsInboundDownlink: true,
			statsOutboundUplink: true, statsOutboundDownlink: true,
		} },
	};

	// ------------------------------------------------------------ groups
	// AsIs: Xray never resolves a name to make a routing decision. A
	// transparently proxied connection already carries its real destination
	// address (which mosdns handed to the client) next to the sniffed name, so
	// IP rules match that address. IPOnDemand would re-resolve the name with
	// Xray's own DNS and route by an address the client never connected to.
	let routing = { domainStrategy: 'AsIs' };
	let balancers = [], probed = [];
	for (let grp in plan.groups) {
		if (!length(grp.members))
			continue;	// nothing to choose from: targets point at the fallback directly
		const tags = map(grp.members, plan.tag);
		// Xray probes for the groups it chooses in itself
		if (grp.strategy != 'ordered')
			for (let t in tags)
				if (!(t in probed))
					push(probed, t);
		// selectors are prefix matches; every node tag ends in ".node", so a
		// full tag can only match itself
		push(balancers, { tag: grp.tag, selector: tags, strategy: strategy(grp), fallbackTag: grp.fallback_tag });
	}
	if (length(balancers)) {
		// leastLoad does not start without an observatory; with ordered
		// groups only it gets one that probes nothing (no tag begins so)
		conf.burstObservatory = {
			subjectSelector: length(probed) ? probed : [ 'xm-nothing-to-probe' ],
			pingConfig: {
				destination: g.probe_url,
				interval: g.probe_interval, timeout: '5s', sampling: 3,
			},
		};
		routing.balancers = balancers;
	}
	// Every rule tagged, the tag starting with the hash of the whole set:
	// another set of rules has no tag of this one, so it can be added to a
	// running Xray before this one is removed (xray-rules.sh).
	const set = hash(sprintf('%J', rules));
	for (let i = 0; i < length(rules); i++)
		rules[i].ruleTag = `r${set}_${i}`;
	routing.rules = rules;
	conf.routing = routing;

	return conf;
};
