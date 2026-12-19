#!/bin/sh
# Tether Mac 端安装脚本：curl -fsSL https://relay.example.com/install.sh | sh
set -eu

BASE="${TETHER_BASE:-https://relay.example.com}"

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Tether 目前只支持 macOS / Tether supports macOS only" >&2
  exit 1
fi

case "$(uname -m)" in
  arm64) ARCH=arm64 ;;
  x86_64) ARCH=x64 ;;
  *) echo "不支持的处理器架构：$(uname -m)" >&2; exit 1 ;;
esac

DIR="$HOME/.tether/bin"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "下载 Tether（${ARCH}）…"
curl -fsSL "$BASE/download/tether-darwin-$ARCH" -o "$TMP/tether"
curl -fsSL "$BASE/download/SHA256SUMS" -o "$TMP/SHA256SUMS"

WANT="$(grep " tether-darwin-$ARCH\$" "$TMP/SHA256SUMS" | awk '{print $1}')"
GOT="$(shasum -a 256 "$TMP/tether" | awk '{print $1}')"
if [ -z "$WANT" ] || [ "$WANT" != "$GOT" ]; then
  echo "校验失败，已中止安装 / Checksum mismatch" >&2
  exit 1
fi

mkdir -p "$DIR"
chmod 755 "$TMP/tether"
mv "$TMP/tether" "$DIR/tether"

# 终端里用 curl | sh 执行时 stdin 是脚本本身，交互从 /dev/tty 读
if [ -t 1 ] && [ -r /dev/tty ]; then
  "$DIR/tether" setup < /dev/tty
else
  "$DIR/tether" setup
fi
