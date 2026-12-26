#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOTNET_BIN="${DOTNET_BIN:-$HOME/.dotnet/dotnet}"
if [[ ! -x "$DOTNET_BIN" ]]; then
  DOTNET_BIN="$(command -v dotnet)"
fi
if [[ "$DOTNET_BIN" == "$HOME/.dotnet/"* ]]; then
  export DOTNET_ROOT="$(cd "$(dirname "$DOTNET_BIN")" && pwd)"
fi
MAKENSIS_BIN="${MAKENSIS_BIN:-$(command -v makensis)}"
VERSION="${1:-1.0.0}"

PORTABLE_DIR="$ROOT_DIR/dist/MusicoWindows-${VERSION}-win-x64-portable"
PORTABLE_ZIP="$ROOT_DIR/dist/MusicoWindows-${VERSION}-win-x64-portable.zip"
PAYLOAD_DIR="$ROOT_DIR/dist/installer-payload"
SETUP_EXE="$ROOT_DIR/dist/MusicoWindows-${VERSION}-win-x64-Setup.exe"

rm -rf "$PORTABLE_DIR" "$PORTABLE_ZIP" "$PAYLOAD_DIR" "$SETUP_EXE"
mkdir -p "$ROOT_DIR/dist"

if [[ "${SKIP_WINDOWS_TESTS:-0}" -eq 0 ]]; then
  echo "==> Running unit tests..."
  "$DOTNET_BIN" test "$ROOT_DIR/MusicoWindows.Tests/MusicoWindows.Tests.csproj"
fi

echo "==> Publishing Portable self-contained win-x64 build (${VERSION})..."
"$DOTNET_BIN" publish "$ROOT_DIR/MusicoWindows/MusicoWindows.csproj" \
  -c Release -r win-x64 --self-contained true \
  -p:Version="$VERSION" \
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true \
  -p:EnableCompressionInSingleFile=true -p:DebugType=none \
  -o "$PORTABLE_DIR"

cat > "$PORTABLE_DIR/portable.txt" <<'EOF'
Portable mode enabled.
When portable.txt exists next to MusicoWindows.exe, library index, playlists, queues, history, and settings are stored in .\Data\.
EOF

(cd "$ROOT_DIR/dist" && zip -r -9 "$(basename "$PORTABLE_ZIP")" "$(basename "$PORTABLE_DIR")")

echo "==> Publishing Installer payload (${VERSION})..."
"$DOTNET_BIN" publish "$ROOT_DIR/MusicoWindows/MusicoWindows.csproj" \
  -c Release -r win-x64 --self-contained true \
  -p:Version="$VERSION" \
  -p:PublishSingleFile=false -p:DebugType=none \
  -o "$PAYLOAD_DIR"

echo "==> Building NSIS Windows Installer (${VERSION})..."
"$MAKENSIS_BIN" "-DAPP_VERSION=${VERSION}" "$ROOT_DIR/installer/MusicoWindows.nsi"

if [[ ! -s "$PORTABLE_ZIP" || ! -s "$SETUP_EXE" ]]; then
  echo "ERROR: Missing expected Windows release artifacts in $ROOT_DIR/dist" >&2
  exit 1
fi

echo "==> Done:"
ls -lh "$PORTABLE_ZIP" "$SETUP_EXE"
