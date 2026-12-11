set +e
unset GITHUB_TOKEN # reserved var injected by Depot CI; can't override via env: (see workflow env note)
# Depot CI injects DEPOT_TOKEN, a registry credential that only the Docker steps above use, so the tests must not inherit it.
unset DEPOT_TOKEN
# Enable retries only when the checkout includes retry diagnostics.
if grep -qF '"posthog.runner_name"' posthog/conftest.py; then
    export PYTEST_ADDOPTS="$PYTEST_ADDOPTS --force-reruns 1 --reruns-delay 1 -r fEsxXR"
fi
overall=0
non_test_failure=0
failed_legs=()
# A checkout without the matching snapshots must use legacy mode.
if [[ "$PERSON_ON_EVENTS_V2_ENABLED" == "true" ]] && ! grep -qF "marker: product-poe-default" .depot/workflows/ci-backend.yml; then
    echo "::notice::Checked-out revision predates the person-on-events default, running product tests in legacy mode"
    export PERSON_ON_EVENTS_V2_ENABLED=false
fi
# A turbo-discover.js older than the legs puts {filters, pytest_args} on the entry itself.
if { [ -z "$PRODUCT_LEGS" ] || [ "$PRODUCT_LEGS" = "null" ]; } && [ -n "$LEGACY_FILTERS" ]; then
    PRODUCT_LEGS=$(jq -cn --arg f "$LEGACY_FILTERS" --arg a "$LEGACY_PYTEST_ARGS" '[{filters: $f, pytest_args: $a}]')
    echo "The matrix entry carries no legs, so its filters run as one turbo leg"
fi
leg_count=$(jq 'length' <<< "$PRODUCT_LEGS")
# No legs means the job would pass having run no tests, and the rollup gate
# only reads this step's outcome. Fail loudly instead.
if [ -z "$leg_count" ] || [ "$leg_count" -lt 1 ]; then
    echo "::error::No test legs in this matrix entry; refusing to pass without running tests"
    exit 1
fi
deadline=$((SECONDS + ${TEST_RUN_TIMEOUT%s}))
# A workflow edit reaches an open PR before its branch merges master, so the checked-out
# turbo-discover.js can still emit turbo legs ({filters, pytest_args}, no argv). Remove this path,
# the flat-entry conversion above, "Install turbo" and the turbo rerun once open branches have merged master.
if [ "$(jq -r '.[0].argv == null' <<< "$PRODUCT_LEGS")" = "true" ]; then
    echo "::notice::The checked-out turbo-discover.js predates the pytest legs, so the product tests run through turbo. Merge master into the branch to run them with pytest."
    for ((leg_index = 0; leg_index < leg_count; leg_index++)); do
        leg_filters=$(jq -r ".[$leg_index].filters" <<< "$PRODUCT_LEGS")
        leg_args=$(jq -r ".[$leg_index].pytest_args" <<< "$PRODUCT_LEGS")
        remaining=$((deadline - SECONDS))
        if [ "$remaining" -le 0 ]; then
            echo "::error::The product tests ran longer than $TEST_RUN_TIMEOUT, so the remaining legs did not run"
            overall=124
            break
        fi
        echo "::group::turbo backend:test $leg_filters $leg_args"
        # Word splitting is intended here: both variables carry several flags.
        # shellcheck disable=SC2086
        timeout --signal=INT --kill-after=30s "${remaining}s" turbo run backend:test $leg_filters --concurrency=1 --output-logs=full --force --log-order=stream $leg_args
        exit_code=$?
        echo "::endgroup::"
        if [ $exit_code -eq 124 ] || { [ $exit_code -eq 137 ] && [ "$SECONDS" -ge "$deadline" ]; }; then
            echo "::error::The product tests ran longer than $TEST_RUN_TIMEOUT and were stopped"
            overall=124
            break
        elif [ $exit_code -ne 0 ] && [ $exit_code -ne 5 ]; then
            echo "::error::turbo backend:test $leg_filters exited $exit_code. turbo stops at the first failed package, so its report can miss packages that never ran."
            non_test_failure=1
            overall=$exit_code
        fi
    done
    if [ "$overall" -eq 124 ]; then
        echo "timed_out=true" >> "$GITHUB_OUTPUT"
    fi
    if [ "$non_test_failure" -eq 1 ]; then
        echo "non_test_failure=true" >> "$GITHUB_OUTPUT"
    fi
    exit $overall
fi
first_unrun=$leg_count
for ((leg_index = 0; leg_index < leg_count; leg_index++)); do
    label=$(jq -r ".[$leg_index].label" <<< "$PRODUCT_LEGS")
    cwd=$(jq -r ".[$leg_index].cwd" <<< "$PRODUCT_LEGS")
    # checkMatrix in turbo-discover.js refuses a leg with an empty argv, or a shard
    # without its split flags, so the discover job fails before any of these run.
    mapfile -t argv < <(jq -r ".[$leg_index].argv[]" <<< "$PRODUCT_LEGS")
    mapfile -t shard_argv < <(jq -r ".[$leg_index].shard.argv // [] | .[]" <<< "$PRODUCT_LEGS")
    remaining=$((deadline - SECONDS))
    if [ "$remaining" -le 0 ]; then
        echo "::error::The product tests ran longer than $TEST_RUN_TIMEOUT, so the remaining legs did not run"
        overall=124
        first_unrun=$leg_index
        break
    fi
    echo "::group::pytest $label"
    (cd "$cwd" && exec timeout --signal=INT --kill-after=30s "${remaining}s" pytest "${argv[@]}" "${shard_argv[@]}")
    exit_code=$?
    echo "::endgroup::"
    report="$cwd/junit-product.xml"
    if [ $exit_code -eq 124 ] || { [ $exit_code -eq 137 ] && [ "$SECONDS" -ge "$deadline" ]; }; then
        echo "::error::The product tests ran longer than $TEST_RUN_TIMEOUT and were stopped during the $label leg"
        failed_legs+=("$label: exit $exit_code, stopped at the deadline")
        overall=124
        first_unrun=$((leg_index + 1))
        break
    elif [ $exit_code -eq 5 ]; then
        # The scheduler gives no leg to a product without tests and never plans more
        # shards than a product has timed tests, so an empty leg is a fault to fix there.
        echo "::error::$label collected no tests"
        failed_legs+=("$label: exit 5, collected no tests")
        non_test_failure=1
        overall=1
    elif [ $exit_code -eq 0 ]; then
        if [ ! -f "$report" ]; then
            echo "::error::$label: pytest exited 0 without its report $report"
            failed_legs+=("$label: exit 0 without its report")
            non_test_failure=1
            overall=1
        fi
    elif [ $exit_code -ne 1 ]; then
        # Only exit 1 means that pytest ran every collected test. Any other code (2 interrupted,
        # 3 internal error, 4 usage error, a signal) can leave a partial report. The quarantine
        # rerun would clear its failed tests while the tests that never ran stay unchecked.
        echo "::error::$label: pytest exited $exit_code, so the run was interrupted or broke and its report can be incomplete."
        failed_legs+=("$label: exit $exit_code, run interrupted or broken")
        non_test_failure=1
        overall=$exit_code
    elif [ -f "$report" ] && failed_ids=$(python .github/scripts/junit_node_ids.py failed "$report") && [ -n "$failed_ids" ]; then
        failed_legs+=("$label: exit $exit_code, tests failed")
        overall=$exit_code
    else
        echo "::error::$label: pytest exited 1 and its report lists no failed test. A setup failure or a crash is the likely cause."
        failed_legs+=("$label: exit $exit_code, no failed test in its report")
        non_test_failure=1
        overall=$exit_code
    fi
done
if [ "${#failed_legs[@]}" -gt 0 ]; then
    echo "Failed legs:"
    printf '  %s\n' "${failed_legs[@]}"
fi
if [ "$overall" -eq 124 ]; then
    echo "timed_out=true" >> "$GITHUB_OUTPUT"
    if [ "$first_unrun" -lt "$leg_count" ]; then
        echo "Legs that did not run:"
        jq -r ".[$first_unrun:][] | \"  \(.label)\"" <<< "$PRODUCT_LEGS"
    fi
fi
if [ "$non_test_failure" -eq 1 ]; then
    echo "non_test_failure=true" >> "$GITHUB_OUTPUT"
fi
set -e
exit $overall
