#!/usr/bin/env bash
set -euo pipefail

[[ "$BC_REQUEST_ID" =~ ^[0-9a-f]{32}$ ]]
[[ "$GITHUB_RUN_ID" =~ ^[1-9][0-9]*$ ]]
[[ "$GITHUB_RUN_ATTEMPT" == 1 ]]
[[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ ]]
[[ "$(git rev-parse HEAD)" == "$GITHUB_SHA" ]]
[[ "$BC_SHARD" =~ ^[1-9][0-9]{0,2}/[1-9][0-9]{0,2}$ ]]

mkdir -p "$BC_RESULT_DIRECTORY"
status=0
boringcache run --local --read-only --fail-on-cache-miss --fail-on-cache-error \
  --profile "$BC_PROFILE" --shard "$BC_SHARD" || status=$?
printf '{"request_id":"%s","run_id":%s,"run_attempt":%s,"commit":"%s","exit_code":%s}\n' \
  "$BC_REQUEST_ID" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT" "$GITHUB_SHA" "$status" \
  > "$BC_RESULT_DIRECTORY/result.json"
exit "$status"
