#!/bin/sh
set -eu

# package-release-zip.sh — Package PanVK Mali-G52 driver for AdrenoTools / Winlator or X11
# Usage: ./scripts/package-release-zip.sh [--flavor adrenotools|x11] [--so <path>] [--version <ver>] [--out-dir <dir>]

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYSROOT="${SYSROOT:-/tmp/android-sysroot}"
FLAVOR="adrenotools"
SO_PATH=""
VERSION="mesa-26.3.0-kbase"
OUT_DIR="$ROOT"

while [ $# -gt 0 ]; do
  case "$1" in
    --flavor)
      FLAVOR="$2"
      shift 2
      ;;
    --so)
      SO_PATH="$2"
      shift 2
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [ "$FLAVOR" != "adrenotools" ] && [ "$FLAVOR" != "x11" ]; then
  echo "Error: --flavor must be 'adrenotools' or 'x11'" >&2
  exit 1
fi

if [ -z "$SO_PATH" ]; then
  for candidate in \
    "$ROOT/dist/libvulkan_panfrost.so" \
    "$ROOT/build-android/src/panfrost/vulkan/libvulkan_panfrost.so" \
    "$ROOT/build/src/panfrost/vulkan/libvulkan_panfrost.so"
  do
    if [ -f "$candidate" ]; then
      SO_PATH="$candidate"
      break
    fi
  done
fi

if [ -z "$SO_PATH" ] || [ ! -f "$SO_PATH" ]; then
  echo "Error: Driver binary not found (checked dist/, build-android/, build/)" >&2
  exit 1
fi

command -v zip >/dev/null 2>&1 || { echo "Error: 'zip' command not found" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "Error: 'python3' command not found" >&2; exit 1; }

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

echo "==> Packaging PanVK Mali-G52 [$FLAVOR] version $VERSION"
echo "==> Driver source: $SO_PATH"

cp "$SO_PATH" "$STAGE/libvulkan_panfrost.so"
SHA256=$(sha256sum "$STAGE/libvulkan_panfrost.so" | awk '{print $1}')
echo "==> Driver SHA256: $SHA256"

python3 - <<EOF
import json

flavor = "$FLAVOR"
sha = "$SHA256"
ver = "$VERSION"

if flavor == "adrenotools":
    name = "PanVK G52 (AdrenoTools)"
    desc = "Mesa PanVK Vulkan driver for Mali-G52 (adrenotools) built for Android arm64."
else:
    name = "PanVK G52 (X11)"
    desc = "Mesa PanVK Vulkan driver for Mali-G52 (x11) built for Android arm64."

meta = {
    "schemaVersion": 1,
    "name": name,
    "description": desc,
    "author": "Mesa / PanVK",
    "packageVersion": ver,
    "vendor": "Mesa",
    "driverVersion": f"Mesa 26.3.0-devel / PanVK G52 ({flavor}) {ver}",
    "minApi": 29,
    "libraryName": "libvulkan_panfrost.so",
    "sanitizedArtifactSha256": sha
}

with open("$STAGE/meta.json", "w") as f:
    json.dump(meta, f, indent=2)
EOF

ZIP_NAME="PanVK-G52-$VERSION-$FLAVOR.zip"
mkdir -p "$OUT_DIR" "$OUT_DIR/dist"
if [ "$SO_PATH" != "$OUT_DIR/dist/libvulkan_panfrost.so" ]; then
  cp -f "$STAGE/libvulkan_panfrost.so" "$OUT_DIR/dist/libvulkan_panfrost.so"
fi
rm -f "$OUT_DIR/$ZIP_NAME"

if [ "$FLAVOR" = "adrenotools" ]; then
  (cd "$STAGE" && zip -q -r "$OUT_DIR/$ZIP_NAME" libvulkan_panfrost.so meta.json)
else
  mkdir -p "$STAGE/shims"
  if [ -d "$ROOT/shims" ]; then
    for f in "$ROOT"/shims/*.so*; do
      [ -e "$f" ] && cp -P "$f" "$STAGE/shims/"
    done
  fi
  if [ -d "$SYSROOT/lib" ]; then
    for pattern in \
      "libdrm.so*" \
      "libxcb*.so*" \
      "libX11*.so*" \
      "libXau.so*" \
      "libXdmcp.so*" \
      "libXext.so*" \
      "libXfixes.so*" \
      "libXrender.so*" \
      "libXrandr.so*" \
      "libxshmfence.so*"
    do
      for f in "$SYSROOT/lib"/$pattern; do
        [ -e "$f" ] && cp -P "$f" "$STAGE/shims/"
      done
    done
  fi
  if [ -z "$(ls -A "$STAGE/shims" 2>/dev/null)" ]; then
    echo "Error: No shim libraries found in $ROOT/shims or $SYSROOT/lib for flavor 'x11'" >&2
    exit 1
  fi
  (cd "$STAGE" && zip -q -r "$OUT_DIR/$ZIP_NAME" libvulkan_panfrost.so shims meta.json)
fi

ZIP_SHA256=$(sha256sum "$OUT_DIR/$ZIP_NAME" | awk '{print $1}')

echo "$SHA256  libvulkan_panfrost.so" > "$OUT_DIR/SHA256SUMS.txt"
echo "$ZIP_SHA256  $ZIP_NAME" >> "$OUT_DIR/SHA256SUMS.txt"

cat <<EOF > "$OUT_DIR/PanVK-G52-$VERSION-$FLAVOR-MANIFEST.txt"
# PanVK Mali-G52 Driver Manifest
Flavor: $FLAVOR
Package Version: $VERSION
Library: libvulkan_panfrost.so
Driver SHA256: $SHA256
Archive SHA256: $ZIP_SHA256
EOF

echo "==> Successfully created $OUT_DIR/$ZIP_NAME"
echo "==> Package contents:"
unzip -l "$OUT_DIR/$ZIP_NAME"
