#!/bin/sh
set -eu
umask 022

release=hobby-20261127-125732
digest=11743f4925be4f98e8dfb85de01845c238e219156fcfe651e52197a03de57118
directory=.cache/hobby-installer
installer=$directory/hobby-installer

if [ -f "$installer" ] && printf '%s  %s\n' "$digest" "$installer" | sha256sum --check --status; then
    printf 'Verified Hobby installer %s from disk.\n' "$release"
    exit 0
fi
if [ "${1:-}" = --check ]; then
    printf 'The prepared Hobby installer is missing or failed checksum verification.\n' >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends ca-certificates curl
fi
mkdir -p "$directory"
download=$(mktemp "$directory/.installer.XXXXXXXX")
trap 'rm -f "$download"' EXIT
curl -fsSL --retry 2 "https://github.com/PostHog/posthog/releases/download/$release/hobby-installer" -o "$download"
printf '%s  %s\n' "$digest" "$download" | sha256sum --check --status
chmod 0755 "$download"
mv -f "$download" "$installer"
printf 'Downloaded and verified Hobby installer %s.\n' "$release"
