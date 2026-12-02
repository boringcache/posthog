#!/usr/bin/env bash
set -euo pipefail

pilot="$GITHUB_WORKSPACE/.github/posthog-docker-pilot"
cd "$RUNNER_TEMP/posthog-build"

add_remote() {
  local name="$1"
  local subnet_id="$2"
  local fallback="${3:-}"

  cat >> .boringcache.toml <<EOF

[remotes.$name]
provider = "aws"
region = "us-east-1"
image = "$AMI"
instance-type = "$INSTANCE_TYPE"
subnet-id = "$subnet_id"
security-group-ids = ["$SECURITY_GROUP"]
user = "ubuntu"
disk-gb = 40
market = "on-demand"
fallback = "fail"
bootstrap = "$pilot/aws-instance-store.sh"
EOF
  if [[ -n "$fallback" ]]; then
    printf 'fallback-remotes = ["%s"]\n' "$fallback" >> .boringcache.toml
  fi
  cat >> .boringcache.toml <<EOF

[remotes.$name.tags]
"boringcache:purpose" = "posthog-github-pilot"
"boringcache:pilot-job" = "$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$ARCH-$VCPUS"

[remotes.$name.worker]
timeout-seconds = 5400
storage-path = "/mnt/boringcache"
storage-mount-required = true
EOF
}

if [[ -n "${FALLBACK_SUBNET:-}" && "$FALLBACK_SUBNET" != "$SUBNET" ]]; then
  add_remote aws "$SUBNET" aws-second-zone
  add_remote aws-second-zone "$FALLBACK_SUBNET"
else
  add_remote aws "$SUBNET"
fi

ref="$IMAGE:$SOURCE_REVISION-${VCPUS}c-$ARCH"
export POSTHOG_PILOT_AWS_CLI
POSTHOG_PILOT_AWS_CLI=$(command -v aws)
export POSTHOG_PILOT_AWS_TIMELINE="$RUNNER_TEMP/posthog-build/aws-timeline.tsv"
aws_bin="$RUNNER_TEMP/posthog-build/aws-bin"
mkdir -p "$aws_bin"
ln -sf "$pilot/aws-timeline.sh" "$aws_bin/aws"
trap 'if [[ -s "$POSTHOG_PILOT_AWS_TIMELINE" ]]; then cat "$POSTHOG_PILOT_AWS_TIMELINE"; fi' EXIT

if [[ ${POSTHOG_PILOT_FALLBACK_PROBE:-false} == true ]]; then
  [[ -n "${FALLBACK_SUBNET:-}" && "$FALLBACK_SUBNET" != "$SUBNET" ]]
  export POSTHOG_PILOT_REJECT_SUBNET="$SUBNET"
fi

PATH="$aws_bin:$PATH" \
boringcache docker --verbose --remote aws --write -- \
  docker buildx build --platform "linux/$ARCH" --build-arg "COMMIT_HASH=$SOURCE_REVISION" \
    --tag "$ref" --push --progress plain "$GITHUB_WORKSPACE/posthog-source"

if [[ ${POSTHOG_PILOT_FALLBACK_PROBE:-false} == true && ! -f "$POSTHOG_PILOT_AWS_TIMELINE.rejected" ]]; then
  echo 'The primary allocation rejection did not run.' >&2
  exit 1
fi
