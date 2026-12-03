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

  LIBCLC_PKG=""
  for pkg in libclc-21-dev libclc-dev $(apt-cache pkgnames '^libclc-[0-9]+-dev$' 2>/dev/null | sort -Vr || true); do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      LIBCLC_PKG="$pkg"
      break
    fi
  done
  echo "Using libclc package: ${LIBCLC_PKG:-none}"

  SPIRVLIB_PKG=""
  for pkg in $(apt-cache pkgnames 2>/dev/null | grep -E '^(libllvmspirvlib|libspirv-llvm-translator)-(1[5-9]|20|21)\b.*-dev$' | sort -Vr || true); do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      SPIRVLIB_PKG="$pkg"
      break
    fi
  done
  if [ -z "$SPIRVLIB_PKG" ]; then
    cand_base="$(apt-cache policy libllvmspirvlib-dev 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand_base" ] && [ "$cand_base" != "(none)" ]; then
      SPIRVLIB_PKG="libllvmspirvlib-dev"
    fi
  fi
  echo "Using LLVMSPIRVLib package: ${SPIRVLIB_PKG:-none}"

  SPIRVTOOLS_DEV_PKG=""
  for pkg in spirv-tools-dev $(apt-cache pkgnames 2>/dev/null | grep -E '^(spirv-tools|libspirv-tools).*-dev$' | sort -Vr || true); do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      SPIRVTOOLS_DEV_PKG="$pkg"
      break
    fi
  done
  echo "Using SPIRV-Tools dev package: ${SPIRVTOOLS_DEV_PKG:-none}"

  CLANG_VER_PKG=""
  for pkg in libclang-21-dev $(apt-cache pkgnames '^libclang-(1[5-9]|20|21)-dev$' 2>/dev/null | sort -Vr || true); do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      CLANG_VER_PKG="$pkg"
      break
    fi
  done
  echo "Using versioned libclang dev package: ${CLANG_VER_PKG:-none}"

  CLANG_CPP_VER_PKG=""
  for pkg in libclang-cpp21-dev $(apt-cache pkgnames '^libclang-cpp(1[5-9]|20|21)-dev$' 2>/dev/null | sort -Vr || true); do
    cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' || true)"
    if [ -n "$cand" ] && [ "$cand" != "(none)" ]; then
      CLANG_CPP_VER_PKG="$pkg"
      break
    fi
  done
  echo "Using versioned libclang-cpp dev package: ${CLANG_CPP_VER_PKG:-none}"

  sudo apt-get remove -y libllvmspirvlib-22-dev 2>/dev/null || true

  sudo apt-get install -y \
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
    llvm \
    llvm-dev \
    libclang-dev \
    libclang-cpp-dev \
    ${CLANG_VER_PKG:+$CLANG_VER_PKG} \
    ${CLANG_CPP_VER_PKG:+$CLANG_CPP_VER_PKG} \
    ${LIBCLC_PKG:+$LIBCLC_PKG} \
    ${SPIRVLIB_PKG:+$SPIRVLIB_PKG} \
    ${SPIRVTOOLS_DEV_PKG:+$SPIRVTOOLS_DEV_PKG}
fi

if command -v pip3 >/dev/null 2>&1; then
  pip3 install --break-system-packages meson mako pyyaml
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

LLVM_CONFIG_BIN="$(command -v llvm-config || true)"
if [ -z "$LLVM_CONFIG_BIN" ]; then
  LLVM_CONFIG_BIN="$(find /usr/bin -name 'llvm-config*' | sort -V | tail -n 1 || true)"
fi

HOST_PC_DIRS="/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/pkgconfig:/usr/share/pkgconfig"

cat <<EOF > "$PKG_WRAPPER"
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_LIBDIR="$SYSROOT/lib/aarch64-linux-android/pkgconfig:$SYSROOT/lib/pkgconfig:$HOST_PC_DIRS"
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
llvm-config = '${LLVM_CONFIG_BIN:-llvm-config}'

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
  SRC_DIR="mesa"
fi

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
  -Dmesa-clc=auto \
  -Dglx=disabled \
  -Degl=disabled \
  -Dgbm=disabled

ninja -C build-android

echo "==> Collecting artifacts into dist/..."
mkdir -p dist
rm -f dist/*
find build-android -name "libvulkan_panfrost.so" -exec cp {} dist/ \;
find build-android -name "*panfrost*icd*.json" -exec cp {} dist/ \;
ls -lh dist/
