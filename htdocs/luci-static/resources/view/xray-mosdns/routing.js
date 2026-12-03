'use strict';
'require view';
'require form';
'require uci';
'require ui';
'require network';
'require xray-mosdns.common as xm';

var RULE_TYPES = {
	domain: _('域名'),
	ip: _('IP / CIDR'),
	port: _('端口（TCP / UDP）'),
	app: _('应用协议')
};

var NETWORKS = {
	'tcp,udp': _('全部（TCP + UDP）'),
	'udp': _('仅 UDP'),
	'tcp': _('仅 TCP')
};

/* the values of an "app" rule; what they match is in config.uc (APPS) */
var APPS = {
	bittorrent: _('BT / PT 下载（未加密的连接）'),
	highport: _('非常用端口（加密的 BT / PT、DHT）'),
	quic: _('QUIC（HTTP/3）'),
	call: _('语音视频通话（STUN、SIP）'),
	ssh: _('SSH'),
	mail: _('邮件（SMTP、IMAP、POP3）'),
	remote: _('远程桌面（RDP、VNC）'),
	vpn: _('VPN（WireGuard、OpenVPN、IPsec）'),
	ntp: _('NTP 对时')
};

/* rule values are a uci list; configs written before 0.9 hold one comma separated string */
function ruleValues(sid) {
	return L.toArray(uci.get(xm.CONF, sid, 'value')).join(',').split(/[,\s]+/).filter(function(v) {
		return v.length > 0;
	});
}

/* Rows every install starts with. They are ordinary rules: the presets
   below only switch them on or off and set the default. */
var BUILTIN = {
	builtin_adlist:    { remarks: _('广告（订阅列表）'), rule_type: 'domain', value: 'adlist:all',          outbound: 'block' },
	builtin_cn_domain: { remarks: _('国内域名'),   rule_type: 'domain', value: 'geosite:cn',               outbound: 'direct' },
	builtin_cn_ip:     { remarks: _('国内 IP'),    rule_type: 'ip',     value: 'geoip:cn',                 outbound: 'direct' },
	builtin_noncn:     { remarks: _('非国内域名'), rule_type: 'domain', value: 'geosite:geolocation-!cn',  outbound: 'main' },
	builtin_gfw:       { remarks: _('GFW 列表'),   rule_type: 'domain', value: 'geosite:gfw',              outbound: 'main' }
};

var PRESETS = {
	whitelist: {
		title: _('大陆白名单'),
		descr: _('国内直连，其余走代理。'),
		default_action: 'proxy',
		on: [ 'builtin_cn_domain', 'builtin_cn_ip', 'builtin_noncn' ], off: [ 'builtin_gfw' ]
	},
	gfw: {
		title: _('GFW 列表'),
		descr: _('只有 GFW 列表里的域名走代理，其余直连。'),
		default_action: 'direct',
		on: [ 'builtin_gfw' ], off: [ 'builtin_cn_domain', 'builtin_cn_ip', 'builtin_noncn' ]
	},
	global: {
		title: _('全局'),
		descr: _('除了你自己的规则，全部走代理。'),
		default_action: 'proxy',
		on: [], off: [ 'builtin_cn_domain', 'builtin_cn_ip', 'builtin_noncn', 'builtin_gfw' ]
	}
};

/* A preset is staged like any other edit: nothing changes until Save &
 * Apply. The form's own unsaved edits are taken in first (map.save parses
 * them before running the callback), so they are kept, not overwritten
 * and not lost to a page reload. */
function applyPreset(id, map) {
	var p = PRESETS[id];

	function toggle(name, enabled) {
		if (!uci.get(xm.CONF, name)) {
			if (!enabled)
				return;
			uci.add(xm.CONF, 'rule', name);
			Object.keys(BUILTIN[name]).forEach(function(k) {
				uci.set(xm.CONF, name, k, BUILTIN[name][k]);
			});
		}
		uci.set(xm.CONF, name, 'enabled', enabled ? '1' : '0');
	}

	return map.save(function() {
		uci.set(xm.CONF, 'global', 'default_action', p.default_action);
		p.on.forEach(function(n) { toggle(n, true); });
		p.off.forEach(function(n) { toggle(n, false); });
	});
}

return view.extend({
	load: function() {
		return Promise.all([
			uci.load(xm.CONF),
			xm.exec('geoview.uc', [ 'tags' ]),
			L.resolveDefault(network.getHostHints(), null)
		]);
	},

	render: function(res) {
		var m, s, o;
		var tags = res[1] || {};

		/* browser-native autocomplete for geosite:/geoip: tags in the rule editor */
		var datalists = [ 'geosite', 'geoip' ].map(function(kind) {
			return E('datalist', { 'id': 'xm-' + kind },
				(tags[kind] || []).map(function(t) { return E('option', { 'value': kind + ':' + t }); }));
		});

		m = new form.Map(xm.CONF, _('分流'),
			_('决定哪些流量走代理。规则从上到下匹配，第一条命中的生效，都没命中的按“未命中规则时”处理。域名规则同时决定该域名用哪一路 DNS 解析。'));

		/* ------------------------------------------------------------ policy */
		s = m.section(form.NamedSection, 'global', 'global', _('默认策略'));

		o = s.option(form.ListValue, 'main_target', _('总节点'),
			_('代理流量的默认出口，可以是节点或节点组。规则里的“跟随总节点”也指它。'));
		xm.addNodeChoices(o, { direct: 'direct', groups: true });
		o.default = 'direct';

		o = s.option(form.ListValue, 'default_action', _('未命中规则时'),
			_('总节点为“直连”时，这里无论选什么都是直连。'));
		Object.keys(xm.DEFAULTS).forEach(function(k) { o.value(k, xm.DEFAULTS[k]); });
		o.default = 'proxy';

		/* ------------------------------------------------------------ rules */
		s = m.section(form.GridSection, 'rule', _('规则'),
			_('拖动手柄调整顺序。“国内域名”“广告”这类预置行也是普通规则，可以关掉、改动或挪到任意位置。端口和应用协议规则只对进入 Xray 的流量生效。'));
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.nodescriptions = true;
		s.addbtntitle = _('添加规则');
		s.modaltitle = function(sid) {
			return _('规则') + ' » ' + (uci.get(xm.CONF, sid, 'remarks') || _('新规则'));
		};

		o = s.option(form.Flag, 'enabled', _('启用'));
		o.editable = true;
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'remarks', _('备注'));

		o = s.option(form.ListValue, 'rule_type', _('匹配类型'));
		Object.keys(RULE_TYPES).forEach(function(k) { o.value(k, RULE_TYPES[k]); });
		o.default = 'domain';
		o.textvalue = function(sid) {
			var t = uci.get(xm.CONF, sid, 'rule_type') || 'domain';
			return RULE_TYPES[t] || t;
		};
		/* Saving with the value missing fails, but what is in order is taken
		   over all the same: without this, closing the dialog then leaves the
		   new type with the old type's values. */
		o.write = function(sid, type) {
			var field = { domain: 'value', ip: '_ips', port: '_ports', app: '_apps' }[type];
			var v = this.section.children.filter(function(c) { return c.option == field; })[0];
			if (!v || (v.isValid(sid) && L.toArray(v.formvalue(sid)).length))
				return form.ListValue.prototype.write.apply(this, arguments);
		};

		o = s.option(form.DummyValue, '_value', _('匹配值'));
		o.modalonly = false;
		o.textvalue = function(sid) {
			var all = ruleValues(sid).map(function(v) {
				return uci.get(xm.CONF, sid, 'rule_type') == 'app' ? (APPS[v] || v) : v;
			}).join(', ');
			if (!all.length)
				return null;
			var net = uci.get(xm.CONF, sid, 'rule_type') == 'port' && uci.get(xm.CONF, sid, 'network');
			if (net == 'tcp' || net == 'udp')
				all = net.toUpperCase() + ' ' + all;
			return E('span', { 'title': all }, all.length > 60 ? all.substring(0, 60) + '…' : all);
		};

		/* One input per kind of value, all kept in the uci option "value": the
		   ones not shown must not remove it (retain). `list`: the names the
		   browser offers while typing. */
		function valueOption(type, name, title, descr, list) {
			var o = s.option(form.DynamicList, name, title, descr);
			o.ucioption = 'value';
			o.modalonly = true;
			o.rmempty = false;
			o.retain = true;
			o.depends('rule_type', type);
			o.cfgvalue = function(sid) {
				return (uci.get(xm.CONF, sid, 'rule_type') || 'domain') == type ? ruleValues(sid) : [];
			};
			if (list)
				o.renderWidget = function() {
					var node = form.DynamicList.prototype.renderWidget.apply(this, arguments);
					var input = node.querySelector('input[type="text"]');
					if (input)
						input.setAttribute('list', list);
					return node;
				};
			return o;
		}

		valueOption('domain', 'value', _('域名'),
			_('geosite:google、domain:example.com、full:a.example.com、keyword:abc；adlist:all 表示 DNS 页“广告过滤”标签里订阅的全部列表。'), 'xm-geosite');
		valueOption('ip', '_ips', _('IP / CIDR'), _('192.0.2.0/24、geoip:telegram。'), 'xm-geoip');

		o = s.option(form.ListValue, 'network', _('协议'));
		o.modalonly = true;
		Object.keys(NETWORKS).forEach(function(k) { o.value(k, NETWORKS[k]); });
		o.default = 'tcp,udp';
		o.retain = true;	/* same reason; only port rules look at it */
		o.depends('rule_type', 'port');

		o = valueOption('port', '_ports', _('目标端口'), _('端口或范围，例如 443、1000-2000；全部端口填 1-65535。'));
		o.datatype = 'or(port, portrange)';
		o.placeholder = '1000-2000';

		o = s.option(form.MultiValue, '_apps', _('应用协议'),
			_('可以多选。BT 客户端大多会加密连接，加密后识别不出来，要连“非常用端口”一起选；它会把游戏、语音等使用高位端口的流量也算进去，这条规则建议放在最后。' +
			  'BT / PT 下载和 QUIC 靠嗅探识别。PT 站点和 tracker 的域名另用域名规则：geosite:category-pt、geosite:category-public-tracker。'));
		o.ucioption = 'value';
		o.modalonly = true;
		o.rmempty = false;
		o.retain = true;
		o.display_size = 10;
		o.depends('rule_type', 'app');
		Object.keys(APPS).forEach(function(k) { o.value(k, APPS[k]); });
		o.cfgvalue = function(sid) {
			return ruleValues(sid).filter(function(v) { return APPS.hasOwnProperty(v); });
		};

		o = s.option(form.ListValue, 'outbound', _('出口'));
		xm.addNodeChoices(o, { main: true, direct: 'direct', block: true, groups: true });
		o.default = 'main';
		o.textvalue = function(sid) {
			return xm.targetLabel(uci.get(xm.CONF, sid, 'outbound') || 'main');
		};

		/* ------------------------------------------------------------ devices */
		var macHints = {};
		(res[2] ? res[2].getMACHints() : []).forEach(function(h) {
			macHints[h[0].toLowerCase()] = h[1];
		});
		function macLabel(mac) {
			var hint = macHints[String(mac).toLowerCase()];
			return hint ? '%s (%s)'.format(mac, hint) : mac;
		}

		s = m.section(form.GridSection, 'device', _('按设备分流'),
			_('让某台设备的流量整体走指定出口，先于上面所有规则生效，适合给游戏机或某台电脑做 UDP/TCP 加速，或者让某台设备完全不走代理。设备按 MAC 地址识别；手机默认使用随机 MAC，需要先对这个 Wi-Fi 关闭“私有地址”。只选 UDP 或 TCP 时，其余流量仍按规则处理。'));
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.nodescriptions = true;
		s.addbtntitle = _('添加设备');
		s.modaltitle = function(sid) {
			return _('设备') + ' » ' + (uci.get(xm.CONF, sid, 'remarks') || _('新设备'));
		};

		o = s.option(form.Flag, 'enabled', _('启用'));
		o.editable = true;
		o.default = '1';
		o.rmempty = false;

		o = s.option(form.Value, 'remarks', _('备注'));
		o.placeholder = _('客厅的游戏机');

		o = s.option(form.DynamicList, 'mac', _('MAC 地址'),
			_('可以从已知设备里选，也可以手动输入。一条里填多个地址表示这些设备用同一个出口。'));
		o.datatype = 'macaddr';
		o.rmempty = false;
		Object.keys(macHints).sort().forEach(function(mac) {
			o.value(mac.toUpperCase(), macLabel(mac.toUpperCase()));
		});
		o.textvalue = function(sid) {
			var macs = L.toArray(uci.get(xm.CONF, sid, 'mac'));
			return macs.length ? macs.map(macLabel).join('、') : null;
		};

		o = s.option(form.ListValue, 'network', _('流量'));
		Object.keys(NETWORKS).forEach(function(k) { o.value(k, NETWORKS[k]); });
		o.default = 'tcp,udp';
		o.textvalue = function(sid) {
			return NETWORKS[uci.get(xm.CONF, sid, 'network') || 'tcp,udp'];
		};

		o = s.option(form.ListValue, 'outbound', _('出口'));
		xm.addNodeChoices(o, { main: true, direct: 'direct', groups: true });
		o.default = 'main';
		o.textvalue = function(sid) {
			return xm.targetLabel(uci.get(xm.CONF, sid, 'outbound') || 'main');
		};

		return m.render().then(function(node) {
			var presets = E('div', { 'class': 'cbi-section' }, [
				E('h3', {}, _('快速预设')),
				E('div', { 'class': 'cbi-section-descr' },
					_('一键设置“未命中规则时”并开关对应的预置规则，你自己的规则不受影响。点击后只是暂存，检查无误再“保存并应用”。')),
				E('div', {}, Object.keys(PRESETS).map(function(id) {
					return E('button', {
						'class': 'cbi-button cbi-button-action',
						'style': 'margin-right:.5em',
						'title': PRESETS[id].descr,
						'click': ui.createHandlerFn(this, function() { return applyPreset(id, m); })
					}, PRESETS[id].title);
				}))
			]);
			var first = node.querySelector('.cbi-section');
			if (first)
				first.parentNode.insertBefore(presets, first);
			datalists.forEach(function(d) { node.appendChild(d); });
			return node;
		});
	}
});
