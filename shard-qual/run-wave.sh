#!/usr/bin/env bash
set -euo pipefail
case "$WAVE" in
  ops) profile=pilot-ops; count=4; command=(bash shard-qual/ops.sh) ;;
  *)
    command=(timeout 45m bash shard-qual/prepare-host --prepared-image bash shard-qual/backend-wave.sh)
    profile=pilot-backend
    count=$(jq -er 'length | select(. >= 1 and . <= 12)' <<< "$JOB_INDEXES")
    ;;
esac
mark() { printf '{"phase":"%s","at":"%s"}\n' "$1" "$(date -u +%FT%TZ)" | tee -a boringcache-phases.jsonl; }
mark doctor
boringcache doctor --remote aws --connect
flags=(--checkout "https://github.com/$GITHUB_REPOSITORY.git")
if [[ "$profile" == pilot-backend ]]; then
  flags+=(--env JOB_INDEXES --env WORKLOAD_ENTRIES --env DIAGNOSE_PRODUCT_FAILURES)
  mapfile -t extras < <(jq -r '.[]' <<< "$WORKLOAD_ENTRIES")
  for entry in timings temporal "${extras[@]}"; do
    tag=$(python3 -c 'import sys,tomllib; print(tomllib.load(open(".boringcache.toml","rb"))["entries"][sys.argv[1]]["tag"])' "$entry")
    status=$(boringcache check boringcache/posthog-pilot "$tag" --no-platform --json | jq -er '.results[0].status')
    case "$status" in
      hit) echo "Reusing prepared entry $entry" ;;
      miss) boringcache run --local --entry "$entry" --write --fail-on-cache-error -- bash shard-qual/seed-extra.sh "$entry" ;;
      *) echo "Prepared entry $entry is $status" >&2; exit 1 ;;
    esac
    flags+=(--entry "$entry")
  done
fi
mark reserve
reservation=$(boringcache remote reserve aws --workers "$count")
trap 'boringcache remote release aws "$reservation" >/dev/null 2>&1 || true' EXIT
if [[ "$profile" == pilot-backend ]]; then
  mark prepare
  boringcache run --profile core-prepare --read-only --fail-on-cache-miss --fail-on-cache-error
  flags+=(--fail-on-cache-miss)
fi
mark shards
result=0
placement=(--shards "$count")
if [[ "$count" == 1 ]]; then
  placement=(--shard 1/1 --receipt test-receipt.json)
fi
boringcache run --profile "$profile" --remote aws "${placement[@]}" --reservation "$reservation" --read-only --fail-on-cache-error "${flags[@]}" -- "${command[@]}" || result=$?
mark done
exit "$result"
