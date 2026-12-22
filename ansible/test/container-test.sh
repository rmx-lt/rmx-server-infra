#!/bin/bash
# Build the whole server from empty in a throwaway Ubuntu 24.04 container
# (systemd + Docker inside), then check that a second run changes nothing and
# that --check sees a manual change. Needs Docker with --privileged.
#   ansible/test/container-test.sh
# The DNS server and the certificates of the mowers run against Pebble, a local ACME server.
# Not covered: the smoke test and Let's Encrypt (no public DNS in a container), the swapfile, a real reboot.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
NAME=rmx-test
IMAGE=${BASE_IMAGE:-rmx-test-base}
LOG=$(mktemp)
trap 'docker rm -f -v "$NAME" >/dev/null 2>&1 || true; rm -f "$LOG"' EXIT

ct() { docker exec "$NAME" bash -c "$*"; }

# CI builds the base image with a layer cache and passes it in BASE_IMAGE.
if [[ -z ${BASE_IMAGE:-} ]]; then
	docker build -q -t "$IMAGE" -f "$REPO/ansible/test/base.Dockerfile" "$REPO/ansible/test" >/dev/null
fi

docker rm -f -v "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
	--tmpfs /run --tmpfs /run/lock -v /var/lib/docker -v /var/lib/containerd "$IMAGE" >/dev/null
for _ in $(seq 30); do
	[[ $(ct 'systemctl is-system-running 2>/dev/null || true') =~ running|degraded ]] && break
	sleep 1
done

# The repo as a git clone at /opt/rmx-vps, owned by the admin user (what bootstrap.sh makes).
ct 'useradd --create-home --shell /bin/bash rmx; install -d -o rmx -g rmx /opt/rmx-vps'
tar -C "$REPO" --exclude=.git -cf - . | docker exec -i "$NAME" tar -C /opt/rmx-vps -xf -
ct 'chown -R rmx:rmx /opt/rmx-vps'
docker exec "$NAME" cp /opt/rmx-vps/ansible/test/vault.yml /opt/rmx-vps/ansible/group_vars/all/vault.yml

# The image drops its package lists after every apt run (docker-clean); a real VPS keeps them.
ct 'rm -f /etc/apt/apt.conf.d/docker-clean; apt-get update -qq; apt-cache policy unattended-upgrades | grep -q Candidate'

# No DNS here, so Caddy can't get a certificate and Mosquitto would restart
# forever (every run "starts" it again). Give it a self-signed one where Caddy keeps its own.
ct 'd=/opt/rmx-vps/services/caddy/data/data/caddy/certificates/test/mqtt.rmx.lt && mkdir -p $d &&
	openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=mqtt.rmx.lt -keyout $d/mqtt.rmx.lt.key -out $d/mqtt.rmx.lt.crt 2>/dev/null'

# A test root instead of the real device CA, for the revocation lists below.
ct 'bash /opt/rmx-vps/ansible/test/device-crl-test.sh prepare && chown -R rmx:rmx /opt/rmx-vps/services/mosquitto/config'

fail() { echo "FAIL: $*" >&2; exit 1; }
# LEGO_TLS_SKIP_VERIFY: nothing trusts Pebble's own certificate.
play() { ct "cd /opt/rmx-vps/ansible && LEGO_TLS_SKIP_VERIFY=true ansible-playbook site.yml --skip-tags smoke -e direct_acme_server=$ACME $*"; }
ACME='' # the Pebble address, known after the docker role

# The real image may not exist yet (or the runner has no registry access), so the
# test gives Compose a local stand-in under the same name: Compose pulls only
# an image that is missing. The stub answers `healthcheck` and remembers
# `create-user` names like the app (a second create of the same name fails).
# Docker comes from the playbook, so install that part first (base brings gpg).
echo "== docker role first (for the app stand-in image)"
play --tags base,docker >"$LOG" 2>&1 || { tail -40 "$LOG"; exit 1; }
docker exec -i "$NAME" bash -c 'mkdir -p /tmp/stub && cat >/tmp/stub/rmx-server' <<'STUB'
#!/bin/sh
case "$1" in
healthcheck) exit 0 ;;
create-user)
	grep -qx "$2" /tmp/users 2>/dev/null && exit 1
	cat >/dev/null
	echo "$2" >>/tmp/users
	exit 0
	;;
esac
exit 1
STUB
docker exec -i "$NAME" bash -c 'cat >/tmp/stub/Dockerfile' <<'STUB'
FROM busybox:1.37
COPY rmx-server /app/rmx-server
RUN chmod +x /app/rmx-server
CMD ["sleep", "infinity"]
STUB
ct 'docker build -q -t ghcr.io/rmx-lt/rmx-server-app:production /tmp/stub >/dev/null'

# Pebble asks our DNS server on the published port, like Let's Encrypt does.
IP=$(ct "ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p'")
ct "docker run -d --name pebble -e PEBBLE_VA_NOSLEEP=1 -e PEBBLE_WFE_NONCEREJECT=0 ghcr.io/letsencrypt/pebble:2.10.3 \
	-config test/config/pebble-config.json -dnsserver $IP:53 >/dev/null"
ACME=https://$(ct "docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' pebble"):14000/dir

echo "== run 1: from empty"
if ! play >"$LOG" 2>&1; then
	grep -B1 -A14 -E '^(fatal|failed):' "$LOG" | head -80 || true
	tail -40 "$LOG"
	echo "== diagnostics" >&2
	ct 'docker run --rm --network none -v /tmp:/x --user 1883 eclipse-mosquitto:2.1-alpine id; journalctl -u docker -n 20 --no-pager' 2>&1 | tail -30 || true
	exit 1
fi
tail -30 "$LOG"

echo "== DNS: the zone over UDP and TCP, and nothing else"
name=mower-01.direct.rmx.lt
for proto in +notcp +tcp; do
	[[ $(ct "dig +short $proto @$IP $name") == 192.168.4.1 ]] || fail "no address for $name ($proto)"
done
for query in "example.com A" "rmx.lt A" ". NS" "direct.rmx.lt AXFR"; do
	answer=$(ct "dig +norecurse @$IP $query")
	grep -Eq 'status: REFUSED|Transfer failed' <<<"$answer" || fail "answered $query: $answer"
done

echo "== certificate: from run 1, not due, forced renewal, ACME server down"
cert=services/dns/data/certs/mower-01
pair() { ct "cd /opt/rmx-vps/$cert && sha256sum fullchain.pem privkey.pem"; }
cert_run() { ct "LEGO_TLS_SKIP_VERIFY=true rmx-direct-cert $*"; }
first=$(pair) || fail "run 1 got no certificate"
ct "cd /opt/rmx-vps/$cert && openssl x509 -in fullchain.pem -noout -checkhost $name | grep -q 'does match' &&
	openssl pkey -in privkey.pem -noout -text | grep -q prime256v1 &&
	[[ \$(grep -c BEGIN fullchain.pem) -ge 2 ]]" || fail "wrong certificate"
# The stub image has a shell, so this is what the app sees.
ct "cd /opt/rmx-vps/services && docker compose exec -T -u 65532:65532 app \
	sh -c 'cat \$DIRECT_CERT_DIR/mower-01/fullchain.pem \$DIRECT_CERT_DIR/mower-01/privkey.pem'" >/dev/null || fail "the app can't read it"
if ct "sudo -u rmx cat /opt/rmx-vps/$cert/privkey.pem" >/dev/null 2>&1; then fail "another user can read the key"; fi
[[ -z $(ct "dig +short @$IP TXT _acme-challenge.$name") ]] || fail "the TXT record is still there"
cert_run || fail "a run with nothing due failed"
[[ $(pair) == "$first" ]] || fail "renewed a certificate that is not due"
cert_run --renew-force || fail "forced renewal failed"
renewed=$(pair)
[[ $(sort -u <<<"$first"$'\n'"$renewed" | wc -l) == 4 ]] || fail "the forced renewal did not replace both files"
ct 'docker stop pebble >/dev/null'
if cert_run --renew-force; then fail "a renewal without an ACME server succeeded"; fi
[[ $(pair) == "$renewed" ]] || fail "a failed renewal changed the installed certificate"

echo "== revocation lists: the app writes one, the broker follows without a restart"
ct 'bash /opt/rmx-vps/ansible/test/device-crl-test.sh check' || fail "revocation lists"
signing_key() { ct 'sha256sum /opt/rmx-vps/services/app/data/device-ca/issuing.key.pem'; }
key_before=$(signing_key)

# The ACME server is still down here: the playbook must not mind.
echo "== run 2: must change nothing"
second=$(play | tee /dev/stderr)
grep -Eq 'changed=0 .*failed=0' <<<"$second" || fail "second run changed something"
[[ $(signing_key) == "$key_before" ]] || fail "second run changed the signing key"
echo "== --check after a manual change must report it"
ct "sed -i 's/^X11Forwarding no/X11Forwarding yes/' /etc/ssh/sshd_config.d/00-rmx.conf"
third=$(play --check --diff | tee /dev/stderr)
grep -q 'X11Forwarding' <<<"$third" || fail "--check did not see the manual change"
echo "OK: built from empty, idempotent, drift visible"
