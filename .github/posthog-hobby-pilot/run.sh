#!/usr/bin/env bash
set -euo pipefail

pilot="$GITHUB_WORKSPACE/.github/posthog-hobby-pilot"
mkdir -p "$RUNNER_TEMP/posthog-hobby"
cd "$RUNNER_TEMP/posthog-hobby"
cp "$pilot"/{bootstrap-docker.sh,prepare-installer.sh,prepare-smoke.sh,smoke-local.py,install-hobby.sh} .
worker_binary=$(command -v boringcache)

cat > .boringcache.toml <<EOF
workspace = "$BC_WORKSPACE"

[entries.hobby-installer]
tag = "posthog-hobby-installer-20261127"
path = ".cache/hobby-installer"

[profiles.hobby]
entries = ["hobby-installer"]
command = ["sh", "install-hobby.sh"]

[remotes.aws]
provider = "aws"
region = "us-east-1"
image = "ami-08b275ac6cc5dbefb"
instance-type = "m8i.2xlarge"
subnet-id = "$SUBNET"
security-group-ids = ["$SECURITY_GROUP"]
user = "ubuntu"
disk-gb = 100
fallback = "fail"

[remotes.aws.tags]
"boringcache:purpose" = "posthog-github-pilot"

[remotes.aws.worker]
binary = "$worker_binary"
timeout-seconds = 5400
EOF

git init --quiet
git add .boringcache.toml ./*.sh smoke-local.py
if [[ "${1:-}" == seed ]]; then
  boringcache run --remote aws --profile hobby --tracked-only --no-git --write --fail-on-cache-error -- sh prepare-installer.sh
else
  revision=${1:?Missing PostHog revision}
  digest=${2:?Missing image digest}
  start=$SECONDS
  boringcache run --remote aws --profile hobby --tracked-only --no-git --read-only \
    --fail-on-cache-error --fail-on-cache-miss -- sh install-hobby.sh "$revision" "$digest"
  printf -- '- PostHog %s finished on m8i.2xlarge in %ss.\n' "$revision" "$((SECONDS - start))" >> "$GITHUB_STEP_SUMMARY"
fi
