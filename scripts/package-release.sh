#!/usr/bin/env sh
# Build a self-contained Wimble release tarball (`wimble-<ver>-<target>.tar.gz`)
# and sibling `.sha256` checksum file.
#
# Usage:
#   ./scripts/package-release.sh [--version 0.2.2] [--target darwin-arm64] [--out-dir dist/archives]

set -eu

REPO_ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
VERSION=""
TARGET=""
OUT_DIR="$REPO_ROOT/dist/archives"
OPTIMIZE="ReleaseFast"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      VERSION="${2:?--version requires value}"
      shift 2
      ;;
    --target)
      TARGET="${2:?--target requires value}"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="${2:?--out-dir requires path}"
      shift 2
      ;;
    --optimize)
      OPTIMIZE="${2:?--optimize requires value}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [ -z "$VERSION" ]; then
  VERSION="$(sed -n 's/^[[:space:]]*\.version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$REPO_ROOT/build.zig.zon" | head -n 1)"
fi
VERSION="${VERSION#v}"
if [ -z "$VERSION" ]; then
  echo "Could not determine version from build.zig.zon; pass --version." >&2
  exit 1
fi

if [ -z "$TARGET" ]; then
  os_raw="$(uname -s)"
  arch_raw="$(uname -m)"
  case "$os_raw" in
    Darwin) os_tag="darwin" ;;
    Linux)  os_tag="linux" ;;
    *) echo "Unsupported OS: $os_raw" >&2; exit 1 ;;
  esac
  case "$arch_raw" in
    arm64|aarch64) arch_tag="arm64" ;;
    x86_64|amd64)  arch_tag="x86_64" ;;
    *) echo "Unsupported arch: $arch_raw" >&2; exit 1 ;;
  esac
  TARGET="${os_tag}-${arch_tag}"
fi

cd "$REPO_ROOT"

echo "[package] Building wimble CLI and libwimble (${OPTIMIZE}, stripped)..."
ZIG_TARGET_FLAG=""
if [ "$TARGET" = "darwin-arm64" ]; then
  ZIG_TARGET_FLAG="-Dtarget=aarch64-macos.14.0"
fi
# shellcheck disable=SC2086
zig build -Doptimize="${OPTIMIZE}" -Dstrip=true ${ZIG_TARGET_FLAG} --summary all
# shellcheck disable=SC2086
zig build c-lib -Doptimize="${OPTIMIZE}" -Dstrip=true ${ZIG_TARGET_FLAG} --summary all

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/wimble-pkg.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

PKG_NAME="wimble-${VERSION}-${TARGET}"
STAGE="$WORK_DIR/$PKG_NAME"
mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/include" "$STAGE/tools/mcp" "$STAGE/share/licenses/wimble"

cp "$REPO_ROOT/zig-out/bin/wimble" "$STAGE/bin/wimble"
chmod 0755 "$STAGE/bin/wimble"

if [ -f "$REPO_ROOT/zig-out/lib/libwimble.dylib" ]; then
  cp "$REPO_ROOT/zig-out/lib/libwimble.dylib" "$STAGE/lib/libwimble.dylib"
  install_name_tool -id "@rpath/libwimble.dylib" "$STAGE/lib/libwimble.dylib"
elif [ -f "$REPO_ROOT/zig-out/lib/libwimble.so" ]; then
  cp "$REPO_ROOT/zig-out/lib/libwimble.so" "$STAGE/lib/libwimble.so"
else
  echo "Expected libwimble shared library in zig-out/lib/" >&2
  exit 1
fi

cp "$REPO_ROOT/include/wimble.h" "$STAGE/include/wimble.h"
cp "$REPO_ROOT/include/wimble_tokenizer_plugin.h" "$STAGE/include/wimble_tokenizer_plugin.h"

cp "$REPO_ROOT/tools/mcp/package.json" "$STAGE/tools/mcp/package.json"
cp "$REPO_ROOT/tools/mcp/wimble-mcp.mjs" "$STAGE/tools/mcp/wimble-mcp.mjs"
cp "$REPO_ROOT/tools/mcp/README.md" "$STAGE/tools/mcp/README.md"
chmod 0755 "$STAGE/tools/mcp/wimble-mcp.mjs"

cp "$REPO_ROOT/README.md" "$STAGE/README.md"
[ -f "$REPO_ROOT/README.ko.md" ] && cp "$REPO_ROOT/README.ko.md" "$STAGE/README.ko.md"
[ -f "$REPO_ROOT/CHANGELOG.md" ] && cp "$REPO_ROOT/CHANGELOG.md" "$STAGE/CHANGELOG.md"

if [ -d "$REPO_ROOT/zig-out/share/licenses/wimble" ]; then
  cp -R "$REPO_ROOT/zig-out/share/licenses/wimble/"* "$STAGE/share/licenses/wimble/"
else
  cp "$REPO_ROOT/LICENSE" "$STAGE/share/licenses/wimble/LICENSE"
  [ -f "$REPO_ROOT/THIRD_PARTY_NOTICES.md" ] && cp "$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$STAGE/share/licenses/wimble/THIRD_PARTY_NOTICES.md"
fi

mkdir -p "$OUT_DIR"
OUT_DIR="$(CDPATH= cd -- "$OUT_DIR" && pwd)"
ARCHIVE="$OUT_DIR/${PKG_NAME}.tar.gz"
rm -f "$ARCHIVE" "${ARCHIVE}.sha256"

(cd "$WORK_DIR" && tar -czf "$ARCHIVE" "$PKG_NAME")

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && sha256sum "${PKG_NAME}.tar.gz" > "${PKG_NAME}.tar.gz.sha256")
elif command -v shasum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && shasum -a 256 "${PKG_NAME}.tar.gz" > "${PKG_NAME}.tar.gz.sha256")
else
  echo "Neither sha256sum nor shasum found." >&2
  exit 1
fi

echo "[package] Created $ARCHIVE"
cat "${ARCHIVE}.sha256"
