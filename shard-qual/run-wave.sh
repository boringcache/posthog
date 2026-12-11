#!/usr/bin/env bash
set -euo pipefail
case "$WAVE" in
  ops) profile=pilot-ops; count=4 ;;
  0|12|24|36|48|60)
    profile=pilot-backend
    count=$(( $(jq length shard-qual/backend-plan.json) - WAVE ))
    if (( count > 12 )); then count=12; fi ;;
  *) echo 'Unsupported wave'; exit 2 ;;
esac
mark() { printf '{"phase":"%s","at":"%s"}\n' "$1" "$(date -u +%FT%TZ)" | tee -a boringcache-phases.jsonl; }
mark doctor
boringcache doctor --remote aws --connect
mark reserve
reservation=$(boringcache remote reserve aws --workers "$count")
trap 'boringcache remote release aws "$reservation" >/dev/null 2>&1 || true' EXIT
flags=()
if [[ "$profile" == pilot-backend ]]; then
  mark prepare
  boringcache run --profile core-prepare --read-only --fail-on-cache-miss --fail-on-cache-error
  flags+=(--fail-on-cache-miss)
fi
mark shards
result=0
boringcache run --profile "$profile" --remote aws --shards "$count" --reservation "$reservation" --read-only --fail-on-cache-error "${flags[@]}" || result=$?
mark done
exit "$result"
