#!/usr/bin/env bash
# Run in this computer's WSL Ubuntu. No network listener for PostgreSQL.
set -euo pipefail
cd "$(dirname "$0")"
export PATH="/usr/lib/postgresql/18/bin:$HOME/.local/bin:$PATH"
root="$HOME/.local/share/matweb-course"
dataset=database/sample.sql
if [[ ! -f "$dataset" ]]; then
  dataset=database/exercise.sql
  root="$root-exercise"
fi
mkdir -p -m 700 "$root"
export PGDATA="$root/pgdata" PGHOST="$root" PGPORT=55486 PGUSER="$(id -un)" PGDATABASE=postgres
if [[ ! -x "$root/venv/bin/python" ]]; then
  uv venv --python /usr/bin/python3 "$root/venv"
fi
if [[ ! -f "$root/installed" || backend/requirements.txt -nt "$root/installed" ]]; then
  uv pip install --python "$root/venv/bin/python" -r backend/requirements.txt
  touch "$root/installed"
fi
if [[ ! -s "$PGDATA/PG_VERSION" ]]; then
  initdb -D "$PGDATA" -U "$PGUSER" -E UTF8 --locale=C.UTF-8 --auth-local=peer --auth-host=reject
  echo "course $PGUSER course_reader" >> "$PGDATA/pg_ident.conf"
  sed -i '1i local matweb_course course_reader peer map=course' "$PGDATA/pg_hba.conf"
  printf "listen_addresses = ''\nunix_socket_directories = '%s'\nport = %s\n" "$root" "$PGPORT" >> "$PGDATA/postgresql.conf"
fi
if ! pg_ctl status >/dev/null; then
  pg_ctl -w -l "$root/postgres.log" start
fi
if [[ $(psql -XAtc "SELECT count(*) FROM pg_database WHERE datname='matweb_course'") == 0 ]]; then
  createdb matweb_course
fi
export PGDATABASE=matweb_course
if [[ $(psql -XAtc "SELECT to_regclass('public.material') IS NULL") == t ]]; then
  # Load into a new DB only. The upstream migrations include their own transactions.
  {
    echo 'BEGIN;'
    cat database/schema.sql "$dataset"
    for f in backend/matweb_fetcher/material_review/00*.sql; do
      if [[ "$f" == */004_read.sql && ! -f "${f%/*}/003_seed.sql" ]]; then
        echo "INSERT INTO matreview.catalog(state,reason) VALUES ('active','Course exercise');"
      fi
      sed -E '/^(BEGIN|COMMIT);[[:space:]]*$/d' "$f"
    done
    echo 'CREATE ROLE course_reader LOGIN IN ROLE matreview_reader;'
    echo 'ALTER ROLE course_reader SET default_transaction_read_only=on;'
    echo 'COMMIT;'
  } | psql -Xq -v ON_ERROR_STOP=1
fi
export MATREVIEW_READ_DSN="host=$PGHOST port=$PGPORT dbname=$PGDATABASE user=course_reader"
export MATREVIEW_SESSION_KEY="$("$root/venv/bin/python" -c 'import secrets; print(secrets.token_hex(32))')"
unset COURSE_LIVE_CONFIG MATREVIEW_AUTH_DSN MATREVIEW_REBUILT_MANIFEST MATREVIEW_REBUILT_ROOT MATREVIEW_RAW_ARCHIVE MATREVIEW_PUBLIC_BASE
cd backend
exec "$root/venv/bin/waitress-serve" --listen="127.0.0.1:${COURSE_PORT:-5086}" --call matweb_fetcher.material_review.web:create_app
