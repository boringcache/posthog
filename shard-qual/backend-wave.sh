#!/usr/bin/env bash
set -euo pipefail
OUT="$PWD/test-results"
mkdir -p "$OUT"
. shard-qual/services.sh
mkdir -p "$PWD/.pilot-tmp"
python shard-qual/upstream-step.py environment > "$PWD/.pilot-tmp/upstream-env.sh"
. "$PWD/.pilot-tmp/upstream-env.sh"
index=$(jq -er --argjson slot "$BORINGCACHE_SHARD_NUMBER" '.[$slot - 1] | numbers' <<< "$JOB_INDEXES")
jq -e --argjson index "$index" '.[$index]' shard-qual/backend-plan.json > "$OUT/job.json"
row=$(jq -r .type "$OUT/job.json")
export GROUP SPLITS
GROUP=$(jq -r '.group // 1' "$OUT/job.json")
SPLITS=$(jq -r '.concurrency // 1' "$OUT/job.json")
export CLICKHOUSE_SERVER_IMAGE
if [[ $row == product ]]; then
  CLICKHOUSE_SERVER_IMAGE=$(jq -er .local .github/clickhouse-versions.json)
else
  CLICKHOUSE_SERVER_IMAGE=$(jq -er .oldest_supported .github/clickhouse-versions.json)
fi
export GITHUB_WORKSPACE="$PWD" GITHUB_EVENT_NAME=schedule IS_MASTER=true GITHUB_OUTPUT="$OUT/outputs" GITHUB_ENV="$OUT/env"
export GITHUB_STEP_SUMMARY="$OUT/step-summary.md"
export RUNNER_TEMP="$PWD/.pilot-tmp" RUNTIME_TEST_MAP_DIR="$OUT/runtime-test-map" TEMPORAL_VERSION_CHECK_DISABLED=1
mkdir -p "$RUNNER_TEMP" "$RUNTIME_TEST_MAP_DIR"
export COMPAT=false POE_LEG=false JSON_TARGETS=false JSON_TARGETS_FILES='' MODE=''
export COV_ARGS='' PYTEST_ARGS=--snapshot-warn-unused
export PYTHONPATH="$PWD" PYTEST_PLUGINS=tools.runtime_test_map_plugin
export AWS_S3_ALLOW_UNSAFE_RENAME=true BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=0
export MODAL_TOKEN_ID='' MODAL_TOKEN_SECRET=''
export PRODUCT_LEGS='[]' LEGACY_FILTERS='' LEGACY_PYTEST_ARGS=''
export CORE_FILES='' POE_FILES='' COMPAT_FILES='' TEMPORAL_FILES=''
export OIDC_RSA_PRIVATE_KEY SANDBOX_JWT_PRIVATE_KEY
OIDC_RSA_PRIVATE_KEY=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null)
SANDBOX_JWT_PRIVATE_KEY=$OIDC_RSA_PRIVATE_KEY
trap services_down EXIT
job=django
if [[ $row == product ]]; then job=turbo-tests; fi
source_step() {
  phase "$1" python shard-qual/upstream-step.py run "$job" "$2"
}
if [[ $row == product ]]; then
  unset WAIT_FOR_DOCKER_LAUNCH_RETRY_DELAY
  source_step clean_data 'Clean up data directories'
  source_step compose_launch 'Start services'
else
  source_step signal_fanout 'Install signal-fanout'
  source_step clean_data 'Clean up data directories with container permissions'
  source_step validate_products 'Safeguard: ensure no stray Python modules at product root'
  source_step compose_launch 'Stop/Start stack with Docker Compose'
  source_step hosts 'Add service hostnames to /etc/hosts'
fi
export pythonLocation="$UV_PROJECT_ENVIRONMENT"

# A restored environment can carry an entry-point shebang from the seed host.
mkdir -p "$RUNNER_TEMP/bin"
printf '%s\n' '#!/bin/sh' 'exec python -m pytest "$@"' > "$RUNNER_TEMP/bin/pytest"
chmod +x "$RUNNER_TEMP/bin/pytest"
export PATH="$RUNNER_TEMP/bin:$PATH"
if [[ "$row" == product || "$row" == json ]]; then
  export PATH="$PWD/.pilot-node/bin:$PATH"
fi
if [[ "$row" == product ]]; then
  package_manager=$(jq -er '.packageManager | select(test("^pnpm@[0-9]+\\.[0-9]+\\.[0-9]+$"))' package.json)
  export TURBO_TELEMETRY_DISABLED=1 NEXT_TELEMETRY_DISABLED=1
  phase pnpm npm install --global --prefix "$PWD/.pilot-node" --no-fund --no-audit --fetch-retries=2 --fetch-timeout=45000 --fetch-retry-mintimeout=5000 --fetch-retry-maxtimeout=15000 "$package_manager"
  test "pnpm@$(pnpm --version)" = "$package_manager"
fi
source_step uv_sync 'Install Python dependencies'
if [[ $row == product ]]; then source_step hosts 'Add service hostnames to /etc/hosts'; fi
if [[ "$row" == json ]]; then source_step canvas_npm 'Install canvas builder dependencies'; fi
source_step needed_files 'Set up needed files'
source_step compose_wait 'Wait for Docker services'
docker inspect --format '{{json .Config.Image}} {{json .Image}}' $(docker compose ps -q) > "$OUT/service-image-identities.txt"
if [[ -f profile-state/schema/schema-latest.sql.gz ]]; then
  cp profile-state/schema/schema-latest.sql.gz schema.sql.gz
fi
source_step prime_schema 'Prime test_posthog from cached schema'
if [[ $(sed -n 's/^restored=//p' "$GITHUB_OUTPUT" | tail -1) != true ]]; then
  source_step migrate 'Migrate test_posthog from scratch'
fi
script=core
case "$row" in
  core) ;;
  json) export JSON_TARGETS=true CLICKHOUSE_HOGQL_USE_NEW_EVENTS_SCHEMA=true BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=100 ;;
  legacy) export POE_LEG=true PERSON_ON_EVENTS_V2_ENABLED=false PYTEST_ARGS='--snapshot-update --snapshot-warn-unused' ;;
  temporal) script=temporal; unset PERSON_ON_EVENTS_V2_ENABLED ;;
  product)
    script=product
    source_step temporal_attributes 'Register Temporal search attributes'
    export PRODUCT_LEGS
    PRODUCT_LEGS=$(jq -c '.legs' "$OUT/job.json")
    export PYTEST_ADDOPTS='--reuse-db --durations-path ../../.test_durations --store-durations --junitxml=junit-product.xml'
    ;;
  *) exit 2 ;;
esac
mkdir -p /tmp/test-durations-plan
cp -a profile-state/timings/. /tmp/test-durations-plan/
source_step pinned_timing 'Apply the pinned sharding plan'
export RUNNER_OS_NAME=Linux RUNNER_ARCH_NAME=X64
phase temporal_version python shard-qual/upstream-step.py run temporal-test-servers version
export CACHE_DIR="$PWD/profile-state/temporal" CHECKSUMS="$RUNNER_TEMP/temporal-test-servers.sha256"
phase temporal_link python shard-qual/upstream-step.py run temporal-test-servers link
if [[ "$row" == product && -f products/canvas/packages/canvas_builder/package.json ]] && jq -e '.legs[].cwd | select(.=="products/canvas")' "$OUT/job.json" >/dev/null; then
  source_step canvas_npm 'Install canvas builder dependencies'
fi
if jq -e 'index("tokenizer") != null' <<< "$WORKLOAD_ENTRIES" >/dev/null; then
  export TIKTOKEN_CACHE_DIR="$PWD/profile-state/tokenizer"
fi
if jq -e 'index("duckdb") != null' <<< "$WORKLOAD_ENTRIES" >/dev/null; then
  mkdir -p "$HOME/.duckdb"
  cp -a "$PWD/profile-state/duckdb/." "$HOME/.duckdb/extensions/"
fi
rc=0
source_step pytest "run-$script-tests" || rc=$?
if [[ $row == product ]]; then
  test_rc=$rc
  prepare_rc=0
  source_step prepare_junit 'Prepare product JUnit for Trunk' || { prepare_rc=$?; rc=1; }
  if [[ ${DIAGNOSE_PRODUCT_FAILURES:-false} == true && $test_rc != 0 && $prepare_rc == 0 ]] &&
     ! grep -Eq '^(timed_out|non_test_failure)=true$' "$GITHUB_OUTPUT"; then
    export SNAPSHOT_ARGS=--snapshot-warn-unused
    source_step diagnostic_rerun quarantine_rerun || :
    if [[ -d "$RUNNER_TEMP/quarantine-rerun" ]]; then
      mkdir -p "$OUT/diagnostic-rerun"
      find "$RUNNER_TEMP/quarantine-rerun" -maxdepth 1 -type f -exec cp '{}' "$OUT/diagnostic-rerun/" \;
    fi
  fi
  source_step stage_junit 'Stage product JUnit' || rc=1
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
