#!/bin/bash
# Give Mosquitto the CA of the app: the certificate that port 8884 trusts, its
# revocation list, and the listener itself (wiki Server-Infra §10 "Device
# certificates: CA and revocation list").
#
# The app makes issuing.pem and crl.pem in its folder. This script installs a
# copy of both for Mosquitto:
#   - a new list: SIGHUP, which loads it without dropping connections
#   - a new certificate or listener: a restart, because Mosquitto 2.1 loads
#     neither of them on a reload
# Without its cafile Mosquitto does not start at all, so the listener file
# exists only while both copies are installed.
#
# The app only writes files. It can't reach Docker or the broker, so its files
# are untrusted here: a file that is not good never replaces an installed one.
#
# Installed as /usr/local/sbin/rmx-device-crl-sync, run as root by
# rmx-device-crl-sync.path (the app wrote a list) and .timer. Safe to run by hand.
set -euo pipefail

SERVICES=/opt/rmx-vps/services
APP=$SERVICES/app/data/device-ca
CERTS=$SERVICES/mosquitto/data/certs
LISTENER=$SERVICES/mosquitto/config/device-listener/8884.conf
MQTT_UID=1883

exec 9>/run/lock/rmx-device-crl-sync.lock
flock -w 60 9 || { echo "Another run is still busy" >&2; exit 1; }
tmp=$(mktemp -d /run/rmx-device-crl.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

# nofollow, nonblock: the app could put a link or a pipe there.
read_app() { dd if="$APP/$1" of="$tmp/$1" iflag=nofollow,nonblock bs=64K count=16 status=none; }

# Writes the checked copies ca.pem and list.pem.
app_files() {
	local from until now
	read_app issuing.pem && read_app crl.pem || return 1
	openssl x509 -in "$tmp/issuing.pem" -out "$tmp/ca.pem" || return 1
	# Self-signed and in date. Without the system's CAs, or a certificate that one of them signed is good too.
	openssl verify -no-CApath -no-CAstore -check_ss_sig -CAfile "$tmp/ca.pem" "$tmp/ca.pem" >/dev/null || return 1
	[[ $(openssl x509 -in "$tmp/ca.pem" -noout -purpose) == *'SSL client CA : Yes'* ]] ||
		{ echo "issuing.pem is not a CA certificate" >&2; return 1; }
	# openssl exits 0 for a list with a wrong signature, so look at its text.
	[[ $(openssl crl -in "$tmp/crl.pem" -CAfile "$tmp/ca.pem" -out "$tmp/list.pem" 2>&1) == 'verify OK' ]] ||
		{ echo "crl.pem is not signed by issuing.pem" >&2; return 1; }
	from=$(date -d "$(openssl crl -in "$tmp/list.pem" -noout -lastupdate | cut -d= -f2)" +%s) &&
		until=$(date -d "$(openssl crl -in "$tmp/list.pem" -noout -nextupdate | cut -d= -f2)" +%s) || return 1
	now=$(date +%s)
	((from <= now && now < until)) || { echo "crl.pem is not in date" >&2; return 1; }
}

# put FILE DEST OWNER ACTION: ACTION is what Mosquitto needs when DEST changes.
# Its marker stays when that fails, so the next run tries it again.
put() {
	if cmp -s "$1" "$2"; then return; fi
	touch "$CERTS/.device-$4"
	install -o "$3" -g "$3" -m 0644 "$1" "$2.new"
	mv -f "$2.new" "$2"
	echo "Installed new ${2##*/}"
}

failed=0
if app_files 2>"$tmp/errors"; then
	put "$tmp/list.pem" "$CERTS/device-crl.pem" "$MQTT_UID" reload
	put "$tmp/ca.pem" "$CERTS/device-ca.pem" "$MQTT_UID" restart
elif [[ -s $CERTS/device-ca.pem || -e $APP/issuing.pem || -e $APP/crl.pem || -L $APP/issuing.pem || -L $APP/crl.pem ]]; then
	cat "$tmp/errors" >&2
	echo "The files of the app are not good, the installed ones stay" >&2
	failed=1
fi # else the app did not make its files yet

if [[ -s $CERTS/device-ca.pem && -s $CERTS/device-crl.pem ]]; then
	cat >"$tmp/8884.conf" <<-'CONF'
		# Written by rmx-device-crl-sync when the CA of the app is installed.
		listener 8884
		protocol mqtt
		certfile /mosquitto/certs/fullchain.pem
		keyfile /mosquitto/certs/privkey.pem
		cafile /mosquitto/certs/device-ca.pem
		crlfile /mosquitto/certs/device-crl.pem
		require_certificate true
		use_identity_as_username true
		use_username_as_clientid true
		tls_version tlsv1.2
	CONF
	# Same owner as the rest of the checkout.
	put "$tmp/8884.conf" "$LISTENER" "$(stat -c %u "${LISTENER%/*}")" restart
elif [[ -e $LISTENER ]]; then
	touch "$CERTS/.device-restart"
	rm "$LISTENER"
	echo "Removed 8884.conf: no CA of the app is installed"
fi

# Through Compose by service name, not container name (#41).
compose() { docker compose -f "$SERVICES/compose.yaml" "$@"; }
if [[ -e $CERTS/.device-restart || -e $CERTS/.device-reload ]]; then
	running=$(compose ps -q --status running mosquitto)
	if [[ -z $running ]]; then
		echo "mosquitto is not running, it reads the files when it starts"
	elif [[ -e $CERTS/.device-restart ]]; then
		compose restart mosquitto
		echo "Restarted mosquitto"
	else
		compose kill -s HUP mosquitto
		echo "Sent SIGHUP to mosquitto"
	fi
	rm -f "$CERTS/.device-restart" "$CERTS/.device-reload"
fi
exit "$failed"
