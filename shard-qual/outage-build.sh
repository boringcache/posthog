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
local-nvme = true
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
EOF
}

if [[ -n "${FALLBACK_SUBNET:-}" && "$FALLBACK_SUBNET" != "$SUBNET" ]]; then
  add_remote aws "$SUBNET" aws-second-zone
  add_remote aws-second-zone "$FALLBACK_SUBNET"
else
  add_remote aws "$SUBNET"
fi

ref="$IMAGE:outage-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT-$ARCH"
boringcache docker --verbose --remote aws --write -- \
  docker buildx build --platform "linux/$ARCH" --build-arg "COMMIT_HASH=$SOURCE_REVISION" \
    --tag "$ref" --push --progress plain "$GITHUB_WORKSPACE/posthog-source"
