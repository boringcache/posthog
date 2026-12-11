#!/usr/bin/env bash
set -euo pipefail
OUT="$PWD/test-results"
mkdir -p "$OUT"
. shard-qual/services.sh
index=$(( $(cat shard-qual/wave-offset) + BORINGCACHE_SHARD_NUMBER - 1 ))
jq -e --argjson index "$index" '.[$index]' shard-qual/backend-plan.json > "$OUT/job.json"
row=$(jq -r .type "$OUT/job.json")
export GROUP SPLITS
GROUP=$(jq -r '.group // 1' "$OUT/job.json")
SPLITS=$(jq -r '.count // 1' "$OUT/job.json")
export GITHUB_WORKSPACE="$PWD" GITHUB_EVENT_NAME=schedule IS_MASTER=true GITHUB_OUTPUT="$OUT/outputs" GITHUB_ENV="$OUT/env"
export RUNNER_TEMP="$PWD/.pilot-tmp" RUNTIME_TEST_MAP_DIR="$OUT/runtime-test-map" TEMPORAL_VERSION_CHECK_DISABLED=1
mkdir -p "$RUNNER_TEMP" "$RUNTIME_TEST_MAP_DIR"
export CLICKHOUSE_COMPAT_PYTEST_TARGETS='posthog/clickhouse ee/clickhouse'
export COMPAT=false POE_LEG=false JSON_TARGETS=false JSON_TARGETS_FILES='' MODE=full
export COV_ARGS='' PYTEST_ARGS=--snapshot-warn-unused TEST_RUN_TIMEOUT=1020s
export PYTHONPATH="$PWD" PYTEST_PLUGINS=tools.runtime_test_map_plugin
export UV_HTTP_TIMEOUT=120
export AWS_S3_ALLOW_UNSAFE_RENAME=true BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=0
export PRODUCT_LEGS='[]' LEGACY_FILTERS='' LEGACY_PYTEST_ARGS=''
export CORE_FILES='' POE_FILES='' COMPAT_FILES='' TEMPORAL_FILES=''
cp shard-qual/test-durations .test_durations
cp shard-qual/test-durations.core .test_durations.core
export OIDC_RSA_PRIVATE_KEY SANDBOX_JWT_PRIVATE_KEY
OIDC_RSA_PRIVATE_KEY=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null)
SANDBOX_JWT_PRIVATE_KEY=$OIDC_RSA_PRIVATE_KEY
trap services_down EXIT
phase uv_sync uv sync --frozen --dev --python "$PYTHON_VERSION"
# A restored environment can carry an entry-point shebang from the seed host.
mkdir -p "$RUNNER_TEMP/bin"
printf '%s\n' '#!/bin/sh' 'exec python -m pytest "$@"' > "$RUNNER_TEMP/bin/pytest"
chmod +x "$RUNNER_TEMP/bin/pytest"
export PATH="$RUNNER_TEMP/bin:$PATH"
if [[ "$row" == json ]] || { [[ "$row" == product ]] && jq -e '.legs[].cwd | select(.=="products/canvas")' "$OUT/job.json" >/dev/null; }; then
  bash shard-qual/pilot-node.sh
  export PATH="$PWD/.pilot-node/bin:$PATH"
  phase canvas_npm npm ci --ignore-scripts --omit=dev --no-audit --no-fund --prefix products/canvas/packages/canvas_builder
fi
services_up
docker inspect --format '{{json .Config.Image}} {{json .Image}}' $(docker compose ps -q) > "$OUT/service-image-identities.txt"
mkdir -p frontend/dist .postgres-backups
touch frontend/dist/index.html frontend/dist/layout.html frontend/dist/exporter.html
phase download_mmdb ./bin/download-mmdb
cp profile-state/schema/schema-latest.sql.gz .postgres-backups/schema-latest.sql.gz
phase schema_restore ./bin/hogli db:restore-test-db
script=core
case "$row" in
  core) ;;
  json) export JSON_TARGETS=true CLICKHOUSE_HOGQL_USE_NEW_EVENTS_SCHEMA=true BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=100 ;;
  legacy) export POE_LEG=true PERSON_ON_EVENTS_V2_ENABLED=false PYTEST_ARGS='--snapshot-update --snapshot-warn-unused' ;;
  temporal) script=temporal; unset PERSON_ON_EVENTS_V2_ENABLED ;;
  product)
    script=product
    phase temporal_ready bin/wait-for-docker temporal
    phase temporal_attributes env PYTHONFAULTHANDLER=1 timeout --signal=ABRT --kill-after=30s 3m python manage.py register_temporal_search_attributes
    export PRODUCT_LEGS
    PRODUCT_LEGS=$(jq -c .legs "$OUT/job.json")
    export PYTEST_ADDOPTS='--reuse-db --durations-path ../../.test_durations --store-durations --junitxml=junit-product.xml'
    ;;
  *) exit 2 ;;
esac
rc=0
phase pytest bash "shard-qual/upstream-$script.sh" || rc=$?
if [[ $row == product ]]; then
  while read -r product_dir; do
    if [[ -s "$product_dir/junit-product.xml" ]]; then
      cp "$product_dir/junit-product.xml" "$OUT/junit-${product_dir##*/}.xml"
    else rc=1; fi
  done < <(jq -r '.legs[].cwd' "$OUT/job.json")
else
  if [[ -s junit-$script.xml ]]; then cp "junit-$script.xml" "$OUT/junit.xml"; else rc=1; fi
fi
python - "$OUT" <<'PY'
import json,sys
from pathlib import Path
from xml.etree import ElementTree as ET
d=Path(sys.argv[1])
results={}
for path in sorted(d.glob('junit*.xml')):
    cases=list(ET.parse(path).iter('testcase'))
    results[path.name]={'cases':len(cases),'failure':sum(c.find('failure') is not None or c.find('error') is not None for c in cases),'skipped':sum(c.find('skipped') is not None for c in cases)}
print(json.dumps(results))
(d/'counts.json').write_text(json.dumps(results))
if not results or any(not r['cases'] for r in results.values()): raise SystemExit(1)
PY
exit "$rc"
