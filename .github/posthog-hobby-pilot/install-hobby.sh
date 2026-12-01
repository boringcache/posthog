#!/bin/sh
set -eu
umask 022

revision=${1:?Missing PostHog revision}
expected_digest=${2:?Missing image digest}
source_dir=$PWD
install_dir=/hobby
export DEBIAN_FRONTEND=noninteractive

# shellcheck source=bootstrap-docker.sh
. "$source_dir/bootstrap-docker.sh"

phase smoke-tools
sh "$source_dir/prepare-smoke.sh"

phase source-and-installer
sh "$source_dir/prepare-installer.sh"
mkdir -p "$install_dir/posthog"
git -C "$install_dir/posthog" init -q
git -C "$install_dir/posthog" remote add origin https://github.com/PostHog/posthog.git
git -C "$install_dir/posthog" fetch --quiet --depth 1 origin "$revision"
git -C "$install_dir/posthog" checkout --quiet --detach FETCH_HEAD
test "$(git -C "$install_dir/posthog" rev-parse HEAD)" = "$revision"
git -C "$install_dir/posthog" config remote.origin.fetch "+$revision:refs/remotes/origin/hobby-replay"
install -m 0755 "$source_dir/.cache/hobby-installer/hobby-installer" "$install_dir/hobby-installer"

phase install
cd "$install_dir"
export TLS_BLOCK="local_certs"
export POSTHOG_NODE_TAG=latest
./hobby-installer --ci --domain localhost --version "$revision" &
installer_pid=$!
(
    while kill -0 "$installer_pid" 2>/dev/null; do
        sleep 20
        kill -0 "$installer_pid" 2>/dev/null || break
        phase install-progress
        for compose_log in /tmp/hobby-compose-pull.log /tmp/hobby-compose-up.log; do
            if [ -s "$compose_log" ]; then
                tail -n 1 "$compose_log" | cut -c1-1200
            fi
        done
    done
) &
progress_pid=$!
status=0
wait "$installer_pid" || status=$?
kill "$progress_pid" 2>/dev/null || true
wait "$progress_pid" 2>/dev/null || true
if [ "$status" -ne 0 ]; then
    exit "$status"
fi
image_digests=$(docker image inspect "posthog/posthog:$revision" --format '{{join .RepoDigests " "}}')
printf '%s\n' "$image_digests"
case " $image_digests " in
    *" posthog/posthog@$expected_digest "*) ;;
    *) printf 'Published image digest did not match the benchmark pin.\n' >&2; exit 2 ;;
esac
docker image inspect ghcr.io/posthog/posthog-node:latest --format '{{join .RepoDigests " "}}'

phase readiness-and-smoke
uv run --script "$source_dir/smoke-local.py" "$install_dir/posthog/bin/hobby-ci.py"
phase complete
