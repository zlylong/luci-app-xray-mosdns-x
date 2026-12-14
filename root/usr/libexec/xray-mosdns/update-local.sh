#!/bin/sh
# Installs Xray, mosdns-x or the geo data from files already here: for the
# offline bundle's install.sh, run by root. Not in this plugin's rpcd ACL,
# and it has to stay out: it runs the program in the archive it is given.
#   xray-file <zip> | mosdns-file <zip> | geo-dir <dir> [version]
. "$(dirname "$(readlink -f "$0")")/../../share/xray-mosdns/update-lib.sh"

case "${1:-}" in
	xray-file) bins_ok; lock; put_xray "${2:-}" ;;
	mosdns-file) bins_ok; lock; put_mosdns "${2:-}" ;;
	geo-dir) lock; put_geo "${2:-}" "${3:-local-$(date +%Y%m%d-%H%M%S)}" ;;
	*) err "usage: update-local.sh xray-file <zip> | mosdns-file <zip> | geo-dir <dir> [version]" ;;
esac
