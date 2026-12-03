#!/usr/bin/env bash
set -euo pipefail

FLAVOR="kbase"
VERSION="mesa-26.3.0-kbase"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --flavor)
      FLAVOR="$2"
      shift 2
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    *)
      echo "Unknown argument: $1" >&2
      exit 1
      ;;
  esac
done

DRIVER_SO="$(find build-android dist -name "libvulkan_panfrost.so" -type f 2>/dev/null | head -n 1 || true)"
if [ -z "$DRIVER_SO" ] || [ ! -f "$DRIVER_SO" ]; then
  echo "ERROR: libvulkan_panfrost.so not found in build-android/ or dist/" >&2
  exit 1
fi

mkdir -p dist
cp -f "$DRIVER_SO" "dist/libvulkan_panfrost.so"

ICD_JSON="$(find build-android dist -name "*panfrost*icd*.json" -type f 2>/dev/null | head -n 1 || true)"
STAGE_DIR="/tmp/panvk-stage-${FLAVOR}"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/lib/arm64-v8a" "$STAGE_DIR/icd"

LIB_REL="lib/arm64-v8a/libvulkan_panfrost.so"
cp -f "dist/libvulkan_panfrost.so" "$STAGE_DIR/${LIB_REL}"
LIB_SHA256="$(sha256sum "dist/libvulkan_panfrost.so" | awk '{print $1}')"

ICD_REL=""
if [ -n "$ICD_JSON" ] && [ -f "$ICD_JSON" ]; then
  ICD_BASENAME="$(basename "$ICD_JSON")"
  cp -f "$ICD_JSON" "$STAGE_DIR/icd/${ICD_BASENAME}"
  cp -f "$ICD_JSON" "dist/${ICD_BASENAME}"
  ICD_REL="icd/${ICD_BASENAME}"
fi

BUILT_UTC="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

cat <<EOF > "$STAGE_DIR/meta.json"
{
  "schemaVersion": 1,
  "name": "PanVK Mali-G52 (${FLAVOR})",
  "description": "Mesa PanVK Vulkan driver for Mali-G52 (${FLAVOR})",
  "driverVersion": "${VERSION}",
  "flavor": "${FLAVOR}",
  "abi": "arm64-v8a",
  "androidApi": 29,
  "library": "${LIB_REL}",
  "libraries": [
    {
      "name": "vulkan",
      "path": "${LIB_REL}",
      "abi": "arm64-v8a",
      "sha256": "${LIB_SHA256}"
    }
  ],
  "icd": "${ICD_REL}",
  "builtAtUtc": "${BUILT_UTC}"
}
EOF

cat <<EOF > "$STAGE_DIR/README.txt"
Driver: Mesa PanVK (Mali-G52)
Flavor: ${FLAVOR}
Version: ${VERSION}
ABI: arm64-v8a (aarch64-linux-android29)
EOF

ZIP_NAME="PanVK-G52-${VERSION}-${FLAVOR}.zip"
MANIFEST_NAME="PanVK-G52-${VERSION}-${FLAVOR}-MANIFEST.txt"
SUMS_NAME="SHA256SUMS.txt"

rm -f "$ZIP_NAME" "$MANIFEST_NAME" "$SUMS_NAME"

(
  cd "$STAGE_DIR"
  zip -qr "$OLDPWD/$ZIP_NAME" .
)

{
  echo "PanVK-G52 Release Manifest"
  echo "Version: ${VERSION}"
  echo "Flavor: ${FLAVOR}"
  echo "Target: aarch64-linux-android29 (arm64-v8a)"
  echo "Built at (UTC): ${BUILT_UTC}"
  echo ""
  echo "Files inside ${ZIP_NAME}:"
  zipinfo -1 "$ZIP_NAME" | sort
} > "$MANIFEST_NAME"

sha256sum "$ZIP_NAME" "$MANIFEST_NAME" "dist/libvulkan_panfrost.so" > "$SUMS_NAME"

ls -lh "$ZIP_NAME" "$MANIFEST_NAME" "$SUMS_NAME" "dist/libvulkan_panfrost.so"
