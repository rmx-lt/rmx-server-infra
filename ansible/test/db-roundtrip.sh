#!/bin/bash
# rmx-ci backup -> change the data -> rmx-ci restore, against a throwaway
# db started from the real services/compose.yaml (rmx-ci finds it
# through Compose by service name, #41). Needs Docker and root.
# Run from the repo: sudo ansible/test/db-roundtrip.sh
set -euo pipefail

REPO=$(cd "$(dirname "$0")/../.." && pwd)
CI=$REPO/ansible/ci/rmx-ci.sh
ENV_FILE=$REPO/services/app/.env
[[ -e $ENV_FILE ]] && { echo "refusing: $ENV_FILE exists (not a test checkout?)" >&2; exit 1; }
WORK=$(mktemp -d)
compose() { docker compose -f "$REPO/services/compose.yaml" "$@"; }
cleanup() {
	compose down -v >/dev/null 2>&1 || true
	rm -rf "$WORK" "$ENV_FILE" "$REPO/services/app/data" "$REPO/services/mosquitto/data"
}
trap cleanup EXIT

psql() { compose exec -T db psql -U app -d "${DB:-app}" -v ON_ERROR_STOP=1 -tA "$@"; }

printf 'APP_DB_PASSWORD=test\nAPP_MQTT_PASSWORD=test\nAPP_TAG=sha-0000000\n' >"$ENV_FILE"
compose up -d --wait db
sleep 3 # the image restarts postgres once after its init scripts
for _ in $(seq 60); do compose exec -T db pg_isready -U app -q && break; sleep 1; done

psql -q -c "CREATE EXTENSION IF NOT EXISTS timescaledb" \
	-c "CREATE TABLE readings(ts timestamptz NOT NULL, v int)" \
	-c "SELECT create_hypertable('readings','ts')" \
	-c "INSERT INTO readings SELECT now() - i * interval '1 hour', i FROM generate_series(1,500) i" >/dev/null
before=$(psql -c "SELECT count(*), sum(v) FROM readings")
echo "before: $before"
# A firmware image of the largest size (4128768 bytes), stored as the app does it.
psql -q -c "CREATE TABLE firmware_images(version text PRIMARY KEY, image bytea NOT NULL)" \
	-c "ALTER TABLE firmware_images ALTER COLUMN image SET STORAGE EXTERNAL" \
	-c "INSERT INTO firmware_images SELECT '1.0.0', string_agg(sha256(i::text::bytea), '' ORDER BY i) FROM generate_series(1, 129024) i" >/dev/null
FIRMWARE="SELECT version, length(image), sha256(image) FROM firmware_images"
firmware=$(psql -c "$FIRMWARE")
echo "firmware: $firmware"

mkdir -p "$REPO/services/mosquitto/data/store"
echo "retained-message-store" >"$REPO/services/mosquitto/data/store/mosquitto.db"
CA_DIR=$REPO/services/app/data/device-ca
install -d -o 65532 -g 65532 -m 0700 "$CA_DIR"
install -o 65532 -g 65532 -m 0600 <(echo "signing-key") "$CA_DIR/issuing.key.pem"

RMX_REPO=$REPO "$CI" backup >"$WORK/backup.tar.gz"
listing=$(tar -tzf "$WORK/backup.tar.gz")
grep -qx './app.dump' <<<"$listing"
grep -q 'services/mosquitto/data/store/mosquitto.db' <<<"$listing"
grep -q 'services/app/data/device-ca/issuing.key.pem' <<<"$listing"

psql -q -c "DELETE FROM readings WHERE v > 10" -c "DELETE FROM firmware_images" -c "INSERT INTO readings VALUES (now(), -1)" >/dev/null
rm "$REPO/services/mosquitto/data/store/mosquitto.db"
# A rebuilt server: the app made another key at its first start.
echo "new-key" >"$CA_DIR/issuing.key.pem"
echo "new-list" >"$CA_DIR/crl.pem"
echo "damaged: $(psql -c 'SELECT count(*), sum(v) FROM readings')"

RMX_REPO=$REPO RMX_ADMIN=root "$CI" restore "$WORK/backup.tar.gz"
after=$(psql -c "SELECT count(*), sum(v) FROM readings")
echo "after:  $after"
[[ $before == "$after" ]] || { echo "FAIL: data differs after restore" >&2; exit 1; }
[[ $(psql -c "SELECT count(*) FROM timescaledb_information.hypertables") == 1 ]] || { echo "FAIL: hypertable lost" >&2; exit 1; }
[[ $(cat "$REPO/services/mosquitto/data/store/mosquitto.db") == retained-message-store ]] || { echo "FAIL: mosquitto store not restored" >&2; exit 1; }
[[ $(psql -c "$FIRMWARE") == "$firmware" ]] || { echo "FAIL: firmware not restored" >&2; exit 1; }
[[ $(cat "$CA_DIR/issuing.key.pem") == signing-key && ! -e $CA_DIR/crl.pem ]] || { echo "FAIL: signing key not restored" >&2; exit 1; }
[[ $(stat -c '%u %a' "$CA_DIR" "$CA_DIR/issuing.key.pem" | xargs) == '65532 700 65532 600' ]] || { echo "FAIL: owner or mode of the signing key" >&2; exit 1; }
echo "OK: backup and restore round trip"
