#!/usr/bin/env bash
set -euo pipefail
: "${SHARDS:?}" "${MODE:?}"
[[ "$SHARDS" =~ ^[1-9][0-9]?$ ]]
mark() { printf '{"phase":"%s","at":"%s"}\n' "$1" "$(date -u +%FT%TZ)" | tee -a boringcache-phases.jsonl; }
tests=(boringcache run --profile core-tests --remote aws --read-only --fail-on-cache-error --fail-on-cache-miss)
prepare=(boringcache run --profile core-prepare --write --fail-on-cache-error)
mark doctor
boringcache doctor --remote aws --connect
case "$MODE" in
  seed)
    mark prepare
    "${prepare[@]}"
    mark done
    exit 0
    ;;
  replay)
    [[ "$SHARDS" == 12 ]]
    reserve=(boringcache remote reserve aws)
    shard_args=(--shard "5/12")
    prepare=(boringcache run --profile core-prepare --read-only --fail-on-cache-miss --fail-on-cache-error)
    ;;
  smoke) reserve=(boringcache remote reserve aws); shard_args=(--shard "1/$SHARDS") ;;
  full) reserve=(boringcache remote reserve aws --workers "$SHARDS"); shard_args=(--shards "$SHARDS") ;;
  *) exit 1 ;;
esac
mark reserve
reservation=$("${reserve[@]}")
mark prepare
if ! "${prepare[@]}"; then
  boringcache remote release aws "$reservation"
  exit 1
fi
mark shards
rc=0
"${tests[@]}" "${shard_args[@]}" --reservation "$reservation" || rc=$?
mark done
if (( rc != 0 )); then
  boringcache remote release aws "$reservation" || true
fi
exit "$rc"
