#!/bin/sh
set -eu
export DEBIAN_FRONTEND=noninteractive

phase() {
    printf '\nHobby phase %s %s\n' "$1" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

phase docker-bootstrap
test "$(id -u)" -eq 0
test "$(uname -m)" = x86_64
# shellcheck source=/dev/null
. /etc/os-release
printf 'Worker OS %s, %s CPUs\n' "$PRETTY_NAME" "$(getconf _NPROCESSORS_ONLN)"
grep '^MemTotal:' /proc/meminfo
df -BG /
case "$ID" in
    ubuntu|debian) ;;
    *) printf 'Unsupported Docker package distribution: %s\n' "$ID" >&2; exit 2 ;;
esac

install -d -m 0755 /etc/apt/keyrings /etc/docker
cat > /etc/docker/daemon.json <<'JSON'
{"exec-opts":["native.cgroupdriver=cgroupfs"],"ip":"127.0.0.1","default-network-opts":{"bridge":{"com.docker.network.bridge.host_binding_ipv4":"127.0.0.1"}}}
JSON
curl -fsSL --retry 2 "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/hobby-docker.asc
chmod 0644 /etc/apt/keyrings/hobby-docker.asc
printf 'deb [arch=amd64 signed-by=/etc/apt/keyrings/hobby-docker.asc] https://download.docker.com/linux/%s %s stable\n' \
    "$ID" "$VERSION_CODENAME" > /etc/apt/sources.list.d/hobby-docker.list
apt-get update -qq
apt-get install -y -qq --no-install-recommends docker-ce docker-ce-cli docker-compose-plugin containerd.io gettext-base ca-certificates
if ! docker info >/dev/null 2>&1; then
    dockerd > /tmp/hobby-dockerd.log 2>&1 &
    daemon_pid=$!
    for _ in $(seq 1 45); do
        if docker info >/dev/null 2>&1; then
            break
        fi
        if ! kill -0 "$daemon_pid" 2>/dev/null; then
            tail -30 /tmp/hobby-dockerd.log >&2
            exit 1
        fi
        sleep 1
    done
fi
docker version --format 'Docker Engine {{.Server.Version}}'
docker compose version
if ! command -v docker-compose >/dev/null; then
    cat > /usr/local/bin/docker-compose <<'SHIM'
#!/bin/sh
case "${3:-}" in
    pull|up)
        log="/tmp/hobby-compose-$3.log"
        status=0
        docker compose --progress plain "$@" > "$log" 2>&1 || status=$?
        cat "$log"
        exit "$status"
        ;;
    *) exec docker compose "$@" ;;
esac
SHIM
    chmod 0755 /usr/local/bin/docker-compose
fi
