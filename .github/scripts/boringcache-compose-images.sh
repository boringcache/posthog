#!/usr/bin/env bash
set -euo pipefail

MODE="${1:?usage: boringcache-compose-images.sh <publish|pull> [services...]}"
shift

WORKSPACE="${BORINGCACHE_IMAGE_WORKSPACE:-boringcache/posthog-pilot}"
REGISTRY_HOST="${BORINGCACHE_REGISTRY_HOST:-registry.boringcache.com}"
MIRROR="${REGISTRY_HOST%/}/$WORKSPACE"
PUBLISH_JOBS="${PUBLISH_JOBS:-4}"

compose_images() {
  local images
  images=$(docker compose config --images "$@" | sort -u) || images=""
  if [[ -z "$images" ]]; then
    echo "registry: docker compose config listed no images" >&2
    return 1
  fi
  printf '%s\n' "$images"
}

upstream_host() {
  local path="${1#docker.io/}" host
  host="${path%%/*}"
  if [[ "$path" == */* && ( "$host" == *[.:]* || "$host" == localhost ) ]]; then
    printf '%s\n' "$host"
  fi
}

registry_path() {
  local image=$1 path host
  [[ "$image" == *@* ]] && return 1
  path="${image#docker.io/}"
  host=$(upstream_host "$image")
  if [[ -n "$host" ]]; then
    path="${host//[.:]/-}/${path#*/}"
  elif [[ "$path" != */* ]]; then
    path="library/$path"
  fi
  [[ "${path##*/}" == *:* ]] || path="$path:latest"
  printf '%s\n' "$path"
}

publish_one() {
  local image=$1 path=$2 t0=$SECONDS
  if [[ "${FORCE_PUBLISH:-false}" != "true" ]] \
    && boringcache registry show "$path" -w "$WORKSPACE" --json >/dev/null 2>&1; then
    echo "registry: $MIRROR/$path already published"
    return 0
  fi
  if [[ -z "$(upstream_host "$image")" ]] && docker pull -q "mirror.gcr.io/$path" >/dev/null 2>&1; then
    docker tag "mirror.gcr.io/$path" "$image"
  else
    docker pull -q "$image" >/dev/null
  fi
  boringcache docker push "$image" --as "$path" -w "$WORKSPACE"
  echo "registry: published $image as $MIRROR/$path in $((SECONDS - t0))s"
}

publish() {
  local image path failed=0 running=0
  while read -r image; do
    [[ -n "$image" ]] || continue
    if [[ "$image" == "!compose-config-failed" ]]; then
      failed=1
      continue
    fi
    if ! path=$(registry_path "$image"); then
      echo "registry: $image is pinned by digest; shards pull it from its source"
      continue
    fi
    if (( running >= PUBLISH_JOBS )); then
      wait -n || failed=1
      running=$((running - 1))
    fi
    publish_one "$image" "$path" &
    running=$((running + 1))
  done < <(compose_images "$@" || echo "!compose-config-failed")
  while (( running > 0 )); do
    wait -n || failed=1
    running=$((running - 1))
  done
  if (( failed )); then
    echo "::warning::Some Compose images were not published to $MIRROR; shards pull those from their source."
    return 1
  fi
}

boringcache_bin() {
  local candidate pid
  if candidate=$(command -v boringcache 2>/dev/null); then
    printf '%s\n' "$candidate"
    return 0
  fi
  pid=$PPID
  while [[ "$pid" =~ ^[0-9]+$ ]] && (( pid >= 1 )); do
    candidate=$(readlink "/proc/$pid/exe" 2>/dev/null || true)
    if [[ "${candidate##*/}" == boringcache ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
    (( pid == 1 )) && break
    pid=$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null || echo 0)
  done
  candidate=$(ls -1t /var/cache/boringcache/cli/*/boringcache 2>/dev/null | head -1 || true)
  [[ -n "$candidate" ]] && printf '%s\n' "$candidate"
}

pull_one() {
  local image=$1 t0=$SECONDS path output="" source
  if path=$(registry_path "$image") \
    && output=$(docker pull -q "$MIRROR/$path" 2>&1) \
    && docker tag "$MIRROR/$path" "$image"; then
    echo "registry: pulled $image from $MIRROR in $((SECONDS - t0))s"
    return 0
  fi
  if [[ -n "$output" ]]; then
    echo "registry: $image not pulled from $MIRROR (${output##*$'\n'})"
  fi
  if source=$(pull_from_source "$image"); then
    echo "registry: pulled $image from $source in $((SECONDS - t0))s"
  else
    echo "registry: $image not pulled; Compose pulls it from its source"
  fi
}

pull_from_source() {
  local image=$1 host hub_path
  host=$(upstream_host "$image")
  if [[ -z "$host" && "$image" != *@* ]]; then
    hub_path=$(registry_path "$image")
    if docker pull -q "mirror.gcr.io/$hub_path" >/dev/null 2>&1 \
      && docker tag "mirror.gcr.io/$hub_path" "$image"; then
      echo mirror.gcr.io
      return 0
    fi
  fi
  docker pull -q "$image" >/dev/null 2>&1 || return 1
  echo "${host:-docker.io}"
}

pull() {
  local bc helper image images t0=$SECONDS count=0
  images=$(compose_images "$@") || return 0
  if bc=$(boringcache_bin) && [[ -n "$bc" ]]; then
    helper=$(mktemp -d)
    ln -s "$bc" "$helper/docker-credential-boringcache"
    printf '{"credHelpers":{"%s":"boringcache"}}\n' "${REGISTRY_HOST%/}" > "$helper/config.json"
    export DOCKER_CONFIG="$helper" PATH="$helper:$PATH"
  else
    echo "registry: no boringcache executable on the worker; pulling from sources"
  fi
  while read -r image; do
    [[ -n "$image" ]] || continue
    docker image inspect "$image" >/dev/null 2>&1 && continue
    pull_one "$image" &
    count=$((count + 1))
  done <<< "$images"
  wait
  echo "registry: finished $count Compose image pulls in $((SECONDS - t0))s"
}

case "$MODE" in
  publish) publish "$@" ;;
  pull) pull "$@" ;;
  *) echo "Unknown mode: $MODE" >&2; exit 2 ;;
esac
