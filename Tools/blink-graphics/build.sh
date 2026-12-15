#!/bin/sh
set -eu
cd "$(dirname "$0")"
export CGO_ENABLED=0 GOPROXY=off
out=../../Resources/BlinkGraphics
mkdir -p "$out"
for target in darwin-arm64 darwin-amd64 linux-amd64 linux-arm64 linux-arm linux-riscv64 freebsd-amd64 freebsd-arm64; do
  echo "$target"
  GOOS=$(echo "$target"|cut -d- -f1) GOARCH=$(echo "$target"|cut -d- -f2) GOARM=7 go build -trimpath -ldflags="-s -w" -o "$out/blink-graphics-$target" .
  chmod 644 "$out/blink-graphics-$target"
done
