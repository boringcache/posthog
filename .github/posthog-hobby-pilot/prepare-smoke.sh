#!/bin/sh
set -eu

if ! command -v uv >/dev/null 2>&1; then
    version=0.13.10
    digest=bf65ac1a0af10f92c522d91ac096c7c0a39657647b155577e7836c2cbbb4526c
    target=uv-x86_64-unknown-linux-gnu
    download=$(mktemp -d)
    trap 'rm -rf "$download"' EXIT
    curl -fsSL --retry 2 "https://github.com/astral-sh/uv/releases/download/$version/$target.tar.gz" -o "$download/uv.tar.gz"
    printf '%s  %s\n' "$digest" "$download/uv.tar.gz" | sha256sum -c
    tar -xzf "$download/uv.tar.gz" -C "$download" --strip-components=1 "$target/uv"
    install -m 0755 "$download/uv" /usr/local/bin/uv
fi
uv --version
