#!/bin/bash
# Part of container-test.sh, runs inside its container. openssl makes the files
# that the app makes, and a real broker must follow them.
#   device-crl-test.sh prepare   before the first run of the playbook
#   device-crl-test.sh check     after it
set -euo pipefail

SERVICES=/opt/rmx-vps/services
APP=$SERVICES/app/data/device-ca
CERTS=$SERVICES/mosquitto/data/certs
LISTENER=$SERVICES/mosquitto/config/device-listener/8884.conf
CA=/root/test-ca
OTHER_KEY="unknown ca" # the name fits, the key does not

fail() { echo "FAIL: $*" >&2; exit 1; }

ec_key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1" 2>/dev/null; }

# new_ca NAME PATHLEN [SIGNER] [CN]: key, certificate and an empty openssl database.
new_ca() {
	mkdir -p "$CA/$1"
	cd "$CA/$1"
	ec_key key.pem
	openssl req -new -key key.pem -subj "/CN=${4:-Test $1}" -out csr.pem
	printf 'basicConstraints=critical,CA:TRUE,pathlen:%s\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n' "$2" >ext
	local signer=(-signkey key.pem)
	[[ -z ${3:-} ]] || signer=(-CA "$CA/$3/cert.pem" -CAkey "$CA/$3/key.pem" -CAcreateserial)
	openssl x509 -req -in csr.pem -days 30 -extfile ext "${signer[@]}" -out cert.pem 2>/dev/null
	touch index.txt
	echo 01 >serial
	echo 01 >crlnumber
	cat >ca.cnf <<-CNF
		[ca]
		default_ca = ca
		[ca]
		database = index.txt
		serial = serial
		crlnumber = crlnumber
		new_certs_dir = .
		certificate = cert.pem
		private_key = key.pem
		default_md = sha256
		default_days = 10
		default_crl_days = 10
		policy = policy
		x509_extensions = device
		crl_extensions = crl
		[policy]
		commonName = supplied
		[device]
		basicConstraints = critical,CA:FALSE
		extendedKeyUsage = clientAuth
		[crl]
		authorityKeyIdentifier = keyid:always
	CNF
}
# device CA_NAME CN: a client certificate with its chain.
device() {
	cd "$CA/$1"
	ec_key "$CA/$2.key"
	openssl req -new -key "$CA/$2.key" -subj "/CN=$2" -out "$2.csr"
	openssl ca -batch -config ca.cnf -in "$2.csr" -out "$CA/$2.pem" -notext 2>/dev/null
	cat cert.pem >>"$CA/$2.pem"
}
revoke() { (cd "$CA/$1" && openssl ca -config ca.cnf -revoke "$CA/$2.pem" 2>/dev/null); }
list() { (cd "$CA/$1" && openssl ca -config ca.cnf -gencrl "${@:2}" 2>/dev/null); }

# What the app does: as its uid, a new file next to the old one, then a rename.
app_writes() { docker compose -f "$SERVICES/compose.yaml" exec -T -u 65532:65532 app sh -c "umask 077; cat >\$DEVICE_CA_DIR/.new && mv \$DEVICE_CA_DIR/.new \$DEVICE_CA_DIR/$1"; }

broker() { docker compose -f "$SERVICES/compose.yaml" "$@"; }
login() {
	docker run --rm --network rmx_edge -v "$CA:/ca:ro" eclipse-mosquitto:2.1-alpine timeout 10 \
		mosquitto_pub -d -h mosquitto -p 8884 --cafile /ca/server.crt --insecure \
		--cert "/ca/$1.pem" --key "/ca/$1.key" -t "mower/$1/test" -m x -q 1 2>&1
}
accepted() { login "$1" >/dev/null || fail "$1 is refused: $2"; echo "ok: $1 is accepted ($2)"; }
# refused NAME WHY [ALERT]: ALERT is the reason that the broker gives in the handshake.
refused() {
	local out alert=${3:-certificate revoked}
	if out=$(login "$1"); then fail "$1 is accepted: $2"; fi
	grep -q "alert $alert" <<<"$out" || fail "$1 is refused for another reason than '$alert': $out"
	echo "ok: $1 is refused with '$alert' ($2)"
}
# What the broker has: the certificate, the list and the listener.
installed() { (cd "$CERTS" && sha256sum device-ca.pem device-crl.pem "$LISTENER" 2>&1) || true; }
started() { docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' "$(broker ps -q mosquitto)"; }
port() { broker exec -T mosquitto nc -z -w 3 127.0.0.1 "$1" 2>/dev/null; }
others() { port 8883 && port 1883; }
# Nobody runs the script here: wait for the path unit to install the files of the app.
in_use() {
	for _ in $(seq 60); do
		cmp -s "$APP/issuing.pem" "$CERTS/device-ca.pem" && cmp -s "$APP/crl.pem" "$CERTS/device-crl.pem" &&
			[[ ! -e $CERTS/.device-restart && ! -e $CERTS/.device-reload ]] && sleep 1 && port 8884 && return
		sleep 0.5
	done
	fail "the files of the app are not in use"
}
# app_ca NAME: the app writes its certificate, then its list.
app_ca() { app_writes issuing.pem <"$CA/$1/cert.pem"; list "$1" | app_writes crl.pem; }
# A run by hand must refuse the files, leave the installed ones and not touch the broker.
keeps() {
	local before
	before="$(installed) $(started)"
	if rmx-device-crl-sync 2>/dev/null; then fail "no error: $1"; fi
	[[ "$(installed) $(started)" == "$before" ]] || fail "changed something: $1"
	others || fail "8883 or 1883 is gone: $1"
	echo "ok: nothing changes ($1)"
}

case $1 in
prepare)
	new_ca root 1
	new_ca pc 0 root
	new_ca app 0 '' 'RMX Server Issuing CA'
	new_ca app2 0 '' 'RMX Server Issuing CA'
	new_ca stranger 0
	device pc old
	device app new-a
	device app new-b
	device app2 other
	# A self-signed certificate that is not a CA, and one that ended.
	openssl req -x509 -key "$CA/app/key.pem" -subj '/CN=RMX Server Issuing CA' -addext basicConstraints=critical,CA:FALSE -days 9 -out "$CA/no-ca.pem"
	(cd "$CA/app" && openssl ca -batch -config ca.cnf -selfsign -extfile ext -in csr.pem -notext \
		-startdate 20200101000000Z -enddate 20200102000000Z -out "$CA/ended.pem" 2>/dev/null)
	# The listener of an older version. Its cafile is gone, so the broker can't start with it.
	printf 'listener 8884\ncertfile /mosquitto/certs/fullchain.pem\nkeyfile /mosquitto/certs/privkey.pem\ncafile /mosquitto/config/device-ca/root.pem\n' >"$LISTENER"
	cp "$SERVICES"/caddy/data/data/caddy/certificates/test/mqtt.rmx.lt/mqtt.rmx.lt.crt "$CA/server.crt"
	chmod -R a+rX "$CA" # the client container; made-up keys
	;;
check)
	echo "-- first start: the app made no files yet"
	rmx-device-crl-sync || fail "no files of the app is an error"
	others || fail "the broker does not run"
	if port 8884; then fail "8884 is open without a CA"; fi
	app_writes issuing.key.pem <"$CA/app/key.pem"
	echo broken | app_writes issuing.pem
	keeps "the first certificate is broken"
	if port 8884; then fail "8884 is open without a CA"; fi
	echo "-- the app makes its CA"
	app_ca app
	in_use
	accepted new-a "CA of the app"
	accepted new-b "CA of the app"
	refused old "CA of the old root" "unknown ca"
	refused other "another CA with the same name" "$OTHER_KEY"
	echo "-- the app revokes new-a"
	before=$(started)
	revoke app new-a
	list app | app_writes crl.pem
	in_use
	refused new-a "revoked by the app"
	accepted new-b "not revoked"
	[[ $(started) == "$before" ]] || fail "the broker restarted for a list"
	echo "ok: the broker did not restart for a list"
	echo "-- files that are not good"
	cp "$APP/crl.pem" "$CA/good.pem"
	list stranger | app_writes crl.pem
	keeps "list signed by another CA"
	echo broken | app_writes crl.pem
	keeps "not a list"
	list app -crl_lastupdate 20200101000000Z -crl_nextupdate 20200102000000Z | app_writes crl.pem
	keeps "list out of date"
	rm "$APP/crl.pem"
	keeps "no list any more"
	ln -s "$CA/good.pem" "$APP/crl.pem"
	keeps "list is a link"
	rm "$APP/crl.pem" && mkfifo "$APP/crl.pem"
	keeps "list is a pipe"
	rm "$APP/crl.pem"
	app_writes crl.pem <"$CA/good.pem"
	for bad in no-ca ended app2/cert; do
		app_writes issuing.pem <"$CA/$bad.pem"
		keeps "certificate $bad.pem"
	done
	app_ca pc
	keeps "certificate signed by the old root"
	rm "$APP/issuing.pem"
	keeps "no certificate any more"
	accepted new-b "still the installed CA"
	echo "-- a new CA replaces the old one"
	app_ca app2
	in_use
	accepted other "the new CA"
	refused new-b "the CA before" "$OTHER_KEY"
	others || fail "8883 or 1883 is gone"
	[[ $(stat -c '%u %a' "$APP") == '65532 700' ]] || fail "owner or mode of $APP"
	if sudo -u rmx cat "$APP/issuing.key.pem" >/dev/null 2>&1; then fail "another user can read the signing key"; fi
	if broker exec -T app sh -c 'ls /var/run/docker.sock /run/docker.sock' >/dev/null 2>&1; then fail "the app sees Docker"; fi
	;;
esac
