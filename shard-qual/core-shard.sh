#!/usr/bin/env bash
set -euo pipefail
: "${BORINGCACHE_SHARD_NUMBER:?run with --shards N or --shard I/N}" "${BORINGCACHE_SHARD_COUNT:?run with --shards N or --shard I/N}"
OUT="$PWD/test-results"
mkdir -p "$OUT"
. shard-qual/services.sh
trap services_down EXIT
test -s shard-qual/test-durations
cp shard-qual/test-durations .test_durations
phase uv_sync uv sync --frozen --dev --python "$PYTHON_VERSION"
targets=(posthog ee/)
ignores=(--ignore=posthog/temporal --ignore=posthog/dags --ignore=common/hogvm/python/test --ignore=posthog/test/repo_invariants)
pytest_command=(python -m pytest)
duration_count=1000
snapshot_args=(--snapshot-warn-unused)
case "${BACKEND_ROW:-default}" in
  default) ;;
  legacy-persons)
    export PERSON_ON_EVENTS_V2_ENABLED=false
    targets=(./posthog/clickhouse/ ee/clickhouse/)
    ignores+=(--ignore=posthog/hogql_queries --ignore=posthog/hogql)
    snapshot_args+=(--snapshot-update)
    ;;
  temporal)
    unset PERSON_ON_EVENTS_V2_ENABLED
    export AWS_S3_ALLOW_UNSAFE_RENAME=true BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=0
    targets=(posthog/temporal products/signals/backend/emission)
    ignores=()
    pytest_command=(timeout --signal=INT --kill-after=30s 1020s python -m pytest)
    duration_count=100
    ;;
  *) printf 'Unknown backend row %s\n' "$BACKEND_ROW" >&2; exit 1 ;;
esac
split_args=(--splitting-algorithm=duration_based_chunks)
if python -c "from pytest_split.algorithms import Algorithms; from pytest_split.plugin import PytestSplitFilePlugin; raise SystemExit(0 if 'optimal_chunks' in Algorithms.names() else 1)" 2>/dev/null; then
  split_args=(--splitting-algorithm=optimal_chunks --split-granularity=file)
  if [[ ${BACKEND_ROW:-default} == default ]] && [ -s shard-qual/test-durations.core ] && python -c 'from pytest_split.plugin import SUPPORTS_SPLIT_PLAN_PATH' 2>/dev/null; then
    cp shard-qual/test-durations.core .test_durations.core
    split_args+=(--split-plan-path .test_durations.core)
  fi
fi
retry_args=()
if grep -qF '"posthog.runner_name"' posthog/conftest.py; then
  retry_args=(--force-reruns 1 --reruns-delay 1)
fi
printf 'Backend row %s, shard %s/%s with %s\n' "${BACKEND_ROW:-default}" "$BORINGCACHE_SHARD_NUMBER" "$BORINGCACHE_SHARD_COUNT" "${split_args[*]}"
services_up
docker inspect --format '{{json .Config.Image}} {{json .Image}}' $(docker compose ps -q) > "$OUT/service-image-identities.txt"
docker inspect --format '{{.Name}} {{json .Mounts}}' $(docker compose ps -q db clickhouse) > "$OUT/database-mounts.txt"
docker compose ps --format '{{.Service}} {{.State}} {{.Health}} {{.Publishers}}' > "$OUT/service-state.txt"
mkdir -p frontend/dist .postgres-backups
touch frontend/dist/index.html frontend/dist/layout.html frontend/dist/exporter.html
phase download_mmdb ./bin/download-mmdb
cp profile-state/schema/schema-latest.sql.gz .postgres-backups/schema-latest.sql.gz
phase schema_restore ./bin/hogli db:restore-test-db
rc=0
if [[ -f shard-qual/enable-signup-probe ]]; then
  export PYTHONPATH="$PWD/shard-qual${PYTHONPATH:+:$PYTHONPATH}"
  pytest_command+=(-p signup_probe)
fi
phase pytest "${pytest_command[@]}" -v --tb=short --reuse-db -o junit_duration_report=call "${targets[@]}" -m 'not async_migrations' "${ignores[@]}" --splits "$BORINGCACHE_SHARD_COUNT" --group "$BORINGCACHE_SHARD_NUMBER" "${split_args[@]}" "${retry_args[@]}" --junitxml="$OUT/junit.xml" "${snapshot_args[@]}" --durations="$duration_count" --durations-min=1.0 --store-durations --pytest-durations=100 -r fEsxXR || rc=$?
tail -5 "$OUT/pytest.log"
if [[ "$rc" == 5 ]]; then
  echo "No tests collected for this shard"
  exit 0
fi
exit "$rc"
