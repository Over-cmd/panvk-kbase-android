#!/usr/bin/env bash
set -euo pipefail

NDK="${NDK:-/usr/local/lib/android/sdk/ndk/29.0.14206865}"
API="${API:-29}"
SYSROOT="${SYSROOT:-/tmp/android-sysroot}"
TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
TARGET="aarch64-linux-android${API}"
CROSS_FILE="/tmp/android-aarch64.ini"
PKG_WRAPPER="/tmp/aarch64-linux-android-pkg-config"

# Wrapper de pkg-config para aislar las librerías de Android de las del host Ubuntu
cat <<EOF > "$PKG_WRAPPER"
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_LIBDIR="$SYSROOT/lib/aarch64-linux-android/pkgconfig:$SYSROOT/lib/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR=""
exec pkg-config "\$@"
EOF
chmod +x "$PKG_WRAPPER"

cat <<EOF > "$CROSS_FILE"
[binaries]
c = '$TOOLCHAIN/bin/${TARGET}-clang'
cpp = '$TOOLCHAIN/bin/${TARGET}-clang++'
ar = '$TOOLCHAIN/bin/llvm-ar'
strip = '$TOOLCHAIN/bin/llvm-strip'
pkg-config = '$PKG_WRAPPER'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8-a'
endian = 'little'
EOF

echo "==> Building libdrm for Android arm64..."
rm -rf /tmp/libdrm-src /tmp/build-libdrm
git clone --depth 1 https://gitlab.freedesktop.org/mesa/drm.git /tmp/libdrm-src
meson setup /tmp/build-libdrm /tmp/libdrm-src \
  --cross-file "$CROSS_FILE" \
  --prefix="$SYSROOT" \
  -Dbuildtype=release \
  -Dudev=false \
  -Dvalgrind=disabled \
  -Dtests=false
ninja -C /tmp/build-libdrm install

echo "==> Building Mesa PanVK (kbase)..."
SRC_DIR="."
if [ -d "mesa/src" ]; then
  
