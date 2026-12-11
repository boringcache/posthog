#!/usr/bin/env bash
set -euo pipefail
OUT="$PWD/prepare-out"
mkdir -p "$OUT"
. shard-qual/services.sh
trap services_down EXIT
phase uv_sync uv sync --frozen --dev --python "$PYTHON_VERSION"
if [ ! -x profile-state/sqlx/bin/sqlx ]; then
  if ! command -v rustup > /dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain none > "$OUT/rustup.log" 2>&1
    . "$HOME/.cargo/env"
  fi
  rustup toolchain install 1.91.1 --profile minimal >> "$OUT/rustup.log" 2>&1
  phase sqlx_build cargo +1.91.1 install sqlx-cli --version 0.8.0 --features postgres --no-default-features --locked --root "$PWD/profile-state/sqlx"
fi
if [ ! -s profile-state/schema/schema-latest.sql.gz ]; then
  schema_services_up
  phase migrate python manage.py migrate
  mkdir -p profile-state/schema
  (docker compose exec -T db pg_dump --schema-only --clean --if-exists -U posthog posthog && \
   docker compose exec -T db pg_dump --data-only --table=django_migrations -U posthog posthog) | gzip > profile-state/schema/schema-latest.sql.gz
  gunzip -t profile-state/schema/schema-latest.sql.gz
fi
sha256sum uv.lock profile-state/schema/schema-latest.sql.gz profile-state/sqlx/bin/sqlx | tee "$OUT/input-sha256.txt"
