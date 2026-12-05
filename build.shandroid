#!/usr/bin/env bash
set -euo pipefail

NDK="${NDK:-/usr/local/lib/android/sdk/ndk/29.0.14206865}"
API="${API:-29}"
SYSROOT="${SYSROOT:-/tmp/android-sysroot}"
SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/usr/local/lib/android/sdk}}"
TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
TARGET="aarch64-linux-android${API}"
CROSS_FILE="/tmp/android-aarch64.ini"
PKG_WRAPPER="/tmp/aarch64-linux-android-pkg-config"

echo "==> Installing system & Python dependencies..."
if command -v apt-get >/dev/null 2>&1; then
  sudo apt-get update

  HOST_EXTRA_PKGS=""
  for pkg in \
    libllvmspirvlib-22-dev \
    libllvmspirvlib-dev \
    libclc-22-dev \
    libclc-dev \
    libclang-22-dev \
    libclang-cpp22-dev
  do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      HOST_EXTRA_PKGS="$HOST_EXTRA_PKGS $pkg"
    fi
  done

  SPIRVTOOLS_DEV_PKG=""
  for pkg in \
    spirv-tools-dev \
    libspirv-tools-dev \
    $(apt-cache pkgnames 2>/dev/null | grep -iE 'spirv.*tools.*-dev$|libspirv.*-dev$' | sort -Vr || true)
  do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      SPIRVTOOLS_DEV_PKG="$pkg"
      break
    fi
  done

  echo "Detected optional host LLVM/SPIR-V packages:${HOST_EXTRA_PKGS:- none}"
  echo "Detected SPIRV-Tools dev package: ${SPIRVTOOLS_DEV_PKG:-none}"
  if [ -z "$SPIRVTOOLS_DEV_PKG" ]; then
    echo "Matching spirv packages in apt:"
    apt-cache pkgnames 2>/dev/null | grep -iE 'spirv' | sort || true
  fi

  sudo apt-get install -y \
    build-essential \
    ninja-build \
    python3-pip \
    python3-setuptools \
    python3-wheel \
    pkg-config \
    glslang-tools \
    spirv-tools \
    flex \
    bison \
    git \
    cmake \
    unzip \
    curl \
    zip \
    libelf-dev \
    libdrm-dev \
    llvm \
    llvm-dev \
    libclang-dev \
    libclang-cpp-dev \
    ${HOST_EXTRA_PKGS} \
    ${SPIRVTOOLS_DEV_PKG:+$SPIRVTOOLS_DEV_PKG}
fi

if command -v pip3 >/dev/null 2>&1; then
  pip3 install --break-system-packages meson mako pyyaml packaging
fi

echo "==> Ensuring Android sdkmanager & NDK..."
mkdir -p "$SDK_ROOT"
export ANDROID_SDK_ROOT="$SDK_ROOT"
export ANDROID_HOME="$SDK_ROOT"

SDKMANAGER_BIN="$(find "$SDK_ROOT" -name "sdkmanager" -type f 2>/dev/null | head -n 1 || true)"
if [ -z "$SDKMANAGER_BIN" ]; then
  CMDLINE_ZIP="/tmp/commandlinetools-linux.zip"
  curl -fsSL "https://dl.google.com/android/repository/commandlinetools-linux-11076708_latest.zip" -o "$CMDLINE_ZIP"
  mkdir -p "$SDK_ROOT/cmdline-tools/latest"
  unzip -q "$CMDLINE_ZIP" -d "$SDK_ROOT/cmdline-tools/tmp"
  mv "$SDK_ROOT/cmdline-tools/tmp/cmdline-tools/"* "$SDK_ROOT/cmdline-tools/latest/"
  rm -rf "$SDK_ROOT/cmdline-tools/tmp" "$CMDLINE_ZIP"
  SDKMANAGER_BIN="$SDK_ROOT/cmdline-tools/latest/bin/sdkmanager"
fi

export PATH="$(dirname "$SDKMANAGER_BIN"):$PATH"
yes | "$SDKMANAGER_BIN" --sdk_root="$SDK_ROOT" --licenses >/dev/null || true
"$SDKMANAGER_BIN" --sdk_root="$SDK_ROOT" --install "ndk;29.0.14206865"

mkdir -p "$SYSROOT/lib/aarch64-linux-android/pkgconfig" "$SYSROOT/lib/pkgconfig"

cat <<EOF > "$PKG_WRAPPER"
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_LIBDIR="$SYSROOT/lib/aarch64-linux-android/pkgconfig:$SYSROOT/lib/pkgconfig"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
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

SRC_DIR="."
if [ -d "mesa/src" ]; then
  SRC_DIR="mesa"
fi

echo "==> Building host tools (mesa_clc, vtn_bindgen2, panfrost_compile)..."
rm -rf /tmp/build-host
meson setup /tmp/build-host "$SRC_DIR" \
  -Dbuildtype=release \
  -Dplatforms=[] \
  -Dgallium-drivers=[] \
  -Dvulkan-drivers=[] \
  -Dtools=panfrost \
  -Dprecomp-compiler=enabled \
  -Dinstall-precomp-compiler=true \
  -Dllvm=enabled \
  -Dmesa-clc=enabled \
  -Dinstall-mesa-clc=true

ninja -C /tmp/build-host \
  src/compiler/clc/mesa_clc \
  src/compiler/spirv/vtn_bindgen2 \
  src/panfrost/clc/panfrost_compile

export PATH="/tmp/build-host/src/compiler/clc:/tmp/build-host/src/compiler/spirv:/tmp/build-host/src/panfrost/clc:$PATH"

echo "==> Building Mesa PanVK (Mali-G52 / kbase) for Android arm64..."
rm -rf build-android
meson setup build-android "$SRC_DIR" \
  --cross-file "$CROSS_FILE" \
  -Dbuildtype=release \
  -Dplatforms=android \
  -Dplatform-sdk-version="$API" \
  -Dandroid-stub=true \
  -Dgallium-drivers= \
  -Dvulkan-drivers=panfrost \
  -Dpanfrost-kmds=kbase \
  -Dpanfrost-rust=false \
  -Dvulkan-icd-dir=share/vulkan/icd.d \
  -Dmesa-clc=system \
  -Dprecomp-compiler=system \
  -Dllvm=disabled \
  -Dzstd=disabled \
  -Dglx=disabled \
  -Degl=disabled \
  -Dgbm=disabled \
  -Dc_args=-DPANVK_GRALLOC_HIDL_MAPPER4 \
  -Dcpp_args=-DPANVK_GRALLOC_HIDL_MAPPER4

ninja -C build-android

echo "==> Collecting artifacts into dist/..."
mkdir -p dist
rm -f dist/*
find build-android -name "libvulkan_panfrost.so" -exec cp {} dist/ \;
find build-android -name "*panfrost*icd*.json" -exec cp {} dist/ \;
ls -lh dist/
