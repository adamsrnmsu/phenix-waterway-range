#!/bin/sh
# usage: images/bennu-amd64-overlay.sh <sceptre-bennu checkout>   (run on the Mac; needs the tag below in the checkout)
# Makes images/overlays/bennu-amd64 (gitignored): /usr/local of bennu:amd64, built like bennu:arm64.
set -eux
bennu=$(cd "${1:?usage: bennu-amd64-overlay.sh <sceptre-bennu checkout>}" && pwd)
cd "$(dirname "$0")/.."
tag=v2026.12.03
src=.build/bennu-src-$tag
rm -rf "$src"; mkdir -p "$src"
git -C "$bennu" archive "$tag" | tar -x -C "$src"
docker build --platform linux/amd64 -f images/docker/bennu-arm64.Dockerfile -t bennu:amd64 "$src"
out=images/overlays/bennu-amd64
rm -rf "$out"; mkdir -p "$out/usr"
id=$(docker create --platform linux/amd64 bennu:amd64)
trap 'docker rm "$id" >/dev/null' EXIT
docker cp "$id:/usr/local" "$out/usr/"
