unset GITHUB_TOKEN # reserved var injected by Depot CI; can't override via env: (see workflow env note)
set +e
# Open PR heads must have retry diagnostics before blanket retries are enabled.
RETRY_ARGS=()
if grep -qF '"posthog.runner_name"' posthog/conftest.py; then
    RETRY_ARGS=(--force-reruns 1 --reruns-delay 1)
fi
# Pick the split algorithm and granularity at runtime (see Run Core tests).
SPLITTING_ALGORITHM=duration_based_chunks
SPLIT_GRANULARITY=()
if python -c "from pytest_split.algorithms import Algorithms; from pytest_split.plugin import PytestSplitFilePlugin; raise SystemExit(0 if 'optimal_chunks' in Algorithms.names() else 1)" 2>/dev/null; then
    SPLITTING_ALGORITHM=optimal_chunks
    SPLIT_GRANULARITY=(--split-granularity=file)
    # Plan path disabled while the cached plan predates the temporal
    # routing move, see the .github workflow for the full note.
    :
fi
# Depot-only quarantine: the data-modeling materialize path (get_s3_client) 403s on
# MinIO on Depot-native CI only — MinIO itself is reachable with the standard test creds
# (verified via boto3 LIST/CREATE/HEAD), so root cause is env-specific and not yet
# isolated (tracked for follow-up). All three tests below run that materialize path; the
# two timeout tests fail downstream (hogql_table never reached).
# The --deselect guards stay on both branches so a selected run can't re-enable them.
if [[ "$MODE" == "selected" ]]; then
    # Selected mode uses the same single-retry budget as the full run.
    SELECTED_SPLIT=()
    if [[ "${SPLITS}" -gt 1 ]]; then
        SELECTED_SPLIT=(--splits "${SPLITS}" --group "${GROUP}"
                        --splitting-algorithm="$SPLITTING_ALGORITHM" "${SPLIT_GRANULARITY[@]}")
    fi
    # shellcheck disable=SC2086
    timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db -o junit_duration_report=call $TEMPORAL_FILES \
        "${SELECTED_SPLIT[@]}" \
        "${RETRY_ARGS[@]}" -r fEsxXR \
        --junitxml=junit-temporal.xml \
        $PYTEST_ARGS
else
    # No per-test pytest --timeout; rely on TEST_RUN_TIMEOUT as the single
    # safety net. The per-test timeout also terminates the whole process, so it adds
    # no protection beyond that bound.
    timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db -o junit_duration_report=call posthog/temporal products/signals/backend/emission \
        --splits ${SPLITS} --group ${GROUP} \
        --durations=100 --durations-min=1.0 --store-durations \
        --pytest-durations=100 \
        --splitting-algorithm="$SPLITTING_ALGORITHM" \
        "${SPLIT_GRANULARITY[@]}" \
        "${RETRY_ARGS[@]}" -r fEsxXR \
        --junitxml=junit-temporal.xml \
        $PYTEST_ARGS
fi
exit_code=$?
set -e
if [ $exit_code -eq 124 ] || { [ $exit_code -eq 137 ] && [ "$SECONDS" -ge "${TEST_RUN_TIMEOUT%s}" ]; }; then
    echo "::error::The tests ran longer than $TEST_RUN_TIMEOUT and were stopped"
    echo "timed_out=true" >> "$GITHUB_OUTPUT"
    exit 124
elif [ $exit_code -eq 5 ]; then
    echo "No tests collected for this shard, this is expected when splitting tests"
    exit 0
else
    exit $exit_code
fi
