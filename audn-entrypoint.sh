#!/bin/bash
# Render entrypoint for ARTEX.
#
# Reproduces the canonical docker-compose topology inside ONE container:
#   1. PostgreSQL 15 on 127.0.0.1:5432 (scram-sha-256 host auth, as compose uses)
#   2. the artex binary (API + embedded SPA) bound to 0.0.0.0:$PORT
#   3. a one-shot bootstrap that reads the one-time setup token artex prints to
#      stderr and completes POST /api/auth/init, so the authenticated API is
#      reachable instead of sitting in the uninitialised state.
set -u

PORT="${PORT:-8787}"
PGDATA="/app/pgdata"
PGLOG="/app/pgdata/server.log"
PGUSER="artex"
PGPW="artexpw"
PGDB="artex"
PGBIN="/usr/lib/postgresql/15/bin"

mkdir -p /app/data /app/keys /app/pgdata /var/run/postgresql
chmod 0700 /app/keys 2>/dev/null || true
chown postgres:postgres /app/pgdata /var/run/postgresql

# ------------------------------------------------------------- postgres ---
if [ ! -f "$PGDATA/PG_VERSION" ]; then
  echo "[audn] initialising postgres cluster in $PGDATA" >&2
  rm -rf "${PGDATA:?}"/* 2>/dev/null || true
  chown postgres:postgres "$PGDATA"
  chmod 0700 "$PGDATA"
  printf '%s' "$PGPW" > /tmp/pgpw
  chown postgres:postgres /tmp/pgpw
  chmod 0600 /tmp/pgpw
  su -s /bin/sh postgres -c "$PGBIN/initdb -D '$PGDATA' -U '$PGUSER' --pwfile=/tmp/pgpw --auth-local=trust --auth-host=scram-sha-256" >&2 || {
    echo "[audn] initdb failed" >&2
    exit 1
  }
  rm -f /tmp/pgpw
  cat >> "$PGDATA/postgresql.conf" <<'PGCONF'
listen_addresses = '127.0.0.1'
port = 5432
unix_socket_directories = '/var/run/postgresql'
PGCONF
fi

echo "[audn] starting postgres" >&2
su -s /bin/sh postgres -c "$PGBIN/pg_ctl -D '$PGDATA' -l '$PGLOG' -w start" >&2 || {
  echo "[audn] postgres failed to start" >&2
  tail -n 50 "$PGLOG" >&2 || true
  exit 1
}

if ! su -s /bin/sh postgres -c "$PGBIN/psql -h /var/run/postgresql -U '$PGUSER' -d postgres -tAc \"select 1 from pg_database where datname='$PGDB'\"" | grep -q 1; then
  echo "[audn] creating database $PGDB" >&2
  su -s /bin/sh postgres -c "$PGBIN/createdb -h /var/run/postgresql -U '$PGUSER' '$PGDB'" >&2 || exit 1
fi

# ------------------------------------------------------------- artex ---
export ARTEX_PG_DSN="postgres://${PGUSER}:${PGPW}@127.0.0.1:5432/${PGDB}?sslmode=disable"
export ARTEX_JWT_KEY_DIR="/app/keys"
export ARTEX_PG_CONNECT_TIMEOUT="15"
# No artex-runner sidecar in a single container, so run unsandboxed rather than
# refusing every task. This is a documented, loudly-warned mode.
export ARTEX_SANDBOX="off"
# The agent-isolation self-test is fail-closed; accept the degraded banner.
export ARTEX_ALLOW_UNISOLATED="1"

cd /app
: > /app/data/artex.stderr.log

# artex ignores $PORT: translate it onto -addr. stderr is duplicated to a file so
# the one-time setup token can be scraped from it (it is deliberately not part of
# the /api/logs sink).
./start.sh -addr "0.0.0.0:${PORT}" -data /app/data -proxy "127.0.0.1:8788" \
  2> >(tee -a /app/data/artex.stderr.log >&2) &
ARTEX_PID=$!

# One-shot bootstrap: read the setup token from stderr and run /api/auth/init.
(
  for _ in $(seq 1 240); do
    s=$(curl -fsS "http://127.0.0.1:${PORT}/api/auth/status" 2>/dev/null) || { sleep 1; continue; }
    case "$s" in
      *'"initialized":true'*)
        echo "[audn] admin password already set" >&2
        exit 0
        ;;
    esac
    tok=$(grep -ao 'Setup token for the /setup page: [0-9a-fA-F]\{16,\}' /app/data/artex.stderr.log 2>/dev/null \
          | tail -n 1 | sed 's/.*: //')
    if [ -n "${tok:-}" ]; then
      pw="${ARTEX_ADMIN_PASSWORD:-ArtexSandbox2024!}"
      printf '{"password":"%s","setup_token":"%s"}' "$pw" "$tok" > /tmp/init.json
      code=$(curl -sS -o /app/data/init.json -w '%{http_code}' \
                  -X POST "http://127.0.0.1:${PORT}/api/auth/init" \
                  -H 'Content-Type: application/json' \
                  --data-binary @/tmp/init.json 2>/dev/null || echo 000)
      rm -f /tmp/init.json
      echo "[audn] admin bootstrap complete (http=$code)" >&2
      exit 0
    fi
    sleep 1
  done
  echo "[audn] admin bootstrap timed out" >&2
) &

wait "$ARTEX_PID"
