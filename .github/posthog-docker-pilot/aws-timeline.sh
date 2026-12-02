#!/usr/bin/env bash
set -euo pipefail

aws_cli="${POSTHOG_PILOT_AWS_CLI:?}"
timeline="${POSTHOG_PILOT_AWS_TIMELINE:?}"

record() {
  printf '%s\t%s\t%s\n' "$(date -u +%FT%T.%NZ)" "$1" "${2:-}" >> "$timeline"
}

[[ ${1:-} == ec2 ]] || exec "$aws_cli" "$@"
case "${2:-}" in
  run-instances)
    record run-instances-start
    request="${!#}"
    if [[ -n "${POSTHOG_PILOT_REJECT_SUBNET:-}" && "$request" == file://* && ! -e "$timeline.rejected" ]] &&
      jq -e --arg subnet "$POSTHOG_PILOT_REJECT_SUBNET" '
        (.SubnetId // .NetworkInterfaces[0].SubnetId) == $subnet and
        any(.TagSpecifications[]?.Tags[]?; .Key == "boringcache:purpose" and .Value == "posthog-github-pilot")
      ' "${request#file://}" > /dev/null; then
      touch "$timeline.rejected"
      record run-instances-probe-rejected
      echo 'An error occurred (InsufficientInstanceCapacity) when calling the RunInstances operation: pilot test rejection.' >&2
      exit 254
    fi
    if output=$("$aws_cli" "$@"); then
      record run-instances-accepted "$(jq -r '.Instances[0].InstanceId // empty' <<< "$output")"
      printf '%s\n' "$output"
    else
      status=$?
      record run-instances-failed "$status"
      exit "$status"
    fi
    ;;
  describe-instances)
    [[ ! -e "$timeline.running" ]] || exec "$aws_cli" "$@"
    output=$("$aws_cli" "$@")
    instance=$(jq -r '[.Reservations[]?.Instances[]? | select(.State.Name == "running") | .InstanceId][0] // empty' <<< "$output")
    if [[ -n "$instance" ]]; then
      touch "$timeline.running"
      record running-observed "$instance"
    fi
    printf '%s\n' "$output"
    ;;
  modify-instance-metadata-options)
    # The AWS provider disables metadata after its SSH readiness probe succeeds.
    record ssh-ready-observed
    exec "$aws_cli" "$@"
    ;;
  *)
    exec "$aws_cli" "$@"
    ;;
esac
