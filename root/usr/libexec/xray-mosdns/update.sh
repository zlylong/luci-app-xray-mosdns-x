#!/bin/sh
# Updates for the update page (through rpcd: anyone this plugin's write
# access is given to may call it, with any arguments):
#   versions | check | geo [release] | xray | mosdns
#   geo-auto (the scheduled job) | cron-install | cron-remove | cron-status
# Only downloads from the projects' GitHub releases are installed; files
# already here are installed by update-local.sh, which rpcd does not run.
# This package itself is not updated from here: `check` (and the scheduled
# geo update) only look up whether GitHub has a newer release of it.
. "$(dirname "$(readlink -f "$0")")/../../share/xray-mosdns/update-lib.sh"

# $1 = how many arguments the action takes at most; more are refused
args_max() {
	[ "$ARGC" -le "$1" ] || { err "too many arguments"; exit 0; }
}
ARGC=$(($# - 1))
[ "$ARGC" -ge 0 ] || ARGC=0

case "${1:-versions}" in
	versions) args_max 0; bins_ok; cmd_versions ;;
	check) args_max 0; bins_ok; cmd_check ;;
	geo)
		args_max 1
		# a release tag goes into the download URL
		case "${2:-}" in .*|*[!A-Za-z0-9._-]*) err "bad release name"; exit 0 ;; esac
		lock; cmd_geo "${2:-}" ;;
	# the cron job appends this to its log: with the time, for logs.uc
	geo-auto) args_max 0; lock; printf '%s ' "$(date +%Y-%m-%dT%H:%M:%S%z)"; cmd_geo_auto ;;
	xray) args_max 0; bins_ok; lock; cmd_xray ;;
	mosdns) args_max 0; bins_ok; lock; cmd_mosdns ;;
	cron-install) args_max 0; lock; cmd_cron_install ;;
	cron-remove) args_max 0; lock; cmd_cron_remove ;;
	cron-status) args_max 0; cmd_cron_status ;;
	*) err "unknown action" ;;
esac
