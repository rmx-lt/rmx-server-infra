#!/bin/bash
# The names <mower>.direct.rmx.lt and their Let's Encrypt certificates.
#
#   rmx-direct-cert                 write the zone, get or renew what is due
#   rmx-direct-cert --renew-force   renew every certificate now
#   rmx-direct-cert --staging       try it with the staging server, install nothing
#
# The server can't reach a mower, so lego uses the DNS-01 challenge: it puts a
# TXT record into the zone that CoreDNS serves (acme-hook.sh). It renews when one
# third of the lifetime is left. Then this script copies the certificate and key
# to services/dns/data/certs/<mower>/, readable only by the app (uid 65532).
#
# Installed as /usr/local/sbin/rmx-direct-cert, run as root by
# rmx-direct-cert.timer. Safe to run by hand at any time.
set -euo pipefail

DIR=/opt/rmx-vps/services/dns
ZONE=direct.rmx.lt
ZONE_FILE=$DIR/data/zone/$ZONE.zone
CERTS=$DIR/data/certs
APP_UID=65532
LEGO_IMAGE=goacme/lego:v5.10.3

# Written by Ansible: DIRECT_MOWERS (names, space between), ACME_SERVER.
# shellcheck source=/dev/null
. "$DIR/.env"

store=$DIR/data/lego
case ${1:-} in
'' | --renew-force) ;;
--staging)
	ACME_SERVER=letsencrypt-staging
	store=$DIR/data/lego-staging
	set -- --renew-force
	;;
*)
	echo "usage: rmx-direct-cert [--renew-force | --staging]" >&2
	exit 2
	;;
esac

exec 9>/run/lock/rmx-direct-cert.lock
flock -w 600 9 || { echo "Another run is still busy" >&2; exit 1; }

# The NS record repeats the one at the DNS host of rmx.lt. Only Let's Encrypt
# may issue certificates for these names.
zone() {
	cat <<-ZONE
		\$ORIGIN $ZONE.
		\$TTL 3600
		@ IN SOA rmx.lt. root.rmx.lt. 1 3600 600 86400 60
		@ IN NS rmx.lt.
		@ IN CAA 0 issue "letsencrypt.org"
	ZONE
	# Every mower has the same address, on its own Wi-Fi (wiki Mower-Protocol §17.1).
	local mower
	for mower in $DIRECT_MOWERS; do echo "$mower IN A 192.168.4.1"; done
}
if ! zone | cmp -s - "$ZONE_FILE"; then
	zone >"$ZONE_FILE.new"
	chmod 0644 "$ZONE_FILE.new"
	mv -f "$ZONE_FILE.new" "$ZONE_FILE"
	echo "Wrote the zone $ZONE"
fi

# --dns.propagation.wait: our own server is the only one, and it has the record
# after 2 seconds, so there is nothing to look up first.
# LEGO_TLS_SKIP_VERIFY is only set by the container test (a local ACME server).
get_cert() {
	local mower=$1
	shift
	docker run --rm --memory 128m -e LEGO_TLS_SKIP_VERIFY -e EXEC_PATH=/acme-hook.sh \
		-v "$DIR/cert/acme-hook.sh:/acme-hook.sh:ro" -v "$DIR/data/zone:/zone" -v "$store:/data" \
		"$LEGO_IMAGE" run --log.format text --path /data --server "$ACME_SERVER" --accept-tos \
		--account-id rmx --key-type EC256 --cert.name "$mower" --domains "$mower.$ZONE" \
		--dns exec --dns.propagation.wait 5s --no-random-sleep "$@"
}

install_cert() {
	local crt=$store/certificates/$1.crt key=$store/certificates/$1.key dest=$CERTS/$1
	if ! cmp -s <(openssl x509 -in "$crt" -noout -pubkey) <(openssl pkey -in "$key" -pubout); then
		echo "Certificate and key of $1 don't match, skipping" >&2
		return 1
	fi
	if cmp -s "$crt" "$dest/fullchain.pem" && cmp -s "$key" "$dest/privkey.pem"; then
		return 0 # unchanged
	fi
	# Write both, then rename both, so a reader sees a pair that fits except for
	# the moment between the two renames (the app then answers with an error).
	install -d -o "$APP_UID" -g "$APP_UID" -m 0500 "$dest" &&
		install -o "$APP_UID" -g "$APP_UID" -m 0400 "$crt" "$dest/.fullchain.pem.new" &&
		install -o "$APP_UID" -g "$APP_UID" -m 0400 "$key" "$dest/.privkey.pem.new" &&
		mv -f "$dest/.privkey.pem.new" "$dest/privkey.pem" &&
		mv -f "$dest/.fullchain.pem.new" "$dest/fullchain.pem" || return 1
	echo "Installed new certificate for $1.$ZONE: $(openssl x509 -in "$dest/fullchain.pem" -noout -enddate)"
}

# The account and the private keys: root only.
install -d -m 0700 "$store"

# One mower that fails must not stop the others.
failed=0
for mower in $DIRECT_MOWERS; do
	if ! get_cert "$mower" "$@"; then
		echo "No new certificate for $mower.$ZONE, the installed one stays" >&2
		failed=1
	elif [[ $store == */lego ]]; then
		install_cert "$mower" || failed=1
	fi
done
exit "$failed"
