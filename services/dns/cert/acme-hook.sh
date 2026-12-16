#!/bin/sh
# lego runs this in its container to prove that we own a name (DNS-01):
#   acme-hook.sh present|cleanup <name> <value>
# It puts the TXT record in the zone file or takes it out. CoreDNS reads the
# file again within 2 seconds.
set -eu
zone=/zone/direct.rmx.lt.zone
{
	grep -v ' TXT ' "$zone"
	if [ "$1" = present ]; then echo "$2 1 IN TXT \"$3\""; fi
} >"$zone.new"
chmod 0644 "$zone.new"
mv -f "$zone.new" "$zone"
