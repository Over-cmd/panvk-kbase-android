#!/usr/bin/env bash
set -euo pipefail

export GIT_TERMINAL_PROMPT=0

NDK="${NDK:-/usr/local/lib/android/sdk/ndk/29.0.14206865}"
API="${API:-29}"
SYSROOT="${SYSROOT:-/tmp/android-sysroot}"
SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/usr/local/lib/android/sdk}}"
PLATFORMS="${PLATFORMS:-android,x11}"
XORG_DEPS_DIR="${XORG_DEPS_DIR:-/tmp/xorg-aarch64-src}"
TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
TARGET="aarch64-linux-android${API}"
CROSS_FILE="/tmp/android-aarch64.ini"
PKG_WRAPPER="/tmp/aarch64-linux-android-pkg-config"

export CC="$TOOLCHAIN/bin/${TARGET}-clang"
export CXX="$TOOLCHAIN/bin/${TARGET}-clang++"
export AR="$TOOLCHAIN/bin/llvm-ar"
export RANLIB="$TOOLCHAIN/bin/llvm-ranlib"
export STRIP="$TOOLCHAIN/bin/llvm-strip"
export LD="$TOOLCHAIN/bin/ld.lld"

echo "==> Installing system & Python dependencies..."
if command -v apt-get >/dev/null 2>&1; then
  sudo apt-get update
  sudo apt-get install -y \
    build-essential \
    ninja-build \
    python3-pip \
    python3-setuptools \
    python3-wheel \
    pkg-config \
    gettext \
    glslang-tools \
    spirv-tools \
    flex \
    bison \
    git \
    cmake \
    unzip \
    curl \
    libelf-dev \
    llvm \
    llvm-dev \
    libclang-dev \
    libclang-cpp-dev \
    autoconf \
    automake \
    libtool \
    xutils-dev \
    x11proto-dev \
    xorg-sgml-doctools \
    python3-xcbgen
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

[ -x "$CC" ] || { echo "ERROR: Missing compiler $CC"; exit 1; }
[ -x "$CXX" ] || { echo "ERROR: Missing compiler $CXX"; exit 1; }

mkdir -p "$SYSROOT/lib/aarch64-linux-android" "$SYSROOT/lib/aarch64-linux-android/pkgconfig" "$SYSROOT/lib/pkgconfig" "$SYSROOT/share/pkgconfig" "$SYSROOT/share/aclocal" "$SYSROOT/include"

# Bionic includes pthread in libc; provide stub libpthread so -lpthread succeeds in autotools builds
"$AR" rcs "$SYSROOT/lib/libpthread.a"
"$CC" -shared -Wl,-soname,libpthread.so -x c - -o "$SYSROOT/lib/libpthread.so" <<'EOF'
void __android_pthread_stub(void) {}
EOF
cp -f "$SYSROOT/lib/libpthread.a" "$SYSROOT/lib/libpthread.so" "$SYSROOT/lib/aarch64-linux-android/"

# Android Bionic lacks glibc's <values.h>; provide compatibility header for libxshmfence
cat <<'EOF' > "$SYSROOT/include/values.h"
#ifndef _ANDROID_VALUES_H_COMPAT
#define _ANDROID_VALUES_H_COMPAT

#include <limits.h>

#ifndef BITSPERBYTE
#define BITSPERBYTE CHAR_BIT
#endif
#ifndef CHARBITS
#define CHARBITS (sizeof(char) * CHAR_BIT)
#endif
#ifndef SHORTBITS
#define SHORTBITS (sizeof(short) * CHAR_BIT)
#endif
#ifndef INTBITS
#define INTBITS (sizeof(int) * CHAR_BIT)
#endif
#ifndef LONGBITS
#define LONGBITS (sizeof(long) * CHAR_BIT)
#endif
#ifndef MAXINT
#define MAXINT INT_MAX
#endif
#ifndef MININT
#define MININT INT_MIN
#endif
#ifndef MAXLONG
#define MAXLONG LONG_MAX
#endif
#ifndef MINLONG
#define MINLONG LONG_MIN
#endif

#endif
EOF

TARGET_PC_DIRS="$SYSROOT/lib/aarch64-linux-android/pkgconfig:$SYSROOT/lib/pkgconfig:$SYSROOT/share/pkgconfig"

cat <<EOF > "$PKG_WRAPPER"
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_LIBDIR="$TARGET_PC_DIRS"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
exec pkg-config "\$@"
EOF
chmod +x "$PKG_WRAPPER"

cat <<EOF > "$CROSS_FILE"
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
strip = '$STRIP'
pkg-config = '$PKG_WRAPPER'

[built-in options]
c_args = ['--sysroot=$TOOLCHAIN/sysroot', '-I$SYSROOT/include']
cpp_args = ['--sysroot=$TOOLCHAIN/sysroot', '-I$SYSROOT/include']
c_link_args = ['--sysroot=$TOOLCHAIN/sysroot', '-L$SYSROOT/lib']
cpp_link_args = ['--sysroot=$TOOLCHAIN/sysroot', '-L$SYSROOT/lib']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8-a'
endian = 'little'
EOF

export PKG_CONFIG="$PKG_WRAPPER"
export PKG_CONFIG_LIBDIR="$TARGET_PC_DIRS"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
export ACLOCAL_PATH="$SYSROOT/share/aclocal:/usr/share/aclocal"
export ACLOCAL="aclocal -I $SYSROOT/share/aclocal -I /usr/share/aclocal"
export CPPFLAGS="--sysroot=$TOOLCHAIN/sysroot -I$SYSROOT/include"
export CFLAGS="--sysroot=$TOOLCHAIN/sysroot -I$SYSROOT/include"
export CXXFLAGS="--sysroot=$TOOLCHAIN/sysroot -I$SYSROOT/include"
export LDFLAGS="--sysroot=$TOOLCHAIN/sysroot -L$SYSROOT/lib"

echo "==> Building & verifying libdrm for Android arm64..."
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
"$PKG_WRAPPER" --exists libdrm || { echo "ERROR: libdrm not installed in $SYSROOT"; exit 1; }

sync_pc_files() {
  mkdir -p "$SYSROOT/lib/aarch64-linux-android/pkgconfig"
  cp -rn "$SYSROOT/lib/pkgconfig/"*.pc "$SYSROOT/lib/aarch64-linux-android/pkgconfig/" 2>/dev/null || true
  cp -rn "$SYSROOT/share/pkgconfig/"*.pc "$SYSROOT/lib/aarch64-linux-android/pkgconfig/" 2>/dev/null || true
}

build_autotools_dep() {
  local name="$1"
  local url="$2"
  local pc_check="$3"
  shift 3
  local src_dir="$XORG_DEPS_DIR/$name"

  echo "==> Building $name ($pc_check) into $SYSROOT..."
  if [ ! -d "$src_dir/.git" ]; then
    rm -rf "$src_dir"
    git clone --depth 1 --recurse-submodules --shallow-submodules "$url" "$src_dir"
  fi
  pushd "$src_dir" >/dev/null
  git submodule update --init --recursive --depth 1 2>/dev/null || git submodule update --init --recursive 2>/dev/null || true
  git clean -fdx >/dev/null 2>&1 || true
  mkdir -p m4
  if [ -x "./autogen.sh" ]; then
    NOCONFIGURE=1 ./autogen.sh
  elif [ -f "./configure.ac" ]; then
    autoreconf -fiv
  fi
  ./configure \
    --host=aarch64-linux-android \
    --prefix="$SYSROOT" \
    --enable-shared \
    --disable-static \
    "$@"
  make -j"$(nproc)"
  make install
  popd >/dev/null

  sync_pc_files
  if [ -n "$pc_check" ]; then
    "$PKG_WRAPPER" --exists "$pc_check" || {
      echo "ERROR: Package '$pc_check' not found in pkg-config after installing $name"
      exit 1
    }
  fi
}

echo "==> Building X11 & XCB dependencies for Android arm64 into $SYSROOT..."
mkdir -p "$XORG_DEPS_DIR"

# 1. Macros y protocolos base
build_autotools_dep "util-macros" "https://gitlab.freedesktop.org/xorg/util/macros.git" "xorg-macros"
build_autotools_dep "xorgproto" "https://gitlab.freedesktop.org/xorg/proto/xorgproto.git" "xproto"
build_autotools_dep "xcb-proto" "https://gitlab.freedesktop.org/xorg/proto/xcbproto.git" "xcb-proto"
build_autotools_dep "libxtrans" "https://gitlab.freedesktop.org/xorg/lib/libxtrans.git" "xtrans"

# 2. libXau y libXdmcp ANTES de libxcb
build_autotools_dep "libXau" "https://gitlab.freedesktop.org/xorg/lib/libxau.git" "xau"
build_autotools_dep "libXdmcp" "https://gitlab.freedesktop.org/xorg/lib/libxdmcp.git" "xdmcp"
build_autotools_dep "libxcb" "https://gitlab.freedesktop.org/xorg/lib/libxcb.git" "xcb xcb-dri3 xcb-present xcb-randr xcb-xfixes xcb-sync xcb-shm" --enable-xkb --disable-xevie --disable-xprint

# 3. Librerías X11, extensiones y utilidades XCB
build_autotools_dep "libX11" "https://gitlab.freedesktop.org/xorg/lib/libx11.git" "x11 x11-xcb" --enable-malloc0returnsnull=yes --disable-specs
build_autotools_dep "libXext" "https://gitlab.freedesktop.org/xorg/lib/libxext.git" "xext" --disable-specs
build_autotools_dep "libXfixes" "https://gitlab.freedesktop.org/xorg/lib/libxfixes.git" "xfixes" --disable-specs
build_autotools_dep "libXrender" "https://gitlab.freedesktop.org/xorg/lib/libxrender.git" "xrender"
build_autotools_dep "libXrandr" "https://gitlab.freedesktop.org/xorg/lib/libxrandr.git" "xrandr" --disable-specs
build_autotools_dep "xcb-util-keysyms" "https://github.com/gitlab-freedesktop-mirrors/libxcb-keysyms.git" "xcb-keysyms"
build_autotools_dep "libxshmfence" "https://gitlab.freedesktop.org/xorg/lib/libxshmfence.git" "xshmfence"

SRC_DIR="."
if [ -d "mesa/src" ]; then
  SRC_DIR="mesa"
fi

echo "==> Building host tools (mesa_clc, vtn_bindgen2, panfrost_compile)..."
rm -rf /tmp/build-host
(
  export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"
  export CC="/usr/bin/gcc"
  export CXX="/usr/bin/g++"
  export AR="/usr/bin/ar"
  export LD="/usr/bin/ld"
  export PKG_CONFIG="/usr/bin/pkg-config"
  unset PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR CPPFLAGS CFLAGS CXXFLAGS LDFLAGS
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
)

export PATH="/tmp/build-host/src/compiler/clc:/tmp/build-host/src/compiler/spirv:/tmp/build-host/src/panfrost/clc:$PATH"
command -v mesa_clc >/dev/null || { echo "ERROR: mesa_clc missing"; exit 1; }
command -v vtn_bindgen2 >/dev/null || { echo "ERROR: vtn_bindgen2 missing"; exit 1; }
command -v panfrost_compile >/dev/null || { echo "ERROR: panfrost_compile missing"; exit 1; }

echo "==> Building Mesa PanVK (Mali-G52 / kbase) for Android arm64 with platforms=$PLATFORMS..."
rm -rf build-android
meson setup build-android "$SRC_DIR" \
  --cross-file "$CROSS_FILE" \
  -Dbuildtype=release \
  -Dplatforms="$PLATFORMS" \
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
  -Dglx=disabled \
  -Degl=disabled \
  -Dgbm=disabled

echo "==> Verifying HAVE_PAN_KMOD_KBASE in build.ninja..."
grep -q "HAVE_PAN_KMOD_KBASE" build-android/build.ninja
echo "HAVE_PAN_KMOD_KBASE confirmed in build-android/build.ninja"

ninja -C build-android

echo "==> Collecting & verifying artifacts into dist/..."
mkdir -p dist
rm -f dist/*
find build-android -name "libvulkan_panfrost.so" -exec cp {} dist/ \;
find build-android -name "*panfrost*icd*.json" -exec cp {} dist/ \;
[ -s "dist/libvulkan_panfrost.so" ] || { echo "ERROR: dist/libvulkan_panfrost.so missing or empty"; exit 1; }
ls -lh dist/
