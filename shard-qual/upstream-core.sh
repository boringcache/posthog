unset GITHUB_TOKEN # reserved var injected by Depot CI; can't override via env: (see workflow env note)
set +e
# Enable retries only when the checkout includes retry diagnostics.
RETRY_ARGS=()
if grep -qF '"posthog.runner_name"' posthog/conftest.py; then
    RETRY_ARGS=(--force-reruns 1 --reruns-delay 1)
fi
# A missing --cov-config file aborts pytest, so skip coverage if it is absent.
if [[ -n "$COV_ARGS" && ! -f .github/coverage-core.cfg ]]; then
    COV_ARGS=""
fi
# A checkout without the matching test pins must use legacy mode.
if [[ "$PERSON_ON_EVENTS_V2_ENABLED" == "true" ]] && ! grep -qF "marker: person-on-events-default" .depot/workflows/ci-backend.yml; then
    echo "::notice::Checked-out revision predates the person-on-events default, running Core in legacy mode"
    export PERSON_ON_EVENTS_V2_ENABLED=false
fi
# Unsupported pytest-split flags abort collection, so probe the installed plugin.
SPLITTING_ALGORITHM=duration_based_chunks
SPLIT_GRANULARITY=()
if python -c "from pytest_split.algorithms import Algorithms; from pytest_split.plugin import PytestSplitFilePlugin; raise SystemExit(0 if 'optimal_chunks' in Algorithms.names() else 1)" 2>/dev/null; then
    SPLITTING_ALGORITHM=optimal_chunks
    SPLIT_GRANULARITY=(--split-granularity=file)
    # Scope the file-mode plan to Core's clean per-segment durations when the
    # pinned pytest-split supports it; only persons-on-events-off, non-compat Core
    # matches the .core run-set (the events_json rows do not), and a missing
    # file falls back to the union. A selected run needs a plugin that scopes
    # the plan file to its targets.
    PLAN_CAPABILITY=SUPPORTS_SPLIT_PLAN_PATH
    if [[ "$MODE" == "selected" ]]; then
        PLAN_CAPABILITY=SCOPES_SPLIT_PLAN_PATH
    fi
    if [ -f .test_durations.core ] && [[ "${POE_LEG}" != "true" ]] && [[ "${COMPAT}" != "true" ]] && [[ "$JSON_TARGETS" != "true" ]] && python -c "from pytest_split.plugin import $PLAN_CAPABILITY" 2>/dev/null; then
        SPLIT_GRANULARITY+=(--split-plan-path .test_durations.core)
    fi
fi
if [[ "$JSON_TARGETS" == "true" ]]; then
    # The events_json leg. The job checks out the PR head, and a head without
    # the list also predates the JSON-mode test fixes that came before it, so
    # its listed tests would fail on code the PR did not touch. The merge
    # queue's trunk-merge/** head always has the list, so the gate still runs.
    if [[ ! -f .github/new-events-schema-targets.txt ]]; then
        echo "::notice::The checked-out revision predates .github/new-events-schema-targets.txt, so the events_json leg runs nothing until this branch rebases onto master"
        exit 0
    fi
    # A narrowed run hands over its paths, and every other run takes the
    # whole list. Parse it the way turbo-discover.js does.
    if [[ -n "$JSON_TARGETS_FILES" ]]; then
        read -r -a json_candidates <<< "$JSON_TARGETS_FILES"
    else
        mapfile -t json_candidates < <(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's:/*$::' -e '/^$/d' .github/new-events-schema-targets.txt)
    fi
    # The PR head can lack a path that the merged list names. pytest stops
    # with a usage error on a missing path, so skip that path and say so.
    json_targets=()
    for target in "${json_candidates[@]}"; do
        if [[ -e "$target" ]]; then
            json_targets+=("$target")
        else
            echo "::warning::events_json path $target does not exist in this checkout, so it does not run"
        fi
    done
    if [[ ${#json_targets[@]} -eq 0 ]]; then
        exit 0
    fi
    JSON_SPLIT=()
    if [[ "${SPLITS}" -gt 1 ]]; then
        JSON_SPLIT=(--splits "${SPLITS}" --group "${GROUP}"
                    --splitting-algorithm="$SPLITTING_ALGORITHM" "${SPLIT_GRANULARITY[@]}")
    fi
    if [[ "$GITHUB_EVENT_NAME" == "schedule" ]]; then
        # The hourly run keeps every listed test and records which ones read the
        # JSON tables. The timing workflow builds the prune manifest from it.
        export POSTHOG_EVENTS_SCHEMA_RECORD_PATH=events-schema-record.json
    elif [[ "$GITHUB_EVENT_NAME" == "pull_request" && "$GITHUB_HEAD_REF" != trunk-merge/* && -f events-schema-prune.json ]]; then
        # Skips the tests that a recording showed never read the JSON tables. The
        # merge queue runs every listed test, so a skipped test whose code starts
        # to read those tables still fails before the change reaches master.
        export POSTHOG_EVENTS_SCHEMA_PRUNE_MANIFEST=events-schema-prune.json
    fi
    # No --store-durations, because the timing data describes legacy-table runs only.
    # shellcheck disable=SC2086
    timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db -o junit_duration_report=call "${json_targets[@]}" \
        "${JSON_SPLIT[@]}" \
        "${RETRY_ARGS[@]}" -r fEsxXR \
        --junitxml=junit-core.xml \
        $COV_ARGS \
        $PYTEST_ARGS
elif [[ "$MODE" == "selected" ]]; then
    # Selected mode: run only the test files chosen by the snob shadow selector.
    # Sharded only when build_django_matrix sized the segment above one
    # shard. One pytest retry.
    if [[ "${COMPAT}" == "true" ]]; then
        targets="$COMPAT_FILES"
    elif [[ "${POE_LEG}" == "true" ]]; then
        targets="$POE_FILES"
    else
        targets="$CORE_FILES"
    fi
    SELECTED_SPLIT=()
    if [[ "${SPLITS}" -gt 1 ]]; then
        SELECTED_SPLIT=(--splits "${SPLITS}" --group "${GROUP}"
                        --splitting-algorithm="$SPLITTING_ALGORITHM" "${SPLIT_GRANULARITY[@]}")
    fi
    # shellcheck disable=SC2086
    timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db -o junit_duration_report=call $targets \
        "${SELECTED_SPLIT[@]}" \
        "${RETRY_ARGS[@]}" -r fEsxXR \
        --junitxml=junit-core.xml \
        $COV_ARGS \
        $PYTEST_ARGS
else
  full_targets="posthog ee/"
  full_ignores=()
  if [[ "${COMPAT}" == "true" ]]; then
      full_targets="$CLICKHOUSE_COMPAT_PYTEST_TARGETS"
  elif [[ "${POE_LEG}" == "true" ]]; then
      full_targets="./posthog/clickhouse/ ee/clickhouse/"
      full_ignores+=(--ignore=posthog/hogql_queries --ignore=posthog/hogql)
  fi
  # shellcheck disable=SC2086
  timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db -o junit_duration_report=call $full_targets \
      --ignore=posthog/temporal \
      --ignore=posthog/dags \
      --ignore=common/hogvm/python/test \
      --ignore=posthog/test/repo_invariants \
      "${full_ignores[@]}" \
      --splits ${SPLITS} --group ${GROUP} \
      --durations=1000 --durations-min=1.0 --store-durations \
      --pytest-durations=100 \
      --splitting-algorithm="$SPLITTING_ALGORITHM" \
      "${SPLIT_GRANULARITY[@]}" \
      "${RETRY_ARGS[@]}" -r fEsxXR \
      --junitxml=junit-core.xml \
      $COV_ARGS \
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
