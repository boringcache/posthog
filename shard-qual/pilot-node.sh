#!/usr/bin/env bash
set -euo pipefail
version=$(cat .nvmrc)
archive="node-$version-linux-x64.tar.xz"
scratch=$(mktemp -d)
trap 'rm -f "$scratch/$archive" "$scratch/sums" && rmdir "$scratch"' EXIT
curl -fsSL --retry 3 "https://nodejs.org/dist/$version/$archive" -o "$scratch/$archive"
curl -fsSL --retry 3 "https://nodejs.org/dist/$version/SHASUMS256.txt" -o "$scratch/sums"
(cd "$scratch" && awk -v file="$archive" '$2 == file' sums | sha256sum -c -)
mkdir -p .pilot-node
tar -xJf "$scratch/$archive" --strip-components=1 -C .pilot-node
