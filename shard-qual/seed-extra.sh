#!/usr/bin/env bash
set -euo pipefail
entry=$1
install_temporal_binary() (
  set -euo pipefail
  local archive_url=$1 member=$2 name=$3 digest archive actual
  digest=$(awk -v name="$name" 'length($1) == 64 && $1 ~ /^[0-9a-f]+$/ && $2 == name {print $1}' \
    .depot/actions/temporal-test-servers/action.yml)
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || { echo "Missing upstream checksum for $name" >&2; exit 1; }
  archive=$(mktemp) || exit 1
  trap 'rm -f "$archive"' EXIT
  curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --max-time 120 -o "$archive" "$archive_url" || exit 1
  tar -xOzf "$archive" "$member" > "$CACHE_DIR/$name" || exit 1
  actual=$(sha256sum "$CACHE_DIR/$name" | awk '{print $1}') || exit 1
  [[ "$actual" == "$digest" ]] || { echo "Checksum mismatch for $name" >&2; exit 1; }
  echo "Verified $name"
  chmod 0755 "$CACHE_DIR/$name"
)
install_temporal_binaries() {
  local sdk_version
  sdk_version=$(awk '/^name = "temporalio"$/ {getline; gsub(/"/, "", $3); print $3; exit}' uv.lock)
  mkdir -p "$CACHE_DIR"
  install_temporal_binary \
    "https://github.com/temporalio/cli/releases/download/v1.10.1/temporal_cli_1.10.1_linux_amd64.tar.gz" \
    temporal "temporal-sdk-python-$sdk_version" || return 1
  install_temporal_binary \
    "https://github.com/temporalio/sdk-java/releases/download/v1.41.1/temporal-test-server_1.41.1_linux_amd64.tar.gz" \
    temporal-test-server_1.41.1_linux_amd64/temporal-test-server "temporal-test-server-sdk-python-$sdk_version"
}
case "$entry" in
  node) exec bash shard-qual/pilot-node.sh ;;
  temporal) CACHE_DIR="$PWD/profile-state/temporal"; install_temporal_binaries; exit ;;
  timings)
    mkdir -p profile-state/timings
    cp "$RUNNER_TEMP"/durations/.test_durations* profile-state/timings/
    exit 0
    ;;
  tokenizer) requirement=tiktoken==0.12.0 ;;
  duckdb) requirement=duckdb==1.5.2 ;;
  *) exit 2 ;;
esac
python3 -m venv "$RUNNER_TEMP/seed-$entry"
"$RUNNER_TEMP/seed-$entry/bin/pip" install --disable-pip-version-check "$requirement"
"$RUNNER_TEMP/seed-$entry/bin/python" shard-qual/prepared-assets.py "$entry"
