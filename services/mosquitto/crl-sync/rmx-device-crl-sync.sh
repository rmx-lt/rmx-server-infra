#!/bin/bash
# Build the revocation list that Mosquitto uses on port 8884 (wiki Server-Infra
# §10 "Device certificates: signing key and revocation list").
#
# Two CAs signed mower certificates, and each one has its own list:
#   - the old issuing CA, which was on the PC: config/device-ca/crl.pem in this
#     repo. It revokes serial 01 and does not change any more
#   - the app: crl.pem in its folder, signed by issuing.pem next to it
# Mosquitto reads one file with both. When it changed, this script sends SIGHUP,
# which loads it without dropping connections.
#
# The app only writes files. It can't reach Docker or the broker, so its files
# are untrusted here: a list that is not good never replaces the installed one.
#
# Installed as /usr/local/sbin/rmx-device-crl-sync, run as root by
# rmx-device-crl-sync.path (the app wrote a list) and .timer. Safe to run by hand.
set -euo pipefail

SERVICES=/opt/rmx-vps/services
CA=$SERVICES/mosquitto/config/device-ca
APP=$SERVICES/app/data/device-ca
DEST=$SERVICES/mosquitto/data/certs/device-crl.pem
MQTT_UID=1883

[[ -f $CA/root.pem && -f $CA/crl.pem ]] || exit 0 # no device CA, no listener 8884

exec 9>/run/lock/rmx-device-crl-sync.lock
flock -w 60 9 || { echo "Another run is still busy" >&2; exit 1; }
tmp=$(mktemp -d /run/rmx-device-crl.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

# nofollow, nonblock: the app could put a link or a pipe there.
read_app() { dd if="$APP/$1" of="$tmp/$1" iflag=nofollow,nonblock bs=64K count=16 status=none; }

# openssl exits 0 for a list with a wrong signature, so look at its text.
app_list() {
	local from until now
	read_app issuing.pem && read_app crl.pem || return 1
	openssl verify -CAfile "$CA/root.pem" "$tmp/issuing.pem" >/dev/null || return 1
	[[ $(openssl crl -in "$tmp/crl.pem" -CAfile "$tmp/issuing.pem" -out "$tmp/app.pem" 2>&1) == 'verify OK' ]] ||
		{ echo "crl.pem is not signed by issuing.pem" >&2; return 1; }
	from=$(date -d "$(openssl crl -in "$tmp/app.pem" -noout -lastupdate | cut -d= -f2)" +%s) &&
		until=$(date -d "$(openssl crl -in "$tmp/app.pem" -noout -nextupdate | cut -d= -f2)" +%s) || return 1
	now=$(date +%s)
	((from <= now && now < until)) || { echo "crl.pem is not in date" >&2; return 1; }
}

# Once a list of the app is installed, a missing one is an error too: without
# it Mosquitto refuses every certificate that the app signed.
had_app_list() { [[ $(grep -c '^-----BEGIN' "$DEST" 2>/dev/null) -gt 1 ]]; }

failed=0
openssl crl -in "$CA/crl.pem" -out "$tmp/all.pem"
if [[ -e $APP/crl.pem || -L $APP/crl.pem ]] || had_app_list; then
	if app_list; then
		cat "$tmp/app.pem" >>"$tmp/all.pem"
	else
		echo "The list of the app is not good, the installed list stays" >&2
		failed=1
		# Nothing installed yet: without the file Mosquitto does not start. The
		# old list alone refuses every certificate that the app signed.
		[[ ! -s $DEST ]] || exit 1
	fi
fi

# The marker stays when the reload fails, so the next run tries it again.
if cmp -s "$tmp/all.pem" "$DEST" && [[ ! -e $DEST.reload ]]; then
	exit "$failed"
fi
touch "$DEST.reload"
install -o "$MQTT_UID" -g "$MQTT_UID" -m 0644 "$tmp/all.pem" "$DEST.new"
mv -f "$DEST.new" "$DEST"
echo "Installed new revocation list"

# Through Compose by service name, not container name (#41).
compose() { docker compose -f "$SERVICES/compose.yaml" "$@"; }
running=$(compose ps -q --status running mosquitto)
if [[ -n $running ]]; then
	compose kill -s HUP mosquitto
	echo "Sent SIGHUP to mosquitto"
fi
rm -f "$DEST.reload"
exit "$failed"
