#!/bin/sh
# The helpers behind the node and overview pages: latency.sh against a local
# listener, traffic.sh against a stand-in for `xray api statsquery`, the
# JSON that update.sh prints, log.sh and querylog.uc against sample log
# files. tests/check.py checks the results.
# Runs inside an OpenWrt rootfs with ucode-mod-socket; it replaces
# /etc/config/xray-mosdns for the duration of the run.
# usage: tests/scripts.sh <repo> <outdir>
REPO=${1:-.}; OUT=${2:-/tmp/xm-test}/scripts
LX="$REPO/root/usr/libexec/xray-mosdns"
CONF=/etc/config/xray-mosdns
PORT=47231
rc=0
rm -rf "$OUT"; mkdir -p "$OUT"

# $1 result name (.json unless it has an extension), then the command;
# stdout is the result
run() {
	name=$1; shift
	case $name in *.*) f=$name ;; *) f=$name.json ;; esac
	if "$@" > "$OUT/$f" 2> "$OUT/$name.err"; then
		echo "script $name: ok"
	else
		echo "script $name: exit $?"; cat "$OUT/$name.err"; rc=1
	fi
}

# the kernel completes handshakes on a listening socket without accept();
# the socket has to stay referenced, or it is closed right away
ucode -l socket -e "
	const s = socket.listen('127.0.0.1', $PORT);
	if (!s) {
		warn('listen: ', socket.error(), '\n');
		exit(1);
	}
	sleep(60000);
" &
LISTENER=$!
sleep 1
echo "$PORT" > "$OUT/port"

[ -f "$CONF" ] && cp "$CONF" "$OUT/conf.saved"
cat > "$CONF" <<EOF
config global 'global'
	option xray_bin '/opt/bin/xray-core'

config node 'n1'
	option type 'vless'
	option address '127.0.0.1'
	option port '$PORT'

config dns 'dns'
	option query_log '1'
EOF

run lat-node    "$LX/latency.sh" n1
run lat-missing "$LX/latency.sh" nosuch
# rpcd passes any arguments: no address but a node's is tried
run lat-target  "$LX/latency.sh" --target "127.0.0.1:$PORT"
run lat-notnode "$LX/latency.sh" dns
run lat-extra   "$LX/latency.sh" n1 "127.0.0.1:$PORT"

cat > "$OUT/fake-xray" <<'EOF'
#!/bin/sh
[ "$1 $2" = "api statsquery" ] || exit 1
cat <<'JSON'
{"stat":[
 {"name":"outbound>>>a.node>>>traffic>>>uplink","value":"100"},
 {"name":"outbound>>>a.node>>>traffic>>>downlink","value":"900"},
 {"name":"outbound>>>b.node>>>traffic>>>uplink","value":5000},
 {"name":"outbound>>>b.node>>>traffic>>>downlink"},
 {"name":"outbound>>>direct>>>traffic>>>uplink","value":"7"},
 {"name":"outbound>>>hk.group>>>traffic>>>uplink","value":"7"},
 {"name":"inbound>>>tproxy>>>traffic>>>uplink","value":"7"},
 {"name":"bogus","value":"1"}
]}
JSON
EOF
printf '#!/bin/sh\necho "not json"\n' > "$OUT/garbage-xray"
chmod +x "$OUT/fake-xray" "$OUT/garbage-xray"

run traffic      env XRAY="$OUT/fake-xray" "$LX/traffic.sh"
run traffic-bad  env XRAY="$OUT/garbage-xray" "$LX/traffic.sh"
run traffic-down env XRAY="$OUT/no-such-xray" "$LX/traffic.sh"

run update-versions env UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" versions
# this package's version: from apk, or from opkg where there is no apk
mkdir -p "$OUT/pm-apk" "$OUT/pm-opkg"
cat > "$OUT/pm-apk/apk" <<'EOF'
#!/bin/sh
[ "$*" = "info -e -v luci-app-xray-mosdns-x" ] && echo luci-app-xray-mosdns-x-9.9.9-r1
exit 0
EOF
printf '#!/bin/sh\nexit 1\n' > "$OUT/pm-opkg/apk"
cat > "$OUT/pm-opkg/opkg" <<'EOF'
#!/bin/sh
if [ "$*" = "status luci-app-xray-mosdns-x" ]; then
	echo "Package: luci-app-xray-mosdns-x"
	echo "Version: 8.8.8-r2"
	echo "Status: install user installed"
fi
exit 0
EOF
chmod +x "$OUT/pm-apk/apk" "$OUT/pm-opkg/apk" "$OUT/pm-opkg/opkg"
run update-versions-apk  env PATH="$OUT/pm-apk:$PATH" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" versions
run update-versions-opkg env PATH="$OUT/pm-opkg:$PATH" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" versions

# this package's releases: a check asks GitHub (a stand-in for curl answers
# with the tag in $OUT/app-tag) and remembers the answer for `versions`
mkdir -p "$OUT/pm-curl"
cat > "$OUT/pm-curl/curl" <<EOF
#!/bin/sh
printf '{\n  "url": "x",\n  "tag_name": "%s",\n  "name": "n"\n}\n' "\$(cat "$OUT/app-tag")"
EOF
chmod +x "$OUT/pm-curl/curl"
AP="$OUT/pm-apk:$OUT/pm-curl:$PATH"
echo "v9.9.10" > "$OUT/app-tag"
run app-check-newer    env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" check
run app-versions-newer env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" versions
echo "v9.9.9" > "$OUT/app-tag"
run app-check-same     env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" check
echo "v9.10" > "$OUT/app-tag"
run app-check-minor    env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" check
echo "v9.9.08" > "$OUT/app-tag"
run app-check-older    env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" check
# not a version number: not shown, not remembered (the last good answer stays)
echo 'v1<img src=x>' > "$OUT/app-tag"
run app-check-junk     env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" check
run app-versions-junk  env PATH="$AP" UPD_TEST_DIR="$OUT/upd" "$LX/update.sh" versions

# the geo schedule: day of the week and hour from the config; junk means
# every day at 4, and the line is replaced, not added again
CR="$OUT/cron-root"
uci set xray-mosdns.global.geo_update_hour='6'
uci set xray-mosdns.global.geo_update_day='1'
uci commit xray-mosdns
run cron-weekly        env UPD_TEST_DIR="$CR" "$LX/update.sh" cron-install
grep 'xray-mosdns-geo-auto' "$CR/etc/crontabs/root" > "$OUT/cron-weekly.txt"
run cron-weekly-status env UPD_TEST_DIR="$CR" "$LX/update.sh" cron-status
uci set xray-mosdns.global.geo_update_hour='x'
uci set xray-mosdns.global.geo_update_day='9'
uci commit xray-mosdns
run cron-junk          env UPD_TEST_DIR="$CR" "$LX/update.sh" cron-install
grep 'xray-mosdns-geo-auto' "$CR/etc/crontabs/root" > "$OUT/cron-junk.txt"

# What rpcd may pass to the scripts it runs as root, beyond what the pages
# send: refused before anything is run or written (a stand-in curl notes
# when it is called).
NEG="$OUT/neg"; mkdir -p "$NEG/bin"
printf '#!/bin/sh\necho "$*" >> "%s/curl-ran"\necho "200 0.01"\n' "$NEG" > "$NEG/bin/curl"
chmod +x "$NEG/bin/curl"
printf 'url = "http://127.0.0.1:1/"\noutput = "%s/written"\n' "$NEG" > "$NEG/curl.conf"
neg() { # $1 = name, the rest = the command; its output and exit code
	n=$1; shift
	out=$(env PATH="$NEG/bin:$PATH" UPD_TEST_DIR="$NEG/root" TMPDIR="$NEG/tmp" "$@" 2>&1); nrc=$?
	echo "$n rc=$nrc $(printf '%s' "$out" | tr '\n' ' ')"
}
{
	neg cc-config  "$LX/check-connect.sh" "-K$NEG/curl.conf"
	neg cc-url     "$LX/check-connect.sh" "http://127.0.0.1:1/"
	neg cc-extra   "$LX/check-connect.sh" google "-K$NEG/curl.conf"
	echo "cc-curl-before-good $([ -e "$NEG/curl-ran" ] && echo ran || echo none)"
	neg cc-good    "$LX/check-connect.sh" aliyun
	echo "cc-curl-good $(cat "$NEG/curl-ran" 2>/dev/null)"
	neg imp-other  "$LX/import-links.sh" /etc/passwd
	neg imp-extra  "$LX/import-links.sh" /var/run/xray-mosdns-import.txt /etc/passwd
	neg upd-file   "$LX/update.sh" xray-file "$NEG/curl.conf"
	neg upd-mfile  "$LX/update.sh" mosdns-file "$NEG/curl.conf"
	neg upd-gdir   "$LX/update.sh" geo-dir "$NEG"
	neg upd-extra  "$LX/update.sh" versions extra
	neg upd-tag    "$LX/update.sh" geo 'v1/../../x'
	neg upd-dots   "$LX/update.sh" geo '..'
	neg ad-convert ucode -L "$REPO/root/usr/share/ucode" "$LX/adlist.uc" convert "$NEG/curl.conf" "$NEG/c1" "$NEG/c2" "$NEG/c3" "$NEG/c4"
	echo "ad-convert-wrote $(ls "$NEG" | grep -c '^c[1-4]$')"
	# a program path into /tmp (where the LuCI file API may write an executable file)
	uci set xray-mosdns.global.xray_bin='/var/run/xray-mosdns-import.txt'
	uci commit xray-mosdns
	neg bin-versions "$LX/update.sh" versions
	neg bin-xray     "$LX/update.sh" xray
	uci set xray-mosdns.global.xray_bin='/usr/lib/../../tmp/x'
	uci commit xray-mosdns
	neg bin-dotdot   "$LX/update.sh" versions
	uci set xray-mosdns.global.xray_bin='/opt/bin/xray-core'
	uci commit xray-mosdns
	# the generator: no runtime.env with such a program in it
	mkdir -p "$NEG/conf" "$NEG/gen"
	sed "s#^config global 'global'#&\n\toption xray_bin '/var/run/x'#" "$REPO/tests/fixtures/gfw/xray-mosdns" > "$NEG/conf/xray-mosdns"
	neg gen-bin ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" \
		-o "$NEG/gen" -c "$NEG/conf" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n
	echo "gen-bin-env $([ -e "$NEG/gen/runtime.env" ] && echo written || echo none)"
	# a node in use on the HTTP/2 transport Xray no longer has: named by the
	# generator, not left for Xray's own check to stop the service with
	for t in http h2; do
		mkdir -p "$NEG/conf-$t" "$NEG/gen-$t"
		sed "s#option transport 'grpc'#option transport '$t'#" "$REPO/tests/fixtures/balance/xray-mosdns" > "$NEG/conf-$t/xray-mosdns"
		neg "gen-$t" ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" \
			-o "$NEG/gen-$t" -c "$NEG/conf-$t" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n
		echo "gen-$t-set $(grep -c "option transport '$t'" "$NEG/conf-$t/xray-mosdns") $([ -e "$NEG/gen-$t/xray.json" ] && echo written || echo none)"
	done
	# What depends on Xray's version, asked of the program (a stand-in that
	# says one) or given with -x: how "block" is written, and an Xray too
	# old for the node settings is named before anything is written.
	mkdir -p "$NEG/xbin"
	for v in 26.12.22 27.1.2 26.11.9 25.10.15 25.9.11 1.8.24; do
		printf '#!/bin/sh\n[ "$1" = version ] && echo "Xray %s (Xray, Penetrates Everything.) 0000000 (go1.27.5 linux/amd64)"\n' "$v" > "$NEG/xbin/xray-$v"
		chmod +x "$NEG/xbin/xray-$v"
		mkdir -p "$NEG/conf-x$v" "$NEG/gen-x$v"
		sed "s#^config global 'global'#&\n\toption xray_bin '$NEG/xbin/xray-$v'#" "$REPO/tests/fixtures/chnroute/xray-mosdns" > "$NEG/conf-x$v/xray-mosdns"
		neg "gen-x$v" ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" \
			-o "$NEG/gen-x$v" -c "$NEG/conf-x$v" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n
		echo "gen-x$v-set $(grep -c "option xray_bin '$NEG/xbin/xray-$v'" "$NEG/conf-x$v/xray-mosdns") $([ -e "$NEG/gen-x$v/xray.json" ] && echo written || echo none)"
	done
	# -x instead of asking: the stand-in is an old one, the version given wins
	for v in 26.12.22 26.12.21 junk; do
		mkdir -p "$NEG/gen-opt$v"
		neg "gen-opt$v" ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" \
			-o "$NEG/gen-opt$v" -c "$NEG/conf-x25.9.11" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n -x "$v"
	done
	# Group members on UDP (Hysteria2) are marked for the watcher, which
	# asks them at global.probe_interval_udp; one that is no duration is refused.
	for v in 30m soon; do
		mkdir -p "$NEG/conf-udp$v" "$NEG/gen-udp$v"
		{
			sed -e "s#^config global 'global'#&\n\toption probe_interval_udp '$v'#" -e "s#option main_target 'hk1'#option main_target 'mix'#" \
				"$REPO/tests/fixtures/gfw/xray-mosdns"
			printf "\nconfig node 'tj'\n\toption enabled '1'\n\toption type 'trojan'\n\toption address '198.51.100.9'\n\toption password 'pw'\n\toption tls '1'\n"
			printf "\nconfig group 'mix'\n\toption strategy 'ordered'\n\tlist member 'tj'\n\tlist member 'hk1'\n"
		} > "$NEG/conf-udp$v/xray-mosdns"
		neg "gen-udp$v" ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" \
			-o "$NEG/gen-udp$v" -c "$NEG/conf-udp$v" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n
		echo "gen-udp$v-set $(grep -c "option probe_interval_udp '$v'" "$NEG/conf-udp$v/xray-mosdns") $(grep -c "option main_target 'mix'" "$NEG/conf-udp$v/xray-mosdns") $([ -e "$NEG/gen-udp$v/groups.json" ] && echo written || echo none)"
	done
	echo "neg-written $([ -e "$NEG/written" ] && echo yes || echo no)"
} > "$OUT/neg.txt" 2>&1

# Names in /tmp (or a shared directory) someone else made first: the query
# log is made root's own, the trim uses a copy of its own, pruning leaves
# other users' files alone, and blocklists in a directory others can change
# are left out of mosdns.
OWN="$NEG/own"; mkdir -p "$OWN/tt"
eval "$(sed -n '/^own_log()/,/^}/p' "$REPO/root/etc/init.d/xray-mosdns")"
eval "$(sed -n '/^trim_log()/,/^}/p' "$LX/dns-watchdog.sh")"
{
	Q="$OWN/q.log"
	echo theirs > "$Q"; chown 1000 "$Q"
	own_log "$Q"; echo "log-theirs rc=$? $(ls -ln "$Q" | awk '{print $1, $3}') size=$(wc -c < "$Q" | tr -d ' ')"
	rm -f "$Q"; echo victim > "$OWN/victim"; ln -s "$OWN/victim" "$Q"
	own_log "$Q"; echo "log-link rc=$? $([ -L "$Q" ] && echo link || echo file) $(cat "$OWN/victim")"
	echo keep > "$Q"; chmod 644 "$Q"
	own_log "$Q"; echo "log-ours rc=$? $(ls -ln "$Q" | awk '{print $1}') $(cat "$Q")"
	LOG="$OWN/t.log"; LOG_MAX=200; QUERY_LOG_MAX=
	i=0; while [ $i -lt 40 ]; do echo "query line $i"; i=$((i + 1)); done > "$LOG"
	chown 1000 "$LOG"
	TMPDIR="$OWN/tt" trim_log; echo "trim-theirs $(wc -c < "$LOG" | tr -d ' ')"
	chown 0 "$LOG"
	TMPDIR="$OWN/tt" trim_log; echo "trim-ours $(wc -c < "$LOG" | tr -d ' ') $(tail -n 1 "$LOG") left=$(ls -A "$OWN/tt" | wc -l | tr -d ' ')"
	echo "2000-01-01T00:00:00 old line" > "$OWN/p.log"; chown 1000 "$OWN/p.log"
	echo "prune-theirs $(LOGS_FILES="$OWN/p.log" LOGS_DAYS=30 LOGS_NOW=1763730000 "$LX/logs.uc" prune) $(cat "$OWN/p.log")"
	# the generator and a shared blocklist directory: others may write to it (no
	# sticky bit), then not
	mkdir -p "$OWN/share" "$OWN/conf"
	sed "s#option dir '/tmp/xm-adlists'#option dir '$OWN/share'#" "$REPO/tests/fixtures/groups/xray-mosdns" > "$OWN/conf/xray-mosdns"
	for m in 777 755; do
		chmod $m "$OWN/share"; mkdir -p "$OWN/gen$m"
		out=$(ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" \
			-o "$OWN/gen$m" -c "$OWN/conf" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n 2>&1); nrc=$?
		echo "gen-share$m rc=$nrc lists=$(grep -c "$OWN/share/xray-mosdns/block.txt" "$OWN/gen$m/mosdns.yaml") $(printf '%s' "$out" | grep -o 'adblock.dir: .*not used')"
	done
	# xray_mosdns.util's dir_unsafe on its own
	mkdir -p "$OWN/d/sticky/sub" "$OWN/d/open/sub" "$OWN/d/theirs" "$OWN/d/gw"
	chmod 1777 "$OWN/d/sticky"; chmod 777 "$OWN/d/open"; chown 1000 "$OWN/d/theirs"; chmod 775 "$OWN/d/gw"
	ln -s "$OWN/d/open" "$OWN/d/link"
	for p in sticky/sub sticky/new open/sub theirs theirs/new gw link/sub; do
		echo "dir-$p $(ucode -L "$REPO/root/usr/share/ucode" -e "import { dir_unsafe } from 'xray_mosdns.util'; print(dir_unsafe('$OWN/d/$p') ?? 'ok')")"
	done
} > "$OUT/own.txt" 2>&1

# jstr on its own, with every character that needs escaping
eval "$(grep '^jstr()' "$REPO/root/usr/share/xray-mosdns/update-lib.sh")"
jstr "$(printf 'quote " backslash \\ tab \t newline \n end')" > "$OUT/jstr.json"

# upnp.uc on a lease file as miniupnpd 2.3.9 writes it: BT (both protocols,
# any description), a TCP-only service without an end, one that is nearly
# over, one that is, a second mapping of the same port, junk
cat > "$OUT/upnp.leases" <<'EOF'
TCP:51413:192.168.1.20:51413:1796317263:qBittorrent/5.0
UDP:51413:192.168.1.20:51413:1796317263:a:b c
TCP:32400:192.168.1.30:32400:0:plex
UDP:6000:192.168.1.40:6000:1796313708:short
TCP:6000:192.168.1.40:6000:1796313800:longer
UDP:7000:192.168.1.50:7000:1796313700:over
TCP:7000:192.168.1.50:7000:1796317263:udp is over
TCP:51414:192.168.1.20:51413:1796313750:same port again
TCP:1:300.1.1.1:22:0:bad address
TCP:1:192.168.1.9:0:0:bad port
TCP:1:192.168.1.9:22
EOF
run upnp.txt       env NOW=1796313700 "$LX/upnp.uc" print "$OUT/upnp.leases"
run upnp-none.txt  "$LX/upnp.uc" print /nonexistent

# log.sh against a stand-in for logread and a mosdns log file; xray_bin is
# /opt/bin/xray-core in the config above
cat > "$OUT/syslog.txt" <<'EOF'
Sat Nov 21 13:00:00 2026 daemon.info procd: Instance xray-mosdns::xray s in a crash loop 6 crashes, 0 seconds since last crash
Sat Nov 21 13:00:01 2026 daemon.err xray-core[101]: Xray started
Sat Nov 21 13:00:02 2026 daemon.err xray[102]: some other xray binary
Sat Nov 21 13:00:03 2026 daemon.err mosdns[201]: failed to load config
Sat Nov 21 13:00:04 2026 daemon.info procd: Instance xray-mosdns::mosdns s in a crash loop 6 crashes, 0 seconds since last crash
Sat Nov 21 13:00:05 2026 user.notice xray-mosdns: nft table rebuilt
Sat Nov 21 13:00:06 2026 user.notice xray-mosdns-gen: ERROR: bad config
Sat Nov 21 13:00:07 2026 daemon.err groups.uc[301]: watcher warning
Sat Nov 21 13:00:08 2026 daemon.err dns-watchdog.sh[401]: watchdog warning
Sat Nov 21 13:00:08 2026 daemon.err upnp.uc[402]: no UPnP mappings left
Sat Nov 21 13:00:09 2026 daemon.info procd: Instance xray-mosdns::dnswatch s in a crash loop 6 crashes, 0 seconds since last crash
Sat Nov  1 13:00:10 2026 daemon.info dnsmasq[501]: xray-mosdns: not ours
Sat Nov 21 13:00:11 2026 daemon.info procd: Instance other::xray s in a crash loop 6 crashes, 0 seconds since last crash
Sat Nov 21 13:00:12 2026 kern.info kernel: [    1.000000] xray-mosdns: not ours either
not a log line
EOF
printf '#!/bin/sh\ncat %s/syslog.txt\n' "$OUT" > "$OUT/fake-logread"
chmod +x "$OUT/fake-logread"
cat > "$OUT/mosdns-x.log" <<'EOF'
2026-11-21T13:00:00.000+0800	INFO	server started
{"level":"info","ts":1763730000.5,"logger":"cache","msg":"cache hit rate","rate":0.5}
{"level":"info","time":"2025-11-21T13:00:01.000Z","logger":"_query_summary","msg":"query summary","uqid":7,"client":"192.168.1.2","protocol":"udp","qname":"example.com.","qtype":1,"qclass":1,"resp_rcode":0,"elapsed":"2.1ms"}
{"level":"warn","ts":1763730002.25,"msg":"upstream error","error":"timeout"}
{"level":"warn","time":"2025-11-21T21:00:03.500+08:00","logger":"forward_remote","msg":"upstream err","addr":"tcp://8.8.8.8:53"}
EOF
logsh() { env TZ=UTC LOGREAD="$OUT/fake-logread" MOSDNS_LOG="$OUT/mosdns-x.log" "$LX/log.sh" "$@"; }

run log-xray.txt   logsh xray
run log-mosdns.txt logsh mosdns
run log-app.txt    logsh app
run log-all.txt    logsh
run log-legacy.txt logsh 300
run log-tail.txt   logsh app 2
if logsh nonsense >/dev/null 2>&1; then
	echo "script log-bad: an unknown source was accepted"; rc=1
else
	echo "script log-bad: ok"
fi

# querylog.uc: the preset _query_summary's lines, newest first; other lines
# (another message, no name, not JSON) are not queries. The time and the
# duration as mosdns-x writes them, and once as plain zap does (seconds).
cat > "$OUT/querylog.log" <<'EOF'
{"level":"info","time":"2025-11-21T13:00:01.000Z","logger":"_query_summary","msg":"query summary","uqid":1,"client":"192.168.1.2","protocol":"udp","qname":"example.com.","qtype":1,"qclass":1,"resp_rcode":0,"elapsed":"2.1ms"}
{"level":"info","time":"2025-11-21T13:00:02.000Z","logger":"cache","msg":"cache hit rate","rate":0.5}
not json
{"level":"info","time":"2025-11-21T21:00:03.250+08:00","logger":"_query_summary","msg":"query summary","uqid":2,"client":"192.168.1.3","protocol":"tcp","qname":"ads.example.net.","qtype":28,"qclass":1,"resp_rcode":3,"elapsed":"500µs"}
{"level":"info","time":"2025-11-21T13:00:04.000Z","logger":"_query_summary","msg":"query summary","uqid":3,"client":"192.168.1.2","protocol":"udp","qclass":1,"resp_rcode":0}
{"level":"info","ts":1763730005,"logger":"_query_summary","msg":"query summary","uqid":4,"client":"192.168.1.2","protocol":"udp","qname":"slow.example.org.","qtype":65,"qclass":1,"resp_rcode":-1,"elapsed":5.0,"error":"context deadline exceeded"}
EOF
run querylog        env MOSDNS_LOG="$OUT/querylog.log" "$LX/querylog.uc" 200
run querylog-filter env MOSDNS_LOG="$OUT/querylog.log" "$LX/querylog.uc" 200 192.168.1.3
run querylog-limit  env MOSDNS_LOG="$OUT/querylog.log" "$LX/querylog.uc" 1
printf '1 aa:bb:cc:dd:ee:01 192.168.1.2 tablet *\n2 aa:bb:cc:dd:ee:02 192.168.1.3 * *\n' > "$OUT/leases"
run querylog-top    env MOSDNS_LOG="$OUT/querylog.log" DHCP_LEASES="$OUT/leases" "$LX/querylog.uc" top

# stats.uc: counters as mosdns-x serves them (a file here), the time given;
# RAM and flash files in the output directory
ST="$OUT/stats"; mkdir -p "$ST"
stv() { # $1 all, $2 blocked, $3 process start
	printf '# HELP x\nmosdns_plugin_metrics_all_query_total %s\nmosdns_plugin_metrics_block_query_total %s\nprocess_start_time_seconds %s\n' "$1" "$2" "$3" > "$ST/metrics"
}
stu() { env STATS_METRICS="$ST/metrics" STATS_RAM="$ST/ram.json" STATS_DISK="$ST/disk.json" STATS_LOCK="$ST/lock" TZ=UTC STATS_NOW="$1" ucode "$LX/stats.uc" "$2"; }
D1=1763683200	# 2025-11-21 00:00 UTC
stv 10 2 1.7636832e+09; stu $((D1 + 3600)) sample > "$OUT/stats-s1.txt"
stv 15 3 1.7636832e+09; run stats-s2 stu $((D1 + 7200)) show
# mosdns restarted (a new start time): everything it counted is new, even
# when more than before
stv 22 5 1.7636999e+09; run stats-s3 stu $((D1 + 9000)) show
stv 1.234567e+06 7 1.7636999e+09; run stats-big stu $((D1 + 9600)) show
stv 1234570 8 1.7636999e+09
run stats-flush stu $((D1 + 10800)) flush
# a reboot: RAM is gone, the flash copy carries on (same process start = no new counts)
rm -f "$ST/ram.json"; run stats-reboot stu $((D1 + 11000)) show
# the next day, and 31 days later (the first day is out of the 30)
stv 1234580 9 1.7636999e+09; run stats-day2 stu $((D1 + 86400 + 60)) show
stv 1234581 9 1.7636999e+09; run stats-day31 stu $((D1 + 30 * 86400 + 60)) show
# no counters to read (mosdns down, an older config): the counts as they were
rm -f "$ST/metrics"; run stats-down stu $((D1 + 30 * 86400 + 120)) show

# logs.uc: lines older than the days kept go (mosdns-x's console and JSON
# lines, ours with an offset, a line without a time going with the one
# before), then the size limit; a log without any times is not cut by age
LG="$OUT/logs"; mkdir -p "$LG"
cat > "$LG/a.log" <<'EOF'
2025-10-01T10:00:00.000Z	info	old console line
	continuation of the old one
{"level":"info","time":"2025-10-20T10:00:00.000Z","msg":"query summary","qname":"old.example."}
2025-11-20T08:00:00+0800 {"ok":true,"message":"geo already up to date"}
	continuation of the kept one
{"level":"info","time":"2025-11-21T09:00:00.000Z","msg":"query summary","qname":"new.example."}
EOF
printf 'no time here\nnor here\n' > "$LG/b.log"
yes '{"level":"info","time":"2025-11-21T09:00:00.000Z","msg":"x"}' | head -n 50 > "$LG/c.log"
run logs-prune env LOGS_FILES="$LG/a.log $LG/b.log" LOGS_DAYS=30 LOGS_NOW=1763730000 "$LX/logs.uc" prune
cp "$LG/a.log" "$OUT/logs-a.txt"; cp "$LG/b.log" "$OUT/logs-b.txt"
run logs-cap env LOGS_FILES="$LG/c.log" LOGS_MAX=600 LOGS_DAYS=30 LOGS_NOW=1763730000 "$LX/logs.uc" prune
wc -l < "$LG/c.log" | tr -d ' ' > "$OUT/logs-c.txt"

# Xray's routing rules into a running Xray (xray-rules.sh). The same
# configuration with one rule more differs in its rules and their tags, not
# in what Xray is restarted for (xray.restart); another node port does.
HR="$OUT/hot"; mkdir -p "$HR/a" "$HR/b" "$HR/c" "$HR/conf-b" "$HR/conf-c"
gen() { ucode -L "$REPO/root/usr/share/ucode" "$REPO/root/usr/share/xray-mosdns/gen-config.uc" -o "$1" -c "$2" -g "$REPO/tests/fixtures/geoip.dat" -l br-lan -n >/dev/null 2>&1; }
cp "$REPO/tests/fixtures/chnroute/xray-mosdns" "$HR/conf-b/"; cp "$REPO/tests/fixtures/chnroute/xray-mosdns" "$HR/conf-c/"
printf "\nconfig rule\n\toption enabled '1'\n\toption rule_type 'domain'\n\toption value 'domain:hot.example.net'\n\toption outbound 'direct'\n" >> "$HR/conf-b/xray-mosdns"
sed -i "s/option port '8443'/option port '8444'/" "$HR/conf-c/xray-mosdns"
gen "$HR/a" "$REPO/tests/fixtures/chnroute" && gen "$HR/b" "$HR/conf-b" && gen "$HR/c" "$HR/conf-c" || { echo "script hot-gen: FAILED"; rc=1; }
hr_tags() { sed -n 's/^[[:space:]]*"ruleTag": *"\([A-Za-z0-9_]*\)".*/\1/p' "$1" | tr '\n' ' '; }
{
	echo "key-a $(cat "$HR/a/xray.restart")"; echo "key-b $(cat "$HR/b/xray.restart")"; echo "key-c $(cat "$HR/c/xray.restart")"
	echo "tags-a $(hr_tags "$HR/a/xray-rules.json")"; echo "tags-b $(hr_tags "$HR/b/xray-rules.json")"; echo "tags-c $(hr_tags "$HR/c/xray-rules.json")"
	# a stand-in for the xray command line: what it was asked, FAIL=<command> makes that one fail
	printf '#!/bin/sh\necho "$XRAY_LOCATION_ASSET $*" >> "%s/calls"\n[ "$2" = "${FAIL:-}" ] && exit 1\nexit 0\n' "$HR" > "$HR/xray"; chmod +x "$HR/xray"
	apply() { XRAY_BIN="$HR/xray" API_PORT=10099 GEO_DIR=/geo sh "$REPO/root/usr/share/xray-mosdns/xray-rules.sh" apply "$@" 2>&1; }
	: > "$HR/calls"; out=$(apply "$HR/a/xray-rules.json" "$HR/b/xray-rules.json"); echo "apply rc=$? out=$out"
	sed 's/^/apply-call /' "$HR/calls"
	: > "$HR/calls"; out=$(apply "$HR/a/xray-rules.json" "$HR/a/xray-rules.json"); echo "same rc=$? calls=$(wc -l < "$HR/calls" | tr -d ' ')"
	: > "$HR/calls"; out=$(FAIL=adrules apply "$HR/a/xray-rules.json" "$HR/b/xray-rules.json"); echo "addfail rc=$? calls=$(wc -l < "$HR/calls" | tr -d ' ') out=$out"
	: > "$HR/calls"; out=$(FAIL=rmrules apply "$HR/a/xray-rules.json" "$HR/b/xray-rules.json"); echo "rmfail rc=$? calls=$(wc -l < "$HR/calls" | tr -d ' ') out=$out"
	echo '{}' > "$HR/untagged.json"
	: > "$HR/calls"; out=$(apply "$HR/untagged.json" "$HR/b/xray-rules.json"); echo "untagged rc=$? calls=$(wc -l < "$HR/calls" | tr -d ' ') out=$out"
} > "$OUT/hot-rules.txt" 2>&1

# The rules' own names in files mosdns-x reloads (rule-files.sh). Another
# name in a rule changes that rule's file and what the learned addresses
# depend on (dns-rules.sum), not mosdns.yaml: mosdns is not restarted.
# Another upstream changes mosdns.yaml and not dns-rules.sum.
RF="$OUT/rulefiles"; mkdir -p "$RF/d" "$RF/e" "$RF/conf-d" "$RF/conf-e"
cp "$REPO/tests/fixtures/chnroute/xray-mosdns" "$RF/conf-d/"; cp "$REPO/tests/fixtures/chnroute/xray-mosdns" "$RF/conf-e/"
sed -i "s/domain:corp.example.org,geosite:apple-cn/domain:corp.example.org,domain:more.example.org,geosite:apple-cn/" "$RF/conf-d/xray-mosdns"
sed -i "s#^config dns 'dns'#config dns 'dns'\n\tlist remote_dns '9.9.9.9'#" "$RF/conf-e/xray-mosdns"
gen "$RF/d" "$RF/conf-d" && gen "$RF/e" "$RF/conf-e" || { echo "script rulefiles-gen: FAILED"; rc=1; }
A="$HR/a"
{
	echo "names $(cmp -s "$A/mosdns.yaml" "$RF/d/mosdns.yaml" && echo yaml-same || echo yaml-differs) $(cmp -s "$A/dns-rules.sum" "$RF/d/dns-rules.sum" && echo sum-same || echo sum-differs) $(cmp -s "$A/rule_0.domains" "$RF/d/rule_0.domains" && echo file-same || echo file-differs) $(cmp -s "$A/xray.restart" "$RF/d/xray.restart" && echo xray-kept || echo xray-restart)"
	echo "upstream $(cmp -s "$A/mosdns.yaml" "$RF/e/mosdns.yaml" && echo yaml-same || echo yaml-differs) $(cmp -s "$A/dns-rules.sum" "$RF/e/dns-rules.sum" && echo sum-same || echo sum-differs)"
	echo "file0 $(tr '\n' ' ' < "$RF/d/rule_0.domains")"
	# to the live directory: copied; then in place (the same file), only what changed; files of rules gone removed
	S="$RF/set"; L="$RF/live"; mkdir -p "$S"
	cp "$A"/rule_*.domains "$A/rule-files.list" "$S/"
	rfs() { sh "$REPO/root/usr/share/xray-mosdns/rule-files.sh" sync "$S" "$L" 2>&1; }
	out=$(rfs); echo "sync1 rc=$? out=$out same=$(for f in "$S"/rule_*.domains; do cmp -s "$f" "$L/${f##*/}" || echo no; done | wc -l | tr -d ' ') n=$(ls "$L" | wc -l | tr -d ' ')"
	i0=$(ls -i "$L/rule_0.domains" | cut -d' ' -f1); i1=$(ls -i "$L/rule_1.domains" | cut -d' ' -f1); t1=$(date -r "$L/rule_1.domains" +%s)
	sleep 1
	cp "$RF/d/rule_0.domains" "$S/rule_0.domains"
	out=$(rfs); echo "sync2 rc=$? $(cmp -s "$S/rule_0.domains" "$L/rule_0.domains" && echo copied) $([ "$(ls -i "$L/rule_0.domains" | cut -d' ' -f1)" = "$i0" ] && echo in-place) $([ "$(date -r "$L/rule_1.domains" +%s)" = "$t1" ] && [ "$(ls -i "$L/rule_1.domains" | cut -d' ' -f1)" = "$i1" ] && echo other-untouched)"
	last=$(tail -n 1 "$S/rule-files.list"); sed -i '$d' "$S/rule-files.list"
	out=$(rfs); echo "sync3 rc=$? gone=$([ -e "$S/$last" ] || [ -e "$L/$last" ] && echo no || echo yes) left=$(ls "$L" | wc -l | tr -d ' ')"
	echo "rule_9.domains" >> "$S/rule-files.list"
	out=$(rfs); echo "sync4 rc=$? out=$out"
	rm -f "$S/rule-files.list"; out=$(rfs); echo "sync5 rc=$? left=$(ls "$L" | wc -l | tr -d ' ')"
} > "$OUT/rule-files.txt" 2>&1

kill "$LISTENER" 2>/dev/null
if [ -f "$OUT/conf.saved" ]; then mv "$OUT/conf.saved" "$CONF"; else rm -f "$CONF"; fi
exit $rc
