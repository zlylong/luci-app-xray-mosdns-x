// luci-app-xray-mosdns-x - blocklist lines to mosdns rules (adlist.uc has
// the syntax). A module of its own so the tests reach it through
// tests/adconvert.uc and not through a command of adlist.uc, which rpcd
// runs as root for anyone with write access to this plugin.
'use strict';

import * as fs from 'fs';

const RE_NAME = /^[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?(\.[a-z0-9_]([a-z0-9_-]*[a-z0-9_])?)+$/;
// how a rule's name may end: never empty (replace() with a pattern that can
// match nothing gives the string twice)
const RE_END = /(\^\||\^|\|)$/;
const RE_HOSTS = /^(0\.0\.0\.0|127\.0\.0\.1|::1?|::ffff:0\.0\.0\.0)[ \t]+(.+)$/;
const LOCAL_NAMES = [ 'localhost', 'localhost.localdomain', 'local', 'broadcasthost', 'ip6-localhost', 'ip6-loopback' ];
// $dnsrewrite values that mean "blocked" (lower case): an error answer or an
// empty one (RCODE;; is the long form), a null address, or a name of
// AdGuard's that answers with its block page
const BLOCKING_REWRITES = [ 'nxdomain', 'nxdomain;;', 'refused', 'refused;;', 'noerror;;',
	'0.0.0.0', '::', '127.0.0.1', '::1',
	'ad-block.dns.adguard.com', 'family-block.dns.adguard.com', 'standard-block.dns.adguard.com' ];

// A rule that is a pattern and not a name, as [ [ kind, "regexp:...",
// "keyword:..." ] ], or null. "||" stands for the start of the name or of a
// label, "|" for the very start, "^" and "|" at the end for the end; "*" is
// anything. Without a start (or an end) the name may begin (or go on)
// anywhere. Only names' characters besides: the expression is made of
// those, "\.", ".*" and the anchors, so mosdns can always compile it (one
// it cannot stops it from starting). The keyword is a piece between the
// "*" (which one: below); an ending like ".com" only when it is all there
// is to the pattern. A pattern that names less than two letters or digits
// is not used.
const RE_BODY = /^[a-z0-9_.*-]+$/;
function pattern(kind, line) {
	let s = lc(line), start = '', end = '';
	if (substr(s, 0, 2) == '||') {
		start = '(^|\\.)';
		s = substr(s, 2);
	}
	else if (substr(s, 0, 1) == '|') {
		start = '^';
		s = substr(s, 1);
	}
	const e = match(s, RE_END);
	if (e) {
		end = '$';
		s = substr(s, 0, length(s) - length(e[1]));
	}
	// a bare word is not written as a pattern
	if (!start && !end && index(s, '*') < 0)
		return null;
	if (!match(s, RE_BODY))
		return null;
	s = replace(s, /\*+/g, '*');
	// where the name may go on anyway, "anything" says nothing
	if (!end && substr(s, -1) == '*')
		s = substr(s, 0, length(s) - 1);
	if (!start && substr(s, 0, 1) == '*')
		s = substr(s, 1);
	const chunks = split(s, '*');
	// The keyword: a piece before the last one when it names five letters
	// or digits (the last piece of a pattern with an end is the zone, and
	// "amazonaws.com" is in a great many names, while "reachableads-av."
	// is in next to none); else the longest piece.
	const alnum = c => length(replace(c, /[^a-z0-9]/g, ''));
	let key = '', lead = '';
	for (let i = 0; i < length(chunks); i++) {
		const c = chunks[i], last = (end && length(chunks) > 1 && i == length(chunks) - 1);
		if (last && match(c, /^\.[a-z0-9-]+$/))
			continue;
		if (length(c) > length(key))
			key = c;
		if (!last && alnum(c) >= 5 && length(c) > length(lead))
			lead = c;
	}
	if (length(lead))
		key = lead;
	if (alnum(key) < 2)
		return null;
	const re = start + join('.*', map(chunks, c => replace(c, /\./g, '\\.'))) + end;
	return [ [ kind, `regexp:${re}`, `keyword:${key}` ] ];
}

// returns [ [ kind, rule ], ... ] with kind "block" | "allow", or "-block" |
// "-allow" for a $badfilter line (that rule is taken out of the list);
// false for a line that is no rule, null when the line is not usable
function convert(line) {
	line = trim(line);
	if (!length(line))
		return false;
	const c = substr(line, 0, 1);
	if (c == '!' || c == '#' || c == '[')
		return false;

	let kind = 'block';
	if (substr(line, 0, 2) == '@@') {
		kind = 'allow';
		line = substr(line, 2);
	}

	let m = match(line, RE_HOSTS);
	if (m) {
		// a hosts line may carry several names and a trailing comment
		let res = [];
		for (let name in split(replace(m[2], /#.*$/, ''), /[ \t]+/)) {
			name = lc(name);
			if (match(name, RE_NAME) && !(name in LOCAL_NAMES))
				push(res, [ kind, `full:${name}` ]);
		}
		return length(res) ? res : null;
	}

	// modifiers: $important changes nothing for us; a $dnsrewrite that
	// answers "no such name", refuses, points at a null address or at
	// AdGuard's blocking host is a block (AdGuard's DNS lists write their
	// blocks that way); $badfilter withdraws the rule it is written on;
	// anything else changes the meaning
	let bad = false;
	const d = index(line, '$');
	if (d >= 0) {
		for (let mod in split(substr(line, d + 1), ',')) {
			if (mod == 'important')
				continue;
			if (mod == 'badfilter') {
				bad = true;
				continue;
			}
			const rw = match(mod, /^dnsrewrite=(.*)$/);
			if (!rw || kind != 'block' || !(lc(rw[1]) in BLOCKING_REWRITES))
				return null;
		}
		line = substr(line, 0, d);
	}
	if (bad)
		kind = '-' + kind;

	if (substr(line, 0, 2) == '||') {
		let name = lc(substr(line, 2));
		name = replace(name, RE_END, '');
		return match(name, RE_NAME) ? [ [ kind, `domain:${name}` ] ] : pattern(kind, line);
	}
	if (substr(line, 0, 1) == '|') {
		let name = lc(replace(substr(line, 1), RE_END, ''));
		return match(name, RE_NAME) ? [ [ kind, `full:${name}` ] ] : pattern(kind, line);
	}

	// a plain name, possibly followed by a comment
	const name = lc(trim(replace(line, /[ \t]#.*$/, '')));
	return match(name, RE_NAME) ? [ [ kind, `full:${name}` ] ] : pattern(kind, line);
}

// wild_path, keys_path: where the block rules that are patterns go (see the top)
export function convert_file(src, block_path, allow_path, wild_path, keys_path) {
	// The rules this list withdraws ($badfilter), looked for first: such a
	// line may stand before its rule or after it. By what the rule converts
	// to, so the same rule written with $important goes as well.
	let gone = {}, line;
	let fin = fs.open(src, 'r');
	if (!fin)
		return null;
	while ((line = fin.read('line')) != null && length(line)) {
		if (index(line, 'badfilter') < 0)
			continue;
		for (let r in (convert(line) || []))
			if (substr(r[0], 0, 1) == '-')
				gone[`${substr(r[0], 1)} ${r[1]}`] = true;
	}
	fin.close();

	fin = fs.open(src, 'r');
	const fb = fs.open(block_path, 'w');
	const fa = fs.open(allow_path, 'w');
	const fw = fs.open(wild_path, 'w');
	const fk = fs.open(keys_path, 'w');
	if (!fin || !fb || !fa || !fw || !fk)
		return null;
	let st = { rules: 0, allow: 0, skipped: 0 };
	while ((line = fin.read('line')) != null && length(line)) {
		const res = convert(line);
		if (res === false)
			continue;
		if (res == null) {
			st.skipped++;
			continue;
		}
		for (let r in res) {
			if (substr(r[0], 0, 1) == '-' || gone[`${r[0]} ${r[1]}`])
				continue;
			if (r[0] == 'block' && r[2]) {
				fw.write(r[1] + '\n');
				fk.write(r[2] + '\n');
				st.rules++;
			}
			else if (r[0] == 'block') {
				fb.write(r[1] + '\n');
				st.rules++;
			}
			else {
				fa.write(r[1] + '\n');
				st.allow++;
			}
		}
	}
	fin.close();
	fb.close();
	fa.close();
	fw.close();
	fk.close();
	return st;
};
