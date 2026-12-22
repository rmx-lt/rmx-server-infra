#!/bin/bash
# Part of container-test.sh, runs inside its container. A test root replaces the
# device CA of the repo, then a real broker must follow the lists that the app writes.
#   device-crl-test.sh prepare   before the first run of the playbook
#   device-crl-test.sh check     after it
set -euo pipefail

SERVICES=/opt/rmx-vps/services
APP=$SERVICES/app/data/device-ca
CA=/root/test-ca

fail() { echo "FAIL: $*" >&2; exit 1; }

ec_key() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1" 2>/dev/null; }

# new_ca NAME PATHLEN [SIGNER]: key, certificate and an empty openssl database.
new_ca() {
	mkdir -p "$CA/$1"
	cd "$CA/$1"
	ec_key key.pem
	openssl req -new -key key.pem -subj "/CN=Test $1" -out csr.pem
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
# Nobody sends a signal here: wait for the path unit to load the list of the app.
in_use() {
	for _ in $(seq 40); do
		grep -qF "$(sed -n 2p "$APP/crl.pem")" "$SERVICES/mosquitto/data/certs/device-crl.pem" &&
			tail -c 200 "$APP/crl.pem" | cmp -s - <(tail -c 200 "$SERVICES/mosquitto/data/certs/device-crl.pem") &&
			[[ ! -e $SERVICES/mosquitto/data/certs/device-crl.pem.reload ]] && sleep 1 && return
		sleep 0.5
	done
	fail "the list of the app is not installed"
}
# A run by hand must refuse the list and leave the installed one.
keeps_list() {
	local before
	before=$(sha256sum <"$SERVICES/mosquitto/data/certs/device-crl.pem")
	if rmx-device-crl-sync 2>/dev/null; then fail "installed a list: $1"; fi
	[[ $(sha256sum <"$SERVICES/mosquitto/data/certs/device-crl.pem") == "$before" ]] || fail "changed the list: $1"
	echo "ok: the installed list stays ($1)"
}

case $1 in
prepare)
	new_ca root 1
	new_ca pc 0 root
	new_ca app 0 root
	new_ca stranger 0
	device pc old-revoked
	device pc old-good
	device app new-a
	device app new-b
	revoke pc old-revoked
	cp "$CA/root/cert.pem" "$SERVICES/mosquitto/config/device-ca/root.pem"
	list pc >"$SERVICES/mosquitto/config/device-ca/crl.pem"
	cp "$SERVICES"/caddy/data/data/caddy/certificates/test/mqtt.rmx.lt/mqtt.rmx.lt.crt "$CA/server.crt"
	chmod -R a+rX "$CA" # the client container; made-up keys
	;;
check)
	started=$(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' "$(broker ps -q mosquitto)")
	echo "-- before the app wrote a list"
	accepted old-good "CA on the PC"
	refused old-revoked "CA on the PC"
	refused new-a "no list of the app yet" "unknown ca"
	echo "-- the app writes its first list"
	app_writes issuing.key.pem <"$CA/app/key.pem"
	app_writes issuing.pem <"$CA/app/cert.pem"
	list app | app_writes crl.pem
	in_use
	accepted new-a "empty list"
	accepted new-b "empty list"
	echo "-- the app revokes new-a"
	revoke app new-a
	list app | app_writes crl.pem
	in_use
	refused new-a "revoked by the app"
	accepted new-b "not revoked"
	accepted old-good "CA on the PC"
	refused old-revoked "CA on the PC"
	echo "-- lists that are not good"
	cp "$APP/crl.pem" "$CA/good.pem"
	list stranger | app_writes crl.pem
	keeps_list "signed by another CA"
	echo broken | app_writes crl.pem
	keeps_list "not a list"
	list app -crl_lastupdate 20200101000000Z -crl_nextupdate 20200102000000Z | app_writes crl.pem
	keeps_list "out of date"
	rm "$APP/crl.pem"
	keeps_list "no list any more"
	ln -s "$CA/good.pem" "$APP/crl.pem"
	keeps_list "a link"
	rm "$APP/crl.pem" && mkfifo "$APP/crl.pem"
	keeps_list "a pipe"
	rm "$APP/crl.pem"
	app_writes crl.pem <"$CA/good.pem"
	in_use
	refused new-a "revoked by the app"
	accepted new-b "not revoked"
	[[ $(docker inspect -f '{{.State.StartedAt}} {{.RestartCount}}' "$(broker ps -q mosquitto)") == "$started" ]] ||
		fail "the broker restarted"
	echo "ok: the broker never restarted"
	[[ $(stat -c '%u %a' "$APP") == '65532 700' ]] || fail "owner or mode of $APP"
	if sudo -u rmx cat "$APP/issuing.key.pem" >/dev/null 2>&1; then fail "another user can read the signing key"; fi
	broker exec -T -u 65532:65532 app sh -c 'cat $DEVICE_ROOT_CERT' | cmp -s - "$CA/root/cert.pem" || fail "the app can't read the root"
	if broker exec -T app sh -c 'ls /var/run/docker.sock /run/docker.sock' >/dev/null 2>&1; then fail "the app sees Docker"; fi
	;;
esac
