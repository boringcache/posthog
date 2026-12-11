. shard-qual/inputs
export COMPOSE_PROJECT_NAME=posthog COMPOSE_PROFILES=temporal,azure
export COMPOSE_FILE="docker-compose.dev.yml:docker-compose.profiles.yml${COMPOSE_FILE_OVERRIDE:+:$COMPOSE_FILE_OVERRIDE}"
export WAIT_FOR_DOCKER_REGISTRY_MIRROR=mirror.gcr.io WAIT_FOR_DOCKER_LAUNCH_RETRY_DELAY=5 CLICKHOUSE_SERVER_IMAGE
export UV_PYTHON_INSTALL_DIR=/opt/uv-python UV_PROJECT_ENVIRONMENT="$PWD/.venv"
export PATH="$PWD/.venv/bin:$PWD/profile-state/sqlx/bin:$PATH:/usr/local/bin"
export SECRET_KEY=posthog-shard-test-key DATABASE_URL=postgres://posthog:posthog@localhost:5432/posthog REDIS_URL=redis://localhost
export CLICKHOUSE_HOST=localhost CLICKHOUSE_SECURE=False CLICKHOUSE_VERIFY=False CLICKHOUSE_TEST_CLUSTER_HOST=localhost
export CLICKHOUSE_TEST_CLUSTER_DATABASE=posthog_test CLICKHOUSE_TEST_CLUSTER_USER=autoresearch CLICKHOUSE_TEST_CLUSTER_PASSWORD=autoresearchpass
export CLICKHOUSE_TEST_CLUSTER_SECURE=False CLICKHOUSE_TEST_CLUSTER_VERIFY=False TEST=1 POSTHOG_PYTEST_HARD_EXIT=0 IS_MASTER=false OTEL_SERVICE_NAME=
export OBJECT_STORAGE_ENABLED=True OBJECT_STORAGE_ENDPOINT=http://localhost:19000 OBJECT_STORAGE_ACCESS_KEY_ID=object_storage_root_user OBJECT_STORAGE_SECRET_ACCESS_KEY=object_storage_root_password
export GLIBC_TUNABLES=glibc.pthread.stack_cache_size=0x100000000 DISPLAY=:99.0 PERSON_ON_EVENTS_V2_ENABLED=true CLICKHOUSE_HOGQL_USE_NEW_EVENTS_SCHEMA=false
export CI=true GITHUB_ACTIONS=true
phase() {
  local name=$1; shift
  local start=$SECONDS rc=0
  "$@" > "$OUT/$name.log" 2>&1 || rc=$?
  printf '{"phase":"%s","seconds":%s,"exit":%s}\n' "$name" "$((SECONDS-start))" "$rc" | tee -a "$OUT/phases.jsonl"
  [ "$rc" -eq 0 ] || tail -60 "$OUT/$name.log" >&2
  return "$rc"
}
services_down() { docker compose down -v --remove-orphans > "$OUT/compose-cleanup.log" 2>&1 || true; }
services_hosts() {
  cp posthog/user_scripts/latest_user_defined_function.xml docker/clickhouse/user_defined_function.xml
  if ! grep -q ' clickhouse-coordinator ' /etc/hosts; then
    local root=()
    if (( EUID != 0 )); then root=(sudo); fi
    printf '%s\n' '127.0.0.1 db redis7 kafka clickhouse clickhouse-coordinator objectstorage seaweedfs temporal' |
      "${root[@]}" tee -a /etc/hosts >/dev/null
  fi
}
services_up() {
  services_hosts
  phase compose_launch bin/ci-wait-for-docker launch --down-all-profiles
  phase compose_wait bin/ci-wait-for-docker wait
}
schema_services_up() {
  services_hosts
  phase compose_launch bin/ci-wait-for-docker launch --down db redis7 clickhouse
  phase compose_wait bin/ci-wait-for-docker wait --only db redis7 clickhouse
}
