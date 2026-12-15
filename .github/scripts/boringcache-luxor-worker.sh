#!/usr/bin/env bash
set -euo pipefail

MODE="${1:?usage: boringcache-luxor-worker.sh <prepare|django-core|django-json|django-legacy|django-temporal|product-tests|repo-checks|check-migrations|check-openapi-types>}"

PYTHON_VERSION="3.14.10"
UV_VERSION="0.13.10"
SQLX_VERSION="0.8.0"
RUST_TOOLCHAIN="1.91.1"
GO_VERSION="1.27.3"
GO_SHA256="65efbc80fdc1fa2cd2631cad5b481777a68e8725f34e89f50fc6ac714e379b40"

WORKER_STARTED=$SECONDS
LAUNCH_DIR="$PWD"
USING_CACHED_REPO=false
if [[ -d "$LAUNCH_DIR/repo" ]]; then
  USING_CACHED_REPO=true
  mkdir -p "$LAUNCH_DIR/repo/.cache" "$LAUNCH_DIR/state"
  if [[ -d "$LAUNCH_DIR/state/venv" ]]; then
    rm -rf "$LAUNCH_DIR/repo/.venv"
    mv "$LAUNCH_DIR/state/venv" "$LAUNCH_DIR/repo/.venv"
  fi
  for d in tools schema temporal timings; do
    if [[ -d "$LAUNCH_DIR/state/$d" ]]; then
      rm -rf "$LAUNCH_DIR/repo/.cache/$d"
      mv "$LAUNCH_DIR/state/$d" "$LAUNCH_DIR/repo/.cache/$d"
    fi
  done
  cd "$LAUNCH_DIR/repo"
fi

OUT="$LAUNCH_DIR/test-results"
mkdir -p "$OUT" "$PWD/.cache/tmp"
export RUNNER_TEMP="$PWD/.cache/tmp"
export GITHUB_WORKSPACE="$PWD"
export GITHUB_OUTPUT="$OUT/outputs"
export GITHUB_ENV="$OUT/env"
export GITHUB_STEP_SUMMARY="$OUT/step-summary.md"
export RUNTIME_TEST_MAP_DIR="$OUT/runtime-test-map"
mkdir -p "$RUNTIME_TEST_MAP_DIR"
: > "$GITHUB_OUTPUT"
: > "$GITHUB_ENV"

ROOT=()
if (( EUID != 0 )); then
  ROOT=(sudo)
fi

DOCKERD_PID=""
cleanup() {
  cp -f "${RUNNER_TEMP:-/nonexistent}/compose-launch.log" "$OUT/compose-launch.log" 2>/dev/null || true
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker compose -p "${COMPOSE_PROJECT_NAME:-posthog}" down -v --remove-orphans >/dev/null 2>&1 || true
  fi
  if [[ -n "$DOCKERD_PID" ]]; then
    kill "$DOCKERD_PID" 2>/dev/null || true
  fi
  if [[ "$MODE" == "prepare" && "$USING_CACHED_REPO" == "true" ]]; then
    if [[ -d "/opt/uv-python" && ! -L "/opt/uv-python" ]]; then
      rm -rf "$LAUNCH_DIR/repo/.cache/tools/uv-python"
      mv /opt/uv-python "$LAUNCH_DIR/repo/.cache/tools/uv-python"
    fi
    mkdir -p "$LAUNCH_DIR/state"
    if [[ -d "$LAUNCH_DIR/repo/.venv" ]]; then
      rm -rf "$LAUNCH_DIR/state/venv"
      mv "$LAUNCH_DIR/repo/.venv" "$LAUNCH_DIR/state/venv"
    fi
    for d in tools schema temporal; do
      if [[ -d "$LAUNCH_DIR/repo/.cache/$d" ]]; then
        rm -rf "$LAUNCH_DIR/state/$d"
        mv "$LAUNCH_DIR/repo/.cache/$d" "$LAUNCH_DIR/state/$d"
      fi
    done
  fi
}
trap cleanup EXIT

install_host_packages() {
  local need_docker="${1:-true}"
  local cache_debs="${2:-false}"
  export DEBIAN_FRONTEND=noninteractive
  local apt_opts=(-o Acquire::ForceIPv4=true -o Acquire::http::Timeout=15)
  local pkgs=(
    libxml2-dev libxmlsec1-dev libxmlsec1-openssl pkg-config build-essential
    curl ca-certificates brotli libgomp1 libegl1 libdbus-1-3
    libxkbcommon-x11-0 libxcb-icccm4 libxcb-image0 libxcb-keysyms1
    libxcb-randr0 libxcb-render-util0 libxcb-xinerama0 libxcb-xinput0
    libxcb-xfixes0 x11-utils libxcb-cursor0 libopengl0 jq
  )
  local host_docker=false
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    host_docker=true
  elif [[ "$need_docker" == "true" ]]; then
    pkgs+=(docker.io docker-compose-v2)
  fi
  # Only the sandbox image matches the cached package versions.
  if [[ "$USING_CACHED_REPO" == "true" && "$cache_debs" != "true" ]] && compgen -G ".cache/tools/apt-debs/*.deb" >/dev/null 2>&1; then
    local t0=$SECONDS debs=() deb
    for deb in .cache/tools/apt-debs/*.deb; do
      if [[ "$host_docker" == "true" ]] && [[ "${deb##*/}" =~ ^(docker\.io|docker-compose-v2|containerd|runc)_ ]]; then
        continue
      fi
      debs+=("$deb")
    done
    if "${ROOT[@]}" dpkg -i "${debs[@]}" >/tmp/apt-install.log 2>&1; then
      echo "worker: installed cached apt packages in $((SECONDS - t0))s"
      return 0
    fi
    echo "worker: cached dpkg install fell back to apt-get" >&2
  fi
  "${ROOT[@]}" apt-get "${apt_opts[@]}" update -qq
  if [[ "$cache_debs" == "true" ]]; then
    mkdir -p "$PWD/.cache/tools/apt-debs"
    "${ROOT[@]}" apt-get "${apt_opts[@]}" -o "Dir::Cache::archives=$PWD/.cache/tools/apt-debs" \
      install -y -qq --download-only --no-install-recommends "${pkgs[@]}" >/tmp/apt-download.log 2>&1 || {
      tail -40 /tmp/apt-download.log >&2
      exit 1
    }
    "${ROOT[@]}" rm -rf "$PWD/.cache/tools/apt-debs/partial" "$PWD/.cache/tools/apt-debs/lock"
    "${ROOT[@]}" chown -R "$(id -u):$(id -g)" "$PWD/.cache/tools/apt-debs" 2>/dev/null || true
    "${ROOT[@]}" dpkg -i "$PWD/.cache/tools/apt-debs"/*.deb >/tmp/apt-install.log 2>&1 && return 0
  fi
  "${ROOT[@]}" apt-get "${apt_opts[@]}" install -y -qq --no-install-recommends "${pkgs[@]}" >/tmp/apt-install.log 2>&1 || {
    tail -40 /tmp/apt-install.log >&2
    exit 1
  }
}

raise_open_file_limit() {
  # Work around CLI v1.53.1 default 1024 soft RLIMIT_NOFILE after apt-get completes;
  # matches GitHub Actions and post-1.53.1 Linux remote worker defaults (65,536).
  ulimit -n 65536 2>/dev/null || ulimit -Sn 65536 2>/dev/null || true
  printf 'worker: shard=%s/%s cpus=%s mem=%sMiB nofile_soft=%s nofile_hard=%s\n' \
    "${BORINGCACHE_SHARD_NUMBER:-1}" "${BORINGCACHE_SHARD_COUNT:-1}" \
    "$(nproc)" "$(free -m | awk '/^Mem:/{print $2}')" \
    "$(ulimit -Sn)" "$(ulimit -Hn)"
}

mark() {
  echo "worker: +$((SECONDS - WORKER_STARTED))s $*"
}

probe_host() {
  local model t0 t1 sha_ms fsync_ms probe=/var/lib/docker/.boringcache-fsync-probe
  model=$(awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo)
  t0=${EPOCHREALTIME/[.,]/}
  head -c 268435456 /dev/zero | sha256sum >/dev/null
  t1=${EPOCHREALTIME/[.,]/}
  sha_ms=$(( (t1 - t0) / 1000 ))
  t0=${EPOCHREALTIME/[.,]/}
  "${ROOT[@]}" dd if=/dev/zero of="$probe" bs=8k count=200 oflag=dsync status=none
  t1=${EPOCHREALTIME/[.,]/}
  "${ROOT[@]}" rm -f "$probe"
  fsync_ms=$(( (t1 - t0) / 200 ))
  printf 'worker: host cpu="%s" sha256_256MiB=%sms fsync_8KiB=%sus docker_disk="%s"\n' \
    "$model" "$sha_ms" "$fsync_ms" "$(df -h /var/lib/docker | awk 'NR==2 {print $1 " " $2}')"
}

cpu_since() {
  awk -v before="$1" 'NR == 1 {
    split(before, b, " ")
    for (i = 2; i <= 9; i++) { total += $i - b[i] }
    printf "worker: pytest cpu user=%.0f%% system=%.0f%% iowait=%.0f%% steal=%.0f%% idle=%.0f%%\n",
      100 * ($2 - b[2] + $3 - b[3]) / total, 100 * ($4 - b[4]) / total,
      100 * ($6 - b[6]) / total, 100 * ($9 - b[9]) / total, 100 * ($5 - b[5]) / total
  }' /proc/stat
}

start_docker() {
  if ! docker info >/dev/null 2>&1; then
    "${ROOT[@]}" rm -f /var/run/docker.pid /var/run/docker.sock
    nohup "${ROOT[@]}" dockerd --exec-opt native.cgroupdriver=cgroupfs </dev/null >/tmp/dockerd.log 2>&1 &
    DOCKERD_PID=$!
    for _ in $(seq 1 30); do
      docker info >/dev/null 2>&1 && break
      sleep 1
    done
  fi
  if ! docker info >/dev/null 2>&1; then
    echo "worker: Docker daemon failed to start" >&2
    tail -40 /tmp/dockerd.log >&2 || true
    exit 1
  fi
  docker info --format 'worker: Docker driver={{.Driver}} cgroup={{.CgroupDriver}} server={{.ServerVersion}}'
  docker compose version
}

pull_registry_images() {
  bash .github/scripts/boringcache-compose-images.sh pull "$@" || true
}

COMPOSE_STARTER_PID=""
start_compose_stack() {
  (
    pull_registry_images
    bin/ci-wait-for-docker launch --background --down-all-profiles
  ) </dev/null >"$RUNNER_TEMP/compose-launch.log" 2>&1 &
  COMPOSE_STARTER_PID=$!
}

await_compose_start() {
  local t0=$SECONDS rc=0
  wait "$COMPOSE_STARTER_PID" || rc=$?
  grep '^registry: ' "$RUNNER_TEMP/compose-launch.log" || true
  echo "worker: waited $((SECONDS - t0))s for registry pulls and Compose launch to start"
  if (( rc != 0 )); then
    tail -80 "$RUNNER_TEMP/compose-launch.log" >&2
    exit "$rc"
  fi
}

ensure_uv_and_python() {
  export PATH="$PWD/.cache/tools/bin:$PWD/.cache/tools/node/bin:$PWD/.cache/tools/go/bin:$HOME/.local/bin:$PATH"
  if ! command -v uv >/dev/null 2>&1 || [[ "$(uv --version | awk '{print $2}')" != "$UV_VERSION" ]]; then
    curl -LsSf "https://astral.sh/uv/$UV_VERSION/install.sh" \
      | env UV_NO_MODIFY_PATH=1 UV_INSTALL_DIR="$PWD/.cache/tools/bin" sh >/dev/null
  fi
  export UV_PYTHON_INSTALL_DIR="/opt/uv-python"
  export UV_PROJECT_ENVIRONMENT="$PWD/.venv"
  export UV_HTTP_TIMEOUT=120
  if [[ -d "$PWD/.cache/tools/uv-python" ]]; then
    "${ROOT[@]}" rm -rf "$UV_PYTHON_INSTALL_DIR"
    "${ROOT[@]}" mv "$PWD/.cache/tools/uv-python" "$UV_PYTHON_INSTALL_DIR"
  elif [[ ! -w "$UV_PYTHON_INSTALL_DIR" ]]; then
    "${ROOT[@]}" install -d -o "$(id -u)" -g "$(id -g)" "$UV_PYTHON_INSTALL_DIR"
  fi
  uv python install "$PYTHON_VERSION" >/dev/null 2>&1
  export PATH="$PWD/.venv/bin:$PATH"
  export pythonLocation="$UV_PROJECT_ENVIRONMENT"
  mkdir -p "$RUNNER_TEMP/bin"
  printf '%s\n' '#!/bin/sh' 'exec python -m pytest "$@"' > "$RUNNER_TEMP/bin/pytest"
  chmod +x "$RUNNER_TEMP/bin/pytest"
  export PATH="$RUNNER_TEMP/bin:$PATH"
}

export_posthog_env() {
  export CI=true
  export GITHUB_ACTIONS=true
  export COMPOSE_PROJECT_NAME=posthog
  export COMPOSE_PROFILES=temporal,azure
  local compose_file=docker-compose.dev.yml
  if [[ "$USING_CACHED_REPO" == "false" ]]; then
    # Docker on the runner expands host-gateway to an invalid address.
    local host_ip
    host_ip=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}' 2>/dev/null || true)
    if [[ ! "$host_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      host_ip=$(ip -o -4 address show scope global | awk 'NR == 1 {split($4, a, "/"); print a[1]}')
    fi
    [[ "$host_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "worker: no host IPv4 address for Compose" >&2; return 1; }
    compose_file=docker-compose.runner.yml
    sed "s/:host-gateway'/:$host_ip'/g" docker-compose.dev.yml > "$compose_file"
  fi
  export COMPOSE_FILE="$compose_file:docker-compose.profiles.yml"
  export WAIT_FOR_DOCKER_REGISTRY_MIRROR="mirror.gcr.io"
  export WAIT_FOR_DOCKER_LAUNCH_RETRY_DELAY=5
  export TEMPORAL_VERSION_CHECK_DISABLED=1
  export SECRET_KEY="6b01eee4f945ca25045b5aab440b953461faf08693a9abbf1166dc7c6b9772da"
  export DATABASE_URL="postgres://posthog:posthog@localhost:5432/posthog"
  export REDIS_URL="redis://localhost"
  export CLICKHOUSE_HOST="localhost"
  export CLICKHOUSE_SECURE="False"
  export CLICKHOUSE_VERIFY="False"
  export CLICKHOUSE_TEST_CLUSTER_HOST="localhost"
  export CLICKHOUSE_TEST_CLUSTER_DATABASE="posthog_test"
  export CLICKHOUSE_TEST_CLUSTER_USER="autoresearch"
  export CLICKHOUSE_TEST_CLUSTER_PASSWORD="autoresearchpass"
  export CLICKHOUSE_TEST_CLUSTER_SECURE="False"
  export CLICKHOUSE_TEST_CLUSTER_VERIFY="False"
  export OBJECT_STORAGE_ENABLED="True"
  export OBJECT_STORAGE_ENDPOINT="http://localhost:19000"
  export OBJECT_STORAGE_ACCESS_KEY_ID="object_storage_root_user"
  export OBJECT_STORAGE_SECRET_ACCESS_KEY="object_storage_root_password"
  export TEST=1
  export POSTHOG_PYTEST_HARD_EXIT=0
  export IS_MASTER=true
  export OTEL_SERVICE_NAME=""
  export GLIBC_TUNABLES="glibc.pthread.stack_cache_size=0x100000000"
  export DISPLAY=":99.0"
  export PYTHONPATH="$PWD"
  export PYTEST_PLUGINS="tools.runtime_test_map_plugin"
  export TEST_RUN_TIMEOUT="1020s"
  export AWS_S3_ALLOW_UNSAFE_RENAME=true
  export BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=0
  export PERSON_ON_EVENTS_V2_ENABLED=true
  export CLICKHOUSE_HOGQL_USE_NEW_EVENTS_SCHEMA=false
  export OIDC_RSA_PRIVATE_KEY
  OIDC_RSA_PRIVATE_KEY=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 2>/dev/null)
  export SANDBOX_JWT_PRIVATE_KEY="$OIDC_RSA_PRIVATE_KEY"
  export TURBO_TELEMETRY_DISABLED=1
  export NEXT_TELEMETRY_DISABLED=1
}

add_service_hosts() {
  cp posthog/user_scripts/latest_user_defined_function.xml docker/clickhouse/user_defined_function.xml
  if ! grep -q ' clickhouse-coordinator ' /etc/hosts; then
    printf '%s\n' '127.0.0.1 db redis7 kafka clickhouse clickhouse-coordinator objectstorage seaweedfs temporal' \
      | "${ROOT[@]}" tee -a /etc/hosts >/dev/null
  fi
}

setup_needed_files() {
  mkdir -p frontend/dist share
  touch frontend/dist/index.html frontend/dist/layout.html frontend/dist/exporter.html
  if [[ -s ".cache/tools/share/GeoLite2-City.mmdb" && -s ".cache/tools/share/GeoLite2-City.json" ]]; then
    cp -a .cache/tools/share/GeoLite2-City.* share/
  fi
  ./bin/download-mmdb
}

link_temporal_servers() {
  local sdk_version
  sdk_version=$(awk '/^name = "temporalio"$/ {getline; gsub(/"/, "", $3); print $3; exit}' uv.lock)
  for bin in "temporal-sdk-python-$sdk_version" "temporal-test-server-sdk-python-$sdk_version"; do
    if [[ -x ".cache/temporal/$bin" ]]; then
      ln -sf "$PWD/.cache/temporal/$bin" "/tmp/$bin"
    fi
  done
}

prime_test_db() {
  if [[ -s ".cache/schema/schema-latest.sql.gz" ]]; then
    mkdir -p .postgres-backups
    cp ".cache/schema/schema-latest.sql.gz" ".postgres-backups/schema-latest.sql.gz"
    if ./bin/hogli db:restore-test-db; then
      return 0
    fi
    echo "worker: cached schema restore failed, falling back to migrate" >&2
  fi
  docker compose -p posthog -f docker-compose.dev.yml exec -T db psql -U posthog postgres \
    -c "DROP DATABASE IF EXISTS test_posthog;" -c "CREATE DATABASE test_posthog;" || true
  python manage.py migrate
}

prepare_cache() {
  install_host_packages true true
  raise_open_file_limit
  start_docker
  mkdir -p "$PWD/.cache/tools/uv-python"
  ensure_uv_and_python
  export_posthog_env

  mkdir -p .cache/tools/bin .cache/tools/share .cache/schema .cache/temporal

  uv sync --frozen --dev --python "$PYTHON_VERSION"

  if [[ ! -s ".cache/tools/share/GeoLite2-City.mmdb" || ! -s ".cache/tools/share/GeoLite2-City.json" ]]; then
    ./bin/download-mmdb
    cp -a share/GeoLite2-City.* .cache/tools/share/
  fi

  if [[ ! -x ".cache/tools/bin/sqlx" ]]; then
    if ! command -v rustup >/dev/null 2>&1; then
      curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain none >/dev/null
      . "$HOME/.cargo/env"
    fi
    rustup toolchain install "$RUST_TOOLCHAIN" --profile minimal >/dev/null
    cargo "+$RUST_TOOLCHAIN" install sqlx-cli --version "$SQLX_VERSION" \
      --features postgres --no-default-features --locked --root "$PWD/.cache/tools"
  fi

  if [[ ! -x ".cache/tools/go/bin/go" ]]; then
    curl -fsSL -o /tmp/go.tar.gz "https://go.dev/dl/go${GO_VERSION}.linux-amd64.tar.gz"
    echo "${GO_SHA256}  /tmp/go.tar.gz" | sha256sum -c - >/dev/null
    rm -rf .cache/tools/go
    tar -C .cache/tools -xzf /tmp/go.tar.gz
    rm -f /tmp/go.tar.gz
  fi

  local node_ver
  node_ver=$(tr -d '[:space:]' < .nvmrc)
  if [[ ! -x ".cache/tools/node/bin/node" ]] || [[ "$(.cache/tools/node/bin/node -v)" != "$node_ver" ]]; then
    curl -fsSL -o /tmp/node.tar.xz "https://nodejs.org/dist/${node_ver}/node-${node_ver}-linux-x64.tar.xz"
    rm -rf .cache/tools/node
    mkdir -p .cache/tools/node
    tar -C .cache/tools/node --strip-components=1 -xJf /tmp/node.tar.xz
    rm -f /tmp/node.tar.xz
  fi
  local pkg_mgr
  pkg_mgr=$(jq -er '.packageManager' package.json)
  if ! command -v pnpm >/dev/null 2>&1 || [[ "pnpm@$(pnpm --version)" != "$pkg_mgr" ]]; then
    npm install --global --prefix "$PWD/.cache/tools/node" --no-fund --no-audit "$pkg_mgr" >/dev/null
  fi

  local sdk_version
  sdk_version=$(awk '/^name = "temporalio"$/ {getline; gsub(/"/, "", $3); print $3; exit}' uv.lock)
  download_temporal() {
    local url=$1 member=$2 name=$3 digest tmp actual
    [[ -x ".cache/temporal/$name" ]] && return 0
    digest=$(awk -v n="$name" 'length($1)==64 && $1 ~ /^[0-9a-f]+$/ && $2==n {print $1}' .depot/actions/temporal-test-servers/action.yml)
    tmp=$(mktemp)
    curl --proto '=https' --proto-redir '=https' -fsSL --retry 3 --max-time 120 -o "$tmp" "$url"
    tar -xOzf "$tmp" "$member" > ".cache/temporal/$name"
    rm -f "$tmp"
    actual=$(sha256sum ".cache/temporal/$name" | awk '{print $1}')
    [[ "$actual" == "$digest" ]] || { echo "Checksum mismatch for $name" >&2; exit 1; }
    chmod 0755 ".cache/temporal/$name"
  }
  download_temporal "https://github.com/temporalio/cli/releases/download/v1.10.1/temporal_cli_1.10.1_linux_amd64.tar.gz" \
    temporal "temporal-sdk-python-$sdk_version"
  download_temporal "https://github.com/temporalio/sdk-java/releases/download/v1.41.1/temporal-test-server_1.41.1_linux_amd64.tar.gz" \
    "temporal-test-server_1.41.1_linux_amd64/temporal-test-server" "temporal-test-server-sdk-python-$sdk_version"

  export CLICKHOUSE_SERVER_IMAGE="${CLICKHOUSE_SERVER_IMAGE:-$(jq -er .oldest_supported .github/clickhouse-versions.json)}"
  add_service_hosts

  if [[ ! -s ".cache/schema/schema-latest.sql.gz" ]]; then
    pull_registry_images db redis7 clickhouse
    bin/ci-wait-for-docker launch --down db redis7 clickhouse
    bin/ci-wait-for-docker wait --only db redis7 clickhouse
    python manage.py migrate
    (docker compose -p posthog -f docker-compose.dev.yml exec -T db pg_dump --schema-only --clean --if-exists -U posthog posthog && \
     docker compose -p posthog -f docker-compose.dev.yml exec -T db pg_dump --data-only --table=django_migrations -U posthog posthog) \
      | gzip > .cache/schema/schema-latest.sql.gz
    gunzip -t .cache/schema/schema-latest.sql.gz
  fi

  sha256sum uv.lock .cache/schema/schema-latest.sql.gz .cache/tools/bin/sqlx | tee "$OUT/prepare-sha256.txt"
}

run_django_suite() {
  local suite=$1
  install_host_packages true
  raise_open_file_limit
  mark "host packages ready"
  start_docker
  probe_host || true
  mark "Docker ready"
  ensure_uv_and_python
  export_posthog_env

  export CLICKHOUSE_SERVER_IMAGE="${CLICKHOUSE_SERVER_IMAGE:-$(jq -er .oldest_supported .github/clickhouse-versions.json)}"
  "${ROOT[@]}" install -m 0755 .github/scripts/signal-fanout /usr/local/bin/signal-fanout
  add_service_hosts
  start_compose_stack
  mark "Compose start requested"

  uv sync --frozen --dev --python "$PYTHON_VERSION"
  if [[ "$suite" == "django-json" && -f products/canvas/packages/canvas_builder/package.json ]]; then
    npm ci --ignore-scripts --omit=dev --no-audit --no-fund --prefix products/canvas/packages/canvas_builder
  fi
  setup_needed_files
  mark "Python environment ready"
  await_compose_start
  bin/ci-wait-for-docker wait || { tail -80 "$RUNNER_TEMP/compose-launch.log" >&2; exit 1; }
  mark "Compose services healthy"
  prime_test_db
  link_temporal_servers
  mark "test database ready"

  cp -a .cache/timings/.test_durations* . 2>/dev/null || true

  local group="${BORINGCACHE_SHARD_NUMBER:-1}"
  local splits="${BORINGCACHE_SHARD_COUNT:-1}"
  local retry_args=(--force-reruns 1 --reruns-delay 1)
  local split_algo="optimal_chunks"
  local split_granularity=(--split-granularity=file)
  local pytest_args=(--snapshot-warn-unused)
  local junit="$OUT/junit.xml"
  local rc=0 cpu_before
  cpu_before=$(head -1 /proc/stat)

  set +e
  case "$suite" in
    django-core)
      if [[ -f .test_durations.core ]]; then
        split_granularity+=(--split-plan-path .test_durations.core)
      fi
      timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db \
        -o junit_duration_report=call posthog ee/ \
        --ignore=posthog/temporal --ignore=posthog/dags \
        --ignore=common/hogvm/python/test --ignore=posthog/test/repo_invariants \
        --splits "$splits" --group "$group" \
        --splitting-algorithm="$split_algo" "${split_granularity[@]}" \
        "${retry_args[@]}" -r fEsxXR --junitxml="$junit" "${pytest_args[@]}"
      rc=$?
      ;;
    django-legacy)
      export PERSON_ON_EVENTS_V2_ENABLED=false
      timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db \
        -o junit_duration_report=call ./posthog/clickhouse/ ee/clickhouse/ \
        --ignore=posthog/temporal --ignore=posthog/dags \
        --ignore=common/hogvm/python/test --ignore=posthog/test/repo_invariants \
        --ignore=posthog/hogql_queries --ignore=posthog/hogql \
        --splits "$splits" --group "$group" \
        --splitting-algorithm="$split_algo" "${split_granularity[@]}" \
        "${retry_args[@]}" -r fEsxXR --junitxml="$junit" --snapshot-update --snapshot-warn-unused
      rc=$?
      ;;
    django-json)
      export CLICKHOUSE_HOGQL_USE_NEW_EVENTS_SCHEMA=true
      export BATCH_EXPORTS_NEW_EVENTS_TABLE_ROLLOUT_PERCENTAGE=100
      mapfile -t json_targets < <(sed -e 's/#.*//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's:/*$::' -e '/^$/d' .github/new-events-schema-targets.txt)
      timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db \
        -o junit_duration_report=call "${json_targets[@]}" \
        --splits "$splits" --group "$group" \
        --splitting-algorithm="$split_algo" "${split_granularity[@]}" \
        "${retry_args[@]}" -r fEsxXR --junitxml="$junit" "${pytest_args[@]}"
      rc=$?
      ;;
    django-temporal)
      unset PERSON_ON_EVENTS_V2_ENABLED
      timeout --signal=INT --kill-after=30s "$TEST_RUN_TIMEOUT" pytest -v --tb=short --reuse-db \
        -o junit_duration_report=call posthog/temporal products/signals/backend/emission \
        --splits "$splits" --group "$group" \
        --splitting-algorithm="$split_algo" "${split_granularity[@]}" \
        "${retry_args[@]}" -r fEsxXR --junitxml="$junit" "${pytest_args[@]}"
      rc=$?
      ;;
    *)
      echo "Unknown django suite: $suite" >&2
      exit 2
      ;;
  esac
  set -e
  mark "pytest finished (exit $rc)"
  cpu_since "$cpu_before" || true

  if [[ "$rc" -eq 5 ]]; then
    echo "worker: no tests collected for shard $group/$splits"
    exit 0
  fi
  exit "$rc"
}

run_product_tests() {
  install_host_packages true
  raise_open_file_limit
  start_docker
  ensure_uv_and_python
  export_posthog_env

  export CLICKHOUSE_SERVER_IMAGE="${CLICKHOUSE_SERVER_IMAGE:-$(jq -er .local .github/clickhouse-versions.json)}"
  local idx=$(( ${BORINGCACHE_SHARD_NUMBER:-1} - 1 ))
  local row
  row=$(jq -ce --argjson i "$idx" '.[$i]' .cache/timings/product-matrix.json)
  echo "$row" > "$OUT/product-row.json"
  echo "worker: product group $(jq -r '.group' <<< "$row") (shard ${BORINGCACHE_SHARD_NUMBER:-1}/${BORINGCACHE_SHARD_COUNT:-1})"

  add_service_hosts
  start_compose_stack

  uv sync --frozen --dev --python "$PYTHON_VERSION"
  if jq -e '.legs[].cwd | select(. == "products/canvas")' <<< "$row" >/dev/null && [[ -f products/canvas/packages/canvas_builder/package.json ]]; then
    npm ci --ignore-scripts --omit=dev --no-audit --no-fund --prefix products/canvas/packages/canvas_builder
  fi
  setup_needed_files
  await_compose_start
  bin/ci-wait-for-docker wait || { tail -80 "$RUNNER_TEMP/compose-launch.log" >&2; exit 1; }
  prime_test_db
  bin/wait-for-docker temporal
  PYTHONFAULTHANDLER=1 timeout --signal=ABRT --kill-after=30s 3m python manage.py register_temporal_search_attributes
  link_temporal_servers

  cp -a .cache/timings/.test_durations* . 2>/dev/null || true

  export PYTEST_ADDOPTS="--reuse-db --durations-path ../../.test_durations --junitxml=junit-product.xml"
  local leg_count
  leg_count=$(jq -r '.legs | length' <<< "$row")
  local overall=0
  local deadline=$(( SECONDS + 1020 ))
  for (( leg_index = 0; leg_index < leg_count; leg_index++ )); do
    local label cwd remaining rc=0
    label=$(jq -r ".legs[$leg_index].label" <<< "$row")
    cwd=$(jq -r ".legs[$leg_index].cwd" <<< "$row")
    mapfile -t argv < <(jq -r ".legs[$leg_index].argv[]" <<< "$row")
    mapfile -t shard_argv < <(jq -r ".legs[$leg_index].shard.argv // [] | .[]" <<< "$row")
    remaining=$(( deadline - SECONDS ))
    if (( remaining <= 0 )); then
      overall=124
      break
    fi
    echo "=== product leg: $label ($cwd) ==="
    set +e
    (cd "$cwd" && exec timeout --signal=INT --kill-after=30s "${remaining}s" pytest "${argv[@]}" "${shard_argv[@]}")
    rc=$?
    set -e
    if [[ -s "$cwd/junit-product.xml" ]]; then
      cp "$cwd/junit-product.xml" "$OUT/junit-${cwd##*/}-${leg_index}.xml"
    fi
    if (( rc != 0 )); then
      overall=$rc
    fi
  done
  exit "$overall"
}

run_repo_checks() {
  install_host_packages false
  raise_open_file_limit
  ensure_uv_and_python
  export_posthog_env
  uv sync --frozen --dev --python "$PYTHON_VERSION"
  hoglint check
  ./bin/hogli product:bootstrap spline_reticulator --non-interactive
  hoglint check
}

run_check_migrations() {
  install_host_packages true
  raise_open_file_limit
  start_docker
  ensure_uv_and_python
  export_posthog_env
  export CLICKHOUSE_SERVER_IMAGE="${CLICKHOUSE_SERVER_IMAGE:-$(jq -er .oldest_supported .github/clickhouse-versions.json)}"
  add_service_hosts
  pull_registry_images db redis7 clickhouse
  bin/ci-wait-for-docker launch --down db redis7 clickhouse
  bin/ci-wait-for-docker wait --only db redis7 clickhouse
  uv sync --frozen --dev --python "$PYTHON_VERSION"
  if [[ -s ".cache/schema/schema-latest.sql.gz" ]]; then
    gunzip -c .cache/schema/schema-latest.sql.gz | docker compose -p posthog -f docker-compose.dev.yml exec -T db psql -q -U posthog posthog >/dev/null
  fi
  python manage.py migrate
  DATABASE_URL="postgres://posthog:posthog@localhost:5432/posthog_persons" \
    sqlx migrate run --source rust/persons_migrations/
  python manage.py makemigrations --check --dry-run
}

case "$MODE" in
  prepare) prepare_cache ;;
  django-core|django-json|django-legacy|django-temporal) run_django_suite "$MODE" ;;
  product-tests) run_product_tests ;;
  repo-checks) run_repo_checks ;;
  check-migrations) run_check_migrations ;;
  *) echo "Unknown mode: $MODE" >&2; exit 2 ;;
esac
