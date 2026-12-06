#!/usr/bin/env bash
set -euo pipefail

export GIT_TERMINAL_PROMPT=0

NDK="${NDK:-/usr/local/lib/android/sdk/ndk/29.0.14206865}"
API="${API:-29}"
SYSROOT="${SYSROOT:-/tmp/android-sysroot}"
SDK_ROOT="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-/usr/local/lib/android/sdk}}"
PLATFORMS="${PLATFORMS:-android}"
XORG_DEPS_DIR="${XORG_DEPS_DIR:-/tmp/xorg-aarch64-src}"
MAPPER4_PREBUILT_DIR="${MAPPER4_PREBUILT_DIR:-$PWD/prebuilt}"
MAPPER4_PREBUILT_URL="${MAPPER4_PREBUILT_URL:-}"
TOOLCHAIN="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
TARGET="aarch64-linux-android${API}"
CROSS_FILE="/tmp/android-aarch64.ini"
PKG_WRAPPER="/tmp/aarch64-linux-android-pkg-config"

ANDROID_CC="$TOOLCHAIN/bin/${TARGET}-clang"
ANDROID_CXX="$TOOLCHAIN/bin/${TARGET}-clang++"
ANDROID_AR="$TOOLCHAIN/bin/llvm-ar"
ANDROID_RANLIB="$TOOLCHAIN/bin/llvm-ranlib"
ANDROID_STRIP="$TOOLCHAIN/bin/llvm-strip"
ANDROID_LD="$TOOLCHAIN/bin/ld.lld"

has_platform() {
  case ",$PLATFORMS," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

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

  X11_HOST_PKGS=""
  if has_platform "x11"; then
    X11_HOST_PKGS="xutils-dev x11proto-dev xorg-sgml-doctools python3-xcbgen"
  fi

  echo "Detected optional host LLVM/SPIR-V packages:${HOST_EXTRA_PKGS:- none}"
  echo "Detected SPIRV-Tools dev package: ${SPIRVTOOLS_DEV_PKG:-none}"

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
    autoconf \
    automake \
    libtool \
    ${X11_HOST_PKGS} \
    ${HOST_EXTRA_PKGS} \
    ${SPIRVTOOLS_DEV_PKG:+$SPIRVTOOLS_DEV_PKG}
fi

if ! PKG_CONFIG_PATH="/usr/lib/llvm-22/lib/pkgconfig:/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}" pkg-config --exists SPIRV-Tools 2>/dev/null; then
  echo "==> Building real SPIRV-Headers and SPIRV-Tools from Khronos for host..."
  rm -rf /tmp/SPIRV-Headers-src /tmp/build-spirv-headers /tmp/SPIRV-Tools-src /tmp/build-spirv-tools
  git clone --depth 1 https://github.com/KhronosGroup/SPIRV-Headers.git /tmp/SPIRV-Headers-src
  cmake -G Ninja -S /tmp/SPIRV-Headers-src -B /tmp/build-spirv-headers \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local
  ninja -C /tmp/build-spirv-headers
  sudo ninja -C /tmp/build-spirv-headers install

  git clone --depth 1 https://github.com/KhronosGroup/SPIRV-Tools.git /tmp/SPIRV-Tools-src
  cmake -G Ninja -S /tmp/SPIRV-Tools-src -B /tmp/build-spirv-tools \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DSPIRV-Headers_SOURCE_DIR=/tmp/SPIRV-Headers-src \
    -DSPIRV_SKIP_TESTS=ON \
    -DSPIRV_WERROR=OFF
  ninja -C /tmp/build-spirv-tools
  sudo ninja -C /tmp/build-spirv-tools install
  sudo ldconfig 2>/dev/null || true
fi

if ! PKG_CONFIG_PATH="/usr/lib/llvm-22/lib/pkgconfig:/usr/local/lib/pkgconfig:${PKG_CONFIG_PATH:-}" pkg-config --exists LLVMSPIRVLib 2>/dev/null; then
  echo "==> Building SPIRV-LLVM-Translator (LLVMSPIRVLib) from source for host..."
  LLVM_DIR_CMAKE="$(llvm-config-22 --cmakedir)"
  rm -rf /tmp/SPIRV-LLVM-Translator-src /tmp/build-spirv-llvm-translator
  git clone --depth 1 -b llvm_release_220 https://github.com/KhronosGroup/SPIRV-LLVM-Translator.git /tmp/SPIRV-LLVM-Translator-src || \
    git clone --depth 1 https://github.com/KhronosGroup/SPIRV-LLVM-Translator.git /tmp/SPIRV-LLVM-Translator-src
  cmake -G Ninja -S /tmp/SPIRV-LLVM-Translator-src -B /tmp/build-spirv-llvm-translator \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/usr/local \
    -DLLVM_DIR="$LLVM_DIR_CMAKE" \
    -DLLVM_SPIRV_BUILD_EXTERNAL=YES \
    -DBUILD_SHARED_LIBS=ON
  ninja -C /tmp/build-spirv-llvm-translator
  sudo ninja -C /tmp/build-spirv-llvm-translator install
  sudo ldconfig 2>/dev/null || true
fi

if command -v pip3 >/dev/null 2>&1; then
  pip3 install --break-system-packages meson mako pyyaml packaging
fi

export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"
MESON_BIN="$(command -v meson || find / -name "meson" -type f -executable 2>/dev/null | head -n 1 || true)"
[ -n "$MESON_BIN" ] && [ -x "$MESON_BIN" ] || { echo "ERROR: meson executable not found"; exit 1; }
MESON_DIR="$(dirname "$MESON_BIN")"
HOST_PATH="$MESON_DIR:$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
HOST_PKG_CONFIG_PATH="/usr/lib/llvm-22/lib/pkgconfig:/usr/local/lib/pkgconfig:/usr/local/lib/x86_64-linux-gnu/pkgconfig:/usr/local/share/pkgconfig"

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

[ -x "$ANDROID_CC" ] || { echo "ERROR: Missing compiler $ANDROID_CC"; exit 1; }
[ -x "$ANDROID_CXX" ] || { echo "ERROR: Missing compiler $ANDROID_CXX"; exit 1; }

SRC_DIR="."
if [ -d "mesa/src" ]; then
  SRC_DIR="mesa"
fi

echo "==> Building native host tools (mesa_clc, vtn_bindgen2, panfrost_compile)..."
rm -rf /tmp/build-host
env -i \
  PATH="$HOST_PATH" \
  CC="/usr/bin/gcc" \
  CXX="/usr/bin/g++" \
  AR="/usr/bin/ar" \
  LD="/usr/bin/ld" \
  PKG_CONFIG="/usr/bin/pkg-config" \
  PKG_CONFIG_PATH="$HOST_PKG_CONFIG_PATH" \
  CMAKE_PREFIX_PATH="/usr/local:/usr/lib/llvm-22" \
  "$MESON_BIN" setup /tmp/build-host "$SRC_DIR" \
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

env -i \
  PATH="$HOST_PATH" \
  PKG_CONFIG_PATH="$HOST_PKG_CONFIG_PATH" \
  CMAKE_PREFIX_PATH="/usr/local:/usr/lib/llvm-22" \
  ninja -C /tmp/build-host \
    src/compiler/clc/mesa_clc \
    src/compiler/spirv/vtn_bindgen2 \
    src/panfrost/clc/panfrost_compile

export PATH="/tmp/build-host/src/compiler/clc:/tmp/build-host/src/compiler/spirv:/tmp/build-host/src/panfrost/clc:$HOST_PATH"

mkdir -p "$SYSROOT/lib/aarch64-linux-android/pkgconfig" "$SYSROOT/lib/pkgconfig" "$SYSROOT/share/pkgconfig" "$SYSROOT/share/aclocal" "$SYSROOT/include" "$SYSROOT/include/cutils" "$SYSROOT/include/hardware" "$SYSROOT/include/system" "$SYSROOT/include/vndk"

sync_pc_files() {
  mkdir -p "$SYSROOT/lib/aarch64-linux-android/pkgconfig"
  cp -rn "$SYSROOT/lib/pkgconfig/"*.pc "$SYSROOT/lib/aarch64-linux-android/pkgconfig/" 2>/dev/null || true
  cp -rn "$SYSROOT/share/pkgconfig/"*.pc "$SYSROOT/lib/aarch64-linux-android/pkgconfig/" 2>/dev/null || true
}

# Android Bionic includes pthread and rt functions in libc; provide stubs so -lpthread and -lrt resolve
"$ANDROID_AR" rcs "$SYSROOT/lib/libpthread.a"
"$ANDROID_CC" --sysroot="$TOOLCHAIN/sysroot" -shared -Wl,-soname,libpthread.so -x c - -o "$SYSROOT/lib/libpthread.so" <<'EOF'
void __android_pthread_noop(void) {}
EOF
cp -f "$SYSROOT/lib/libpthread.a" "$SYSROOT/lib/libpthread.so" "$SYSROOT/lib/aarch64-linux-android/"

"$ANDROID_AR" rcs "$SYSROOT/lib/librt.a"
"$ANDROID_CC" --sysroot="$TOOLCHAIN/sysroot" -shared -Wl,-soname,librt.so -x c - -o "$SYSROOT/lib/librt.so" <<'EOF'
void __android_rt_noop(void) {}
EOF
cp -f "$SYSROOT/lib/librt.a" "$SYSROOT/lib/librt.so" "$SYSROOT/lib/aarch64-linux-android/"

# Android Bionic lacks pthread cancellation APIs used by wsi_common_display.c
cat <<'EOF' > "$SYSROOT/include/pthread.h"
#ifndef _ANDROID_PTHREAD_CANCEL_COMPAT_H
#define _ANDROID_PTHREAD_CANCEL_COMPAT_H

#include_next <pthread.h>

#ifndef PTHREAD_CANCEL_ENABLE
#define PTHREAD_CANCEL_ENABLE 0
#endif
#ifndef PTHREAD_CANCEL_DISABLE
#define PTHREAD_CANCEL_DISABLE 1
#endif
#ifndef PTHREAD_CANCEL_DEFERRED
#define PTHREAD_CANCEL_DEFERRED 0
#endif
#ifndef PTHREAD_CANCEL_ASYNCHRONOUS
#define PTHREAD_CANCEL_ASYNCHRONOUS 1
#endif

static inline int pthread_setcanceltype(int type, int *oldtype) {
    (void)type;
    if (oldtype) {
        *oldtype = PTHREAD_CANCEL_DEFERRED;
    }
    return 0;
}

static inline int pthread_cancel(pthread_t thread) {
    (void)thread;
    return 0;
}

#endif
EOF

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

# Android NDK lacks AOSP <cutils/native_handle.h>; provide compatibility header for vk_android_native_buffer.h
cat <<'EOF' > "$SYSROOT/include/cutils/native_handle.h"
#ifndef _ANDROID_CUTILS_NATIVE_HANDLE_COMPAT_H
#define _ANDROID_CUTILS_NATIVE_HANDLE_COMPAT_H

#include <stdlib.h>
#include <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct native_handle {
    int version;
    int numFds;
    int numInts;
    int data[0];
} native_handle_t;

typedef const native_handle_t* buffer_handle_t;

static inline native_handle_t* native_handle_create(int numFds, int numInts) {
    if (numFds < 0 || numInts < 0) {
        return NULL;
    }
    size_t extra = (size_t)numFds + (size_t)numInts;
    native_handle_t* h = (native_handle_t*)calloc(1, sizeof(native_handle_t) + extra * sizeof(int));
    if (!h) {
        return NULL;
    }
    h->version = sizeof(native_handle_t);
    h->numFds = numFds;
    h->numInts = numInts;
    return h;
}

static inline int native_handle_close(const native_handle_t* h) {
    if (!h) {
        return 0;
    }
    for (int i = 0; i < h->numFds; i++) {
        if (h->data[i] >= 0) {
            close(h->data[i]);
        }
    }
    return 0;
}

static inline int native_handle_delete(native_handle_t* h) {
    if (!h) {
        return 0;
    }
    free(h);
    return 0;
}

#ifdef __cplusplus
}
#endif

#endif
EOF

# Fallback <vndk/hardware_buffer.h> wrapping NDK <android/hardware_buffer.h>
cat <<'EOF' > "$SYSROOT/include/vndk/hardware_buffer.h"
#ifndef _ANDROID_VNDK_HARDWARE_BUFFER_COMPAT_H
#define _ANDROID_VNDK_HARDWARE_BUFFER_COMPAT_H

#include <android/hardware_buffer.h>
#include <cutils/native_handle.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifndef AHARDWAREBUFFER_FORMAT_B8G8R8A8_UNORM
#define AHARDWAREBUFFER_FORMAT_B8G8R8A8_UNORM 5
#endif
#ifndef AHARDWAREBUFFER_FORMAT_Y8
#define AHARDWAREBUFFER_FORMAT_Y8 0x20203859
#endif
#ifndef AHARDWAREBUFFER_FORMAT_Y16
#define AHARDWAREBUFFER_FORMAT_Y16 0x20363159
#endif
#ifndef AHARDWAREBUFFER_FORMAT_Y8Cb8Cr8_420
#define AHARDWAREBUFFER_FORMAT_Y8Cb8Cr8_420 0x23
#endif
#ifndef AHARDWAREBUFFER_FORMAT_YCbCr_420_888
#define AHARDWAREBUFFER_FORMAT_YCbCr_420_888 0x23
#endif
#ifndef AHARDWAREBUFFER_FORMAT_YV12
#define AHARDWAREBUFFER_FORMAT_YV12 0x32315659
#endif

enum {
    AHARDWAREBUFFER_CREATE_FROM_HANDLE_METHOD_REGISTER = 1,
    AHARDWAREBUFFER_CREATE_FROM_HANDLE_METHOD_CLONE = 2,
};

const native_handle_t *AHardwareBuffer_getNativeHandle(
    const AHardwareBuffer *buffer);

int AHardwareBuffer_createFromHandle(
    const AHardwareBuffer_Desc *desc,
    const native_handle_t *handle,
    int32_t method,
    AHardwareBuffer **outBuffer);

#ifdef __cplusplus
}
#endif

#endif
EOF

# Android NDK lacks libsync's sync_wait() and sync_merge(); provide compatibility in <sync.h> and <libsync.h>
cat <<'EOF' > "$SYSROOT/include/sync.h"
#ifndef _ANDROID_SYNC_WAIT_COMPAT_H
#define _ANDROID_SYNC_WAIT_COMPAT_H

#include <errno.h>
#include <linux/sync_file.h>
#include <poll.h>
#include <string.h>
#include <sys/ioctl.h>

#ifdef __cplusplus
extern "C" {
#endif

static inline int sync_wait(int fd, int timeout_ms) {
    struct pollfd pfd;
    int ret;

    if (fd < 0) {
        errno = EBADF;
        return -1;
    }

    pfd.fd = fd;
    pfd.events = POLLIN;
    pfd.revents = 0;

    do {
        ret = poll(&pfd, 1, timeout_ms);
    } while (ret < 0 && errno == EINTR);

    if (ret == 0) {
        errno = ETIME;
        return -1;
    }
    if (ret < 0) {
        return -1;
    }
    if (pfd.revents & POLLNVAL) {
        errno = EBADF;
        return -1;
    }
    if (pfd.revents & POLLERR) {
        errno = EIO;
        return -1;
    }
    return 0;
}

static inline int sync_merge(const char *name, int fd1, int fd2) {
    struct sync_merge_data data;
    int ret;

    if (fd1 < 0 || fd2 < 0) {
        errno = EBADF;
        return -1;
    }

    memset(&data, 0, sizeof(data));
    data.fd2 = fd2;
    if (name) {
        strncpy(data.name, name, sizeof(data.name) - 1);
    }

    do {
        ret = ioctl(fd1, SYNC_IOC_MERGE, &data);
    } while (ret < 0 && errno == EINTR);

    if (ret < 0) {
        return -1;
    }
    return data.fence;
}

#ifdef __cplusplus
}
#endif

#endif
EOF

cat <<'EOF' > "$SYSROOT/include/libsync.h"
#ifndef _ANDROID_LIBSYNC_COMPAT_H
#define _ANDROID_LIBSYNC_COMPAT_H

#include <sync.h>

#endif
EOF

# Install real prebuilt IMapper4 / HIDL / Gralloc4 / AIDL / cutils / hardware / sync headers & libs if provided
if [ -n "$MAPPER4_PREBUILT_URL" ] && [ -z "$MAPPER4_PREBUILT_DIR" ]; then
  echo "==> Downloading IMapper4 prebuilt bundle from $MAPPER4_PREBUILT_URL..."
  MAPPER4_PREBUILT_DIR="/tmp/mapper4-prebuilt"
  rm -rf "$MAPPER4_PREBUILT_DIR" /tmp/mapper4-bundle.tar.gz
  curl -fsSL "$MAPPER4_PREBUILT_URL" -o /tmp/mapper4-bundle.tar.gz
  mkdir -p "$MAPPER4_PREBUILT_DIR"
  tar -xzf /tmp/mapper4-bundle.tar.gz -C "$MAPPER4_PREBUILT_DIR"
fi

if [ -n "$MAPPER4_PREBUILT_DIR" ] && [ -d "$MAPPER4_PREBUILT_DIR" ]; then
  echo "==> Installing IMapper4 prebuilt headers & libs from $MAPPER4_PREBUILT_DIR into $SYSROOT..."
  if [ -d "$MAPPER4_PREBUILT_DIR/include" ]; then
    cp -rn "$MAPPER4_PREBUILT_DIR/include/"* "$SYSROOT/include/"
  fi
  if [ -d "$MAPPER4_PREBUILT_DIR/lib" ]; then
    cp -rn "$MAPPER4_PREBUILT_DIR/lib/"* "$SYSROOT/lib/"
    cp -rn "$MAPPER4_PREBUILT_DIR/lib/"*.so* "$SYSROOT/lib/aarch64-linux-android/" 2>/dev/null || true
  fi
  if [ -d "$MAPPER4_PREBUILT_DIR/pkgconfig" ]; then
    cp -rn "$MAPPER4_PREBUILT_DIR/pkgconfig/"* "$SYSROOT/lib/pkgconfig/"
  fi
fi

# Fallback libcutils stub + .pc ONLY if libcutils.so is not already provided in $SYSROOT/lib
if [ ! -e "$SYSROOT/lib/libcutils.so" ]; then
  "$ANDROID_AR" rcs "$SYSROOT/lib/libcutils.a"
  "$ANDROID_CC" --sysroot="$TOOLCHAIN/sysroot" -I"$SYSROOT/include" -shared -Wl,-soname,libcutils.so -x c - -o "$SYSROOT/lib/libcutils.so" <<'EOF'
#include <cutils/native_handle.h>
void __android_cutils_stub(void) {}
EOF
  cp -f "$SYSROOT/lib/libcutils.a" "$SYSROOT/lib/libcutils.so" "$SYSROOT/lib/aarch64-linux-android/"
fi

if [ ! -f "$SYSROOT/lib/pkgconfig/cutils.pc" ]; then
  cat <<EOF > "$SYSROOT/lib/pkgconfig/cutils.pc"
prefix=$SYSROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: cutils
Description: Android libcutils library for cross-build
Version: 1.0
Libs: -L\${libdir} -lcutils
Cflags: -I\${includedir}
EOF
fi

# Fallback <system/graphics.h> with HAL_PIXEL_FORMAT_* constants required by u_gralloc_internal.c
if [ ! -f "$SYSROOT/include/system/graphics.h" ]; then
  cat <<'EOF' > "$SYSROOT/include/system/graphics.h"
#ifndef _ANDROID_SYSTEM_GRAPHICS_COMPAT_H
#define _ANDROID_SYSTEM_GRAPHICS_COMPAT_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    HAL_PIXEL_FORMAT_RGBA_8888          = 1,
    HAL_PIXEL_FORMAT_RGBX_8888          = 2,
    HAL_PIXEL_FORMAT_RGB_888            = 3,
    HAL_PIXEL_FORMAT_RGB_565            = 4,
    HAL_PIXEL_FORMAT_BGRA_8888          = 5,
    HAL_PIXEL_FORMAT_RGBA_5551          = 6,
    HAL_PIXEL_FORMAT_RGBA_4444          = 7,
    HAL_PIXEL_FORMAT_RGBA_1010102       = 0x2b,
    HAL_PIXEL_FORMAT_RGBA_FP16          = 0x16,
    HAL_PIXEL_FORMAT_RGBA_16161616      = 0x3a,
    HAL_PIXEL_FORMAT_R_8                = 0x38,
    HAL_PIXEL_FORMAT_RG_88              = 0x39,
    HAL_PIXEL_FORMAT_BLOB               = 0x22,
    HAL_PIXEL_FORMAT_IMPLEMENTATION_DEFINED = 0x22,
    HAL_PIXEL_FORMAT_YCBCR_420_888      = 0x23,
    HAL_PIXEL_FORMAT_YCBCR_422_888      = 0x27,
    HAL_PIXEL_FORMAT_YCBCR_444_888      = 0x28,
    HAL_PIXEL_FORMAT_FLEX_RGB_888       = 0x29,
    HAL_PIXEL_FORMAT_FLEX_RGBA_8888     = 0x2a,
    HAL_PIXEL_FORMAT_YCBCR_422_SP       = 0x10,
    HAL_PIXEL_FORMAT_YCRCB_420_SP       = 0x11,
    HAL_PIXEL_FORMAT_YCBCR_422_I        = 0x14,
    HAL_PIXEL_FORMAT_YCBCR_P010         = 0x36,
    HAL_PIXEL_FORMAT_YCBCR_420_P010     = 0x36,
    HAL_PIXEL_FORMAT_Y16                = 0x20363159,
    HAL_PIXEL_FORMAT_Y8                 = 0x20203859,
    HAL_PIXEL_FORMAT_RAW16              = 0x20,
    HAL_PIXEL_FORMAT_RAW12              = 0x25,
    HAL_PIXEL_FORMAT_RAW10              = 0x26,
    HAL_PIXEL_FORMAT_RAW_OPAQUE         = 0x24,
    HAL_PIXEL_FORMAT_DEPTH_16           = 0x30,
    HAL_PIXEL_FORMAT_DEPTH_24           = 0x31,
    HAL_PIXEL_FORMAT_DEPTH_24_STENCIL_8 = 0x2d,
    HAL_PIXEL_FORMAT_DEPTH_32F          = 0x32,
    HAL_PIXEL_FORMAT_DEPTH_32F_STENCIL_8 = 0x33,
    HAL_PIXEL_FORMAT_STENCIL_8          = 0x35,
} android_pixel_format_t;

#ifndef HAL_PIXEL_FORMAT_YCbCr_420_888
#define HAL_PIXEL_FORMAT_YCbCr_420_888 0x23
#endif

#ifndef HAL_PIXEL_FORMAT_YV12
#define HAL_PIXEL_FORMAT_YV12 0x32315659
#endif

typedef enum {
    HAL_DATASPACE_UNKNOWN               = 0x0,
    HAL_DATASPACE_SRGB                  = 0x08c10000,
    HAL_DATASPACE_V0_SRGB               = 0x08c10000,
    HAL_DATASPACE_V0_SCRGB              = 0x04010000,
    HAL_DATASPACE_DISPLAY_P3            = 0x08c20000,
    HAL_DATASPACE_V0_P3                 = 0x08c20000,
    HAL_DATASPACE_JFIF                  = 0x08c10000,
    HAL_DATASPACE_BT601_525             = 0x09020000,
    HAL_DATASPACE_BT601_625             = 0x09040000,
    HAL_DATASPACE_BT709                 = 0x09010000,
    HAL_DATASPACE_BT2020                = 0x09060000,
    HAL_DATASPACE_BT2020_PQ             = 0x0a860000,
    HAL_DATASPACE_BT2020_HLG            = 0x0b060000,
} android_dataspace_t;

typedef enum {
    HAL_COLOR_MODE_NATIVE               = 0,
    HAL_COLOR_MODE_STANDARD_BT601_625   = 1,
    HAL_COLOR_MODE_STANDARD_BT601_525   = 2,
    HAL_COLOR_MODE_STANDARD_BT709       = 3,
    HAL_COLOR_MODE_STANDARD_BT2020      = 4,
    HAL_COLOR_MODE_STANDARD_BT2020_CONSTANT_LUMINANCE = 5,
    HAL_COLOR_MODE_STANDARD_BT470M      = 6,
    HAL_COLOR_MODE_STANDARD_FILM        = 7,
    HAL_COLOR_MODE_LIMITED_BT601_625    = 8,
    HAL_COLOR_MODE_LIMITED_BT601_525    = 9,
    HAL_COLOR_MODE_LIMITED_BT709        = 10,
    HAL_COLOR_MODE_SRGB                 = 7,
    HAL_COLOR_MODE_DISPLAY_P3           = 9,
} android_color_mode_t;

typedef enum {
    HAL_RENDER_INTENT_COLORIMETRIC      = 0,
    HAL_RENDER_INTENT_ENHANCE           = 1,
    HAL_RENDER_INTENT_TONE_MAP_SRGB     = 2,
    HAL_RENDER_INTENT_TONE_MAP_DISPLAY_P3 = 3,
    HAL_RENDER_INTENT_TONE_MAP_ENHANCE  = 4,
} android_render_intent_t;

typedef struct android_ycbcr {
    void *y;
    void *cb;
    void *cr;
    size_t ystride;
    size_t cstride;
    size_t chroma_step;
    uint32_t reserved[8];
} android_ycbcr_t;

#ifdef __cplusplus
}
#endif

#endif
EOF
fi

# Fallback libhardware header + stub + .pc ONLY if not already provided in $SYSROOT
if [ ! -f "$SYSROOT/include/hardware/hardware.h" ]; then
  cat <<'EOF' > "$SYSROOT/include/hardware/hardware.h"
#ifndef _ANDROID_HARDWARE_COMPAT_H
#define _ANDROID_HARDWARE_COMPAT_H

#include <stdint.h>
#include <stdlib.h>
#include <errno.h>
#include <cutils/native_handle.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HARDWARE_MODULE_TAG 0x48574d54
#define HARDWARE_DEVICE_TAG 0x48574454
#define MAKE_HARDWARE_MODULE_ID(maj, min) (((maj) << 8) | ((min) & 0xff))
#define HARDWARE_MODULE_API_VERSION(maj, min) ((((maj) & 0xff) << 8) | ((min) & 0xff))
#define HARDWARE_DEVICE_API_VERSION(maj, min) ((((maj) & 0xff) << 8) | ((min) & 0xff))
#define HARDWARE_MAKE_API_VERSION(maj, min) ((((maj) & 0xff) << 8) | ((min) & 0xff))

struct hw_module_t;
struct hw_device_t;

typedef struct hw_module_methods_t {
    int (*open)(const struct hw_module_t* module, const char* id,
                struct hw_device_t** device);
} hw_module_methods_t;

typedef struct hw_module_t {
    uint32_t tag;
    uint16_t module_api_version;
    uint16_t hal_api_version;
    const char *id;
    const char *name;
    const char *author;
    struct hw_module_methods_t* methods;
    void* dso;
    uint32_t reserved[32 - 7];
} hw_module_t;

typedef struct hw_device_t {
    uint32_t tag;
    uint32_t version;
    struct hw_module_t* module;
    uint32_t reserved[12];
    int (*close)(struct hw_device_t* device);
} hw_device_t;

static inline int hw_get_module(const char *id, const struct hw_module_t **module) {
    (void)id;
    if (module) {
        *module = NULL;
    }
    return -ENODEV;
}

#ifdef __cplusplus
}
#endif

#endif
EOF
fi

# Fallback <hardware/gralloc.h> compatibility header for u_gralloc_internal.c
if [ ! -f "$SYSROOT/include/hardware/gralloc.h" ]; then
  cat <<'EOF' > "$SYSROOT/include/hardware/gralloc.h"
#ifndef _ANDROID_HARDWARE_GRALLOC_COMPAT_H
#define _ANDROID_HARDWARE_GRALLOC_COMPAT_H

#include <stdint.h>
#include <system/graphics.h>
#include <hardware/hardware.h>
#include <cutils/native_handle.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GRALLOC_MODULE_API_VERSION_0_1 HARDWARE_MODULE_API_VERSION(0, 1)
#define GRALLOC_MODULE_API_VERSION_0_2 HARDWARE_MODULE_API_VERSION(0, 2)
#define GRALLOC_MODULE_API_VERSION_0_3 HARDWARE_MODULE_API_VERSION(0, 3)
#define GRALLOC_MODULE_API_VERSION_0_4 HARDWARE_MODULE_API_VERSION(0, 4)

#define GRALLOC_DEVICE_API_VERSION_0_1 HARDWARE_DEVICE_API_VERSION(0, 1)

#define GRALLOC_HARDWARE_MODULE_ID "gralloc"
#define GRALLOC_HARDWARE_GPU0 "gpu0"

enum {
    GRALLOC_USAGE_SW_READ_NEVER         = 0x00000000U,
    GRALLOC_USAGE_SW_READ_RARELY        = 0x00000002U,
    GRALLOC_USAGE_SW_READ_OFTEN         = 0x00000003U,
    GRALLOC_USAGE_SW_READ_MASK          = 0x0000000FU,

    GRALLOC_USAGE_SW_WRITE_NEVER        = 0x00000000U,
    GRALLOC_USAGE_SW_WRITE_RARELY       = 0x00000020U,
    GRALLOC_USAGE_SW_WRITE_OFTEN        = 0x00000030U,
    GRALLOC_USAGE_SW_WRITE_MASK         = 0x000000F0U,

    GRALLOC_USAGE_HW_TEXTURE            = 0x00000100U,
    GRALLOC_USAGE_HW_RENDER             = 0x00000200U,
    GRALLOC_USAGE_HW_2D                 = 0x00000400U,
    GRALLOC_USAGE_HW_COMPOSER           = 0x00000800U,
    GRALLOC_USAGE_HW_FB                 = 0x00001000U,
    GRALLOC_USAGE_EXTERNAL_DISP         = 0x00002000U,
    GRALLOC_USAGE_PROTECTED             = 0x00004000U,
    GRALLOC_USAGE_HW_VIDEO_ENCODER      = 0x00010000U,
    GRALLOC_USAGE_HW_CAMERA_WRITE       = 0x00020000U,
    GRALLOC_USAGE_HW_CAMERA_READ        = 0x00040000U,
    GRALLOC_USAGE_HW_CAMERA_ZSL         = 0x00060000U,
    GRALLOC_USAGE_HW_CAMERA_MASK        = 0x00060000U,
    GRALLOC_USAGE_HW_MOTOROLA_NA        = 0x00080000U,
    GRALLOC_USAGE_HW_MASK               = 0x000FFF00U,

    GRALLOC_USAGE_RENDERSCRIPT          = 0x00100000U,
    GRALLOC_USAGE_HW_ION                = 0x04000000U,
    GRALLOC_USAGE_FRONT_BUFFER          = 0x10000000U,

    GRALLOC_USAGE_PRIVATE_0             = 0x10000000U,
    GRALLOC_USAGE_PRIVATE_1             = 0x20000000U,
    GRALLOC_USAGE_PRIVATE_2             = 0x40000000U,
    GRALLOC_USAGE_PRIVATE_3             = 0x80000000U,
    GRALLOC_USAGE_PRIVATE_MASK          = 0xF0000000U,
};

typedef struct gralloc_module_t {
    struct hw_module_t common;

    int (*registerBuffer)(struct gralloc_module_t const* module,
                          buffer_handle_t handle);
    int (*unregisterBuffer)(struct gralloc_module_t const* module,
                            buffer_handle_t handle);
    int (*lock)(struct gralloc_module_t const* module,
                buffer_handle_t handle, int usage,
                int l, int t, int w, int h,
                void** vaddr);
    int (*unlock)(struct gralloc_module_t const* module,
                  buffer_handle_t handle);
    int (*perform)(struct gralloc_module_t const* module,
                   int operation, ...);
    int (*lock_ycbcr)(struct gralloc_module_t const* module,
                      buffer_handle_t handle, int usage,
                      int l, int t, int w, int h,
                      void* ycbcr);
    int (*lockAsync)(struct gralloc_module_t const* module,
                     buffer_handle_t handle, int usage,
                     int l, int t, int w, int h,
                     void** vaddr, int fenceFd);
    int (*unlockAsync)(struct gralloc_module_t const* module,
                       buffer_handle_t handle, int* fenceFd);
    int (*lockAsync_ycbcr)(struct gralloc_module_t const* module,
                           buffer_handle_t handle, int usage,
                           int l, int t, int w, int h,
                           void* ycbcr, int fenceFd);
    int (*getTransportSize)(struct gralloc_module_t const* module,
                            buffer_handle_t handle,
                            uint32_t* outTransportNumFds,
                            uint32_t* outTransportNumInts);
    int (*validateBufferSize)(struct gralloc_module_t const* module,
                              buffer_handle_t handle,
                              int w, int h, int format, int usage,
                              uint32_t stride);
} gralloc_module_t;

typedef struct alloc_device_t {
    struct hw_device_t common;

    int (*alloc)(struct alloc_device_t* dev,
                 int w, int h, int format, int usage,
                 buffer_handle_t* handle, int* stride);
    int (*free)(struct alloc_device_t* dev,
                buffer_handle_t handle);
    int (*dump)(struct alloc_device_t *dev, char *buff, int buff_len);
} alloc_device_t;

static inline int gralloc_open(const struct hw_module_t* module,
                               struct alloc_device_t** device) {
    if (!module || !device) {
        return -EINVAL;
    }
    if (!module->methods || !module->methods->open) {
        return -ENODEV;
    }
    return module->methods->open(module, GRALLOC_HARDWARE_GPU0,
                                 (struct hw_device_t**)device);
}

static inline int gralloc_close(struct alloc_device_t* device) {
    if (!device) {
        return -EINVAL;
    }
    return device->common.close(&device->common);
}

#ifdef __cplusplus
}
#endif

#endif
EOF
fi

# Fallback <hardware/gralloc1.h> compatibility header for u_gralloc_qcom.c
if [ ! -f "$SYSROOT/include/hardware/gralloc1.h" ]; then
  cat <<'EOF' > "$SYSROOT/include/hardware/gralloc1.h"
#ifndef _ANDROID_HARDWARE_GRALLOC1_COMPAT_H
#define _ANDROID_HARDWARE_GRALLOC1_COMPAT_H

#include <stdint.h>
#include <system/graphics.h>
#include <hardware/hardware.h>
#include <hardware/gralloc.h>
#include <cutils/native_handle.h>

#ifdef __cplusplus
extern "C" {
#endif

#define GRALLOC1_MODULE_API_VERSION_1_0 HARDWARE_MODULE_API_VERSION(1, 0)
#define GRALLOC1_DEVICE_API_VERSION_1_0 HARDWARE_DEVICE_API_VERSION(1, 0)
#define GRALLOC1_API_VERSION_1_0 0x010000

typedef int32_t gralloc1_error_t;
typedef uint64_t gralloc1_backing_store_id_t;
typedef struct gralloc1_buffer_descriptor_t *gralloc1_buffer_descriptor_t;

enum {
    GRALLOC1_ERROR_NONE = 0,
    GRALLOC1_ERROR_BAD_DESCRIPTOR = 1,
    GRALLOC1_ERROR_BAD_HANDLE = 2,
    GRALLOC1_ERROR_BAD_VALUE = 3,
    GRALLOC1_ERROR_NOT_SHARED = 4,
    GRALLOC1_ERROR_NO_RESOURCES = 5,
    GRALLOC1_ERROR_UNDEFINED = 6,
    GRALLOC1_ERROR_UNSUPPORTED = 7,
};

typedef enum {
    GRALLOC1_CAPABILITY_INVALID = 0,
    GRALLOC1_CAPABILITY_LAYERED_BUFFERS = 1,
    GRALLOC1_CAPABILITY_REGISTRATION_DEFERRED = 2,
    GRALLOC1_CAPABILITY_TEST_ALLOCATE = 3,
    GRALLOC1_CAPABILITY_LOCK_YZ = 4,
} gralloc1_capability_t;

typedef enum {
    GRALLOC1_FUNCTION_INVALID = 0,
    GRALLOC1_FUNCTION_DUMP = 1,
    GRALLOC1_FUNCTION_CREATE_DESCRIPTOR = 2,
    GRALLOC1_FUNCTION_DESTROY_DESCRIPTOR = 3,
    GRALLOC1_FUNCTION_SET_CONSUMER_USAGE = 4,
    GRALLOC1_FUNCTION_SET_DIMENSIONS = 5,
    GRALLOC1_FUNCTION_SET_FORMAT = 6,
    GRALLOC1_FUNCTION_SET_PRODUCER_USAGE = 7,
    GRALLOC1_FUNCTION_GET_BACKING_STORE = 8,
    GRALLOC1_FUNCTION_GET_CONSUMER_USAGE = 9,
    GRALLOC1_FUNCTION_GET_DIMENSIONS = 10,
    GRALLOC1_FUNCTION_GET_FORMAT = 11,
    GRALLOC1_FUNCTION_GET_PRODUCER_USAGE = 12,
    GRALLOC1_FUNCTION_GET_STRIDE = 13,
    GRALLOC1_FUNCTION_ALLOCATE = 14,
    GRALLOC1_FUNCTION_RETAIN = 15,
    GRALLOC1_FUNCTION_RELEASE = 16,
    GRALLOC1_FUNCTION_GET_NUM_FLEX_PLANES = 17,
    GRALLOC1_FUNCTION_LOCK = 18,
    GRALLOC1_FUNCTION_LOCK_FLEX = 19,
    GRALLOC1_FUNCTION_LOCK_YCBCR = 20,
    GRALLOC1_FUNCTION_UNLOCK = 21,
    GRALLOC1_FUNCTION_SET_LAYER_COUNT = 22,
    GRALLOC1_FUNCTION_VALIDATE_BUFFER_SIZE = 23,
    GRALLOC1_FUNCTION_GET_TRANSPORT_SIZE = 24,
    GRALLOC1_FUNCTION_IMPORT_BUFFER = 25,
} gralloc1_function_descriptor_t;

typedef enum {
    GRALLOC1_CONSUMER_USAGE_NONE = 0,
    GRALLOC1_CONSUMER_USAGE_CPU_READ = 1ULL << 1,
    GRALLOC1_CONSUMER_USAGE_CPU_READ_OFTEN = 1ULL << 2,
    GRALLOC1_CONSUMER_USAGE_GPU_TEXTURE = 1ULL << 8,
    GRALLOC1_CONSUMER_USAGE_HWCOMPOSER = 1ULL << 11,
    GRALLOC1_CONSUMER_USAGE_CLIENT_TARGET = 1ULL << 12,
    GRALLOC1_CONSUMER_USAGE_VIDEO_ENCODER = 1ULL << 16,
    GRALLOC1_CONSUMER_USAGE_CAMERA = 1ULL << 17,
    GRALLOC1_CONSUMER_USAGE_RENDERSCRIPT = 1ULL << 20,
    GRALLOC1_CONSUMER_USAGE_PROTECTED = 1ULL << 14,
} gralloc1_consumer_usage_t;

typedef enum {
    GRALLOC1_PRODUCER_USAGE_NONE = 0,
    GRALLOC1_PRODUCER_USAGE_CPU_READ = 1ULL << 1,
    GRALLOC1_PRODUCER_USAGE_CPU_READ_OFTEN = 1ULL << 2,
    GRALLOC1_PRODUCER_USAGE_CPU_WRITE = 1ULL << 4,
    GRALLOC1_PRODUCER_USAGE_CPU_WRITE_OFTEN = 1ULL << 5,
    GRALLOC1_PRODUCER_USAGE_GPU_RENDER_TARGET = 1ULL << 9,
    GRALLOC1_PRODUCER_USAGE_CAMERA = 1ULL << 17,
    GRALLOC1_PRODUCER_USAGE_PROTECTED = 1ULL << 14,
    GRALLOC1_PRODUCER_USAGE_PRIVATE_0 = 1ULL << 28,
    GRALLOC1_PRODUCER_USAGE_PRIVATE_1 = 1ULL << 29,
    GRALLOC1_PRODUCER_USAGE_PRIVATE_2 = 1ULL << 30,
    GRALLOC1_PRODUCER_USAGE_PRIVATE_3 = 1ULL << 31,
} gralloc1_producer_usage_t;

typedef struct gralloc1_rect_t {
    int32_t left;
    int32_t top;
    int32_t width;
    int32_t height;
} gralloc1_rect_t;

typedef void (*gralloc1_function_pointer_t)(void);

typedef struct gralloc1_device_t {
    struct hw_device_t common;
    void (*getCapabilities)(struct gralloc1_device_t *device,
                          uint32_t *outCount,
                          int32_t *outCapabilities);
    gralloc1_function_pointer_t (*getFunction)(struct gralloc1_device_t *device,
                                               int32_t descriptor);
} gralloc1_device_t;

typedef int32_t (*GRALLOC1_PFN_CREATE_DESCRIPTOR)(gralloc1_device_t *device,
                                                  gralloc1_buffer_descriptor_t *outDescriptor);
typedef int32_t (*GRALLOC1_PFN_DESTROY_DESCRIPTOR)(gralloc1_device_t *device,
                                                   gralloc1_buffer_descriptor_t descriptor);
typedef int32_t (*GRALLOC1_PFN_SET_CONSUMER_USAGE)(gralloc1_device_t *device,
                                                   gralloc1_buffer_descriptor_t descriptor,
                                                   uint64_t usage);
typedef int32_t (*GRALLOC1_PFN_SET_PRODUCER_USAGE)(gralloc1_device_t *device,
                                                   gralloc1_buffer_descriptor_t descriptor,
                                                   uint64_t usage);
typedef int32_t (*GRALLOC1_PFN_SET_DIMENSIONS)(gralloc1_device_t *device,
                                               gralloc1_buffer_descriptor_t descriptor,
                                               uint32_t width,
                                               uint32_t height);
typedef int32_t (*GRALLOC1_PFN_SET_FORMAT)(gralloc1_device_t *device,
                                           gralloc1_buffer_descriptor_t descriptor,
                                           int32_t format);
typedef int32_t (*GRALLOC1_PFN_SET_LAYER_COUNT)(gralloc1_device_t *device,
                                                gralloc1_buffer_descriptor_t descriptor,
                                                uint32_t layerCount);
typedef int32_t (*GRALLOC1_PFN_ALLOCATE)(gralloc1_device_t *device,
                                         uint32_t numDescriptors,
                                         const gralloc1_buffer_descriptor_t *descriptors,
                                         buffer_handle_t *outBuffers);
typedef int32_t (*GRALLOC1_PFN_RETAIN)(gralloc1_device_t *device,
                                       buffer_handle_t buffer);
typedef int32_t (*GRALLOC1_PFN_RELEASE)(gralloc1_device_t *device,
                                        buffer_handle_t buffer);
typedef int32_t (*GRALLOC1_PFN_GET_BACKING_STORE)(gralloc1_device_t *device,
                                                  buffer_handle_t buffer,
                                                  gralloc1_backing_store_id_t *outStore);
typedef int32_t (*GRALLOC1_PFN_GET_CONSUMER_USAGE)(gralloc1_device_t *device,
                                                   buffer_handle_t buffer,
                                                   uint64_t *outUsage);
typedef int32_t (*GRALLOC1_PFN_GET_PRODUCER_USAGE)(gralloc1_device_t *device,
                                                   buffer_handle_t buffer,
                                                   uint64_t *outUsage);
typedef int32_t (*GRALLOC1_PFN_GET_DIMENSIONS)(gralloc1_device_t *device,
                                               buffer_handle_t buffer,
                                               uint32_t *outWidth,
                                               uint32_t *outHeight);
typedef int32_t (*GRALLOC1_PFN_GET_FORMAT)(gralloc1_device_t *device,
                                           buffer_handle_t buffer,
                                           int32_t *outFormat);
typedef int32_t (*GRALLOC1_PFN_GET_STRIDE)(gralloc1_device_t *device,
                                           buffer_handle_t buffer,
                                           uint32_t *outStride);
typedef int32_t (*GRALLOC1_PFN_LOCK)(gralloc1_device_t *device,
                                     buffer_handle_t buffer,
                                     uint64_t producerUsage,
                                     uint64_t consumerUsage,
                                     const gralloc1_rect_t *accessRegion,
                                     void **outData,
                                     int32_t acquireFence);
typedef int32_t (*GRALLOC1_PFN_LOCK_YCBCR)(gralloc1_device_t *device,
                                           buffer_handle_t buffer,
                                           uint64_t producerUsage,
                                           uint64_t consumerUsage,
                                           const gralloc1_rect_t *accessRegion,
                                           android_ycbcr_t *outYcbcr,
                                           int32_t acquireFence);
typedef int32_t (*GRALLOC1_PFN_UNLOCK)(gralloc1_device_t *device,
                                       buffer_handle_t buffer,
                                       int32_t *outReleaseFence);
typedef int32_t (*GRALLOC1_PFN_GET_TRANSPORT_SIZE)(gralloc1_device_t *device,
                                                   buffer_handle_t buffer,
                                                   uint32_t *outNumFds,
                                                   uint32_t *outNumInts);
typedef int32_t (*GRALLOC1_PFN_VALIDATE_BUFFER_SIZE)(gralloc1_device_t *device,
                                                      buffer_handle_t buffer,
                                                      uint32_t width,
                                                      uint32_t height,
                                                      int32_t format,
                                                      uint64_t producerUsage,
                                                      uint64_t consumerUsage,
                                                      uint32_t stride);
typedef int32_t (*GRALLOC1_PFN_IMPORT_BUFFER)(gralloc1_device_t *device,
                                              const buffer_handle_t rawHandle,
                                              buffer_handle_t *outBuffer);

static inline int gralloc1_open(const hw_module_t *module,
                                gralloc1_device_t **device) {
    if (!module || !device) {
        return -EINVAL;
    }
    if (!module->methods || !module->methods->open) {
        return -ENODEV;
    }
    return module->methods->open(module, GRALLOC_HARDWARE_GPU0,
                                 (hw_device_t **)device);
}

static inline int gralloc1_close(gralloc1_device_t *device) {
    if (!device) {
        return -EINVAL;
    }
    return device->common.close(&device->common);
}

#ifdef __cplusplus
}
#endif

#endif
EOF
fi

# Fallback <hardware/hwvulkan.h> compatibility header for vk_android.c
cat <<'EOF' > "$SYSROOT/include/hardware/hwvulkan.h"
#ifndef _ANDROID_HARDWARE_HWVULKAN_COMPAT_H
#define _ANDROID_HARDWARE_HWVULKAN_COMPAT_H

#include <stdint.h>
#include <hardware/hardware.h>
#include <vulkan/vulkan.h>

#ifdef __cplusplus
extern "C" {
#endif

#define HWVULKAN_DISPATCH_MAGIC 30261470ULL

#define HWVULKAN_MODULE_API_VERSION_0_1 HARDWARE_MODULE_API_VERSION(0, 1)
#define HWVULKAN_DEVICE_API_VERSION_0_1 HARDWARE_DEVICE_API_VERSION(0, 1)

#define HWVULKAN_HARDWARE_MODULE_ID "vulkan"
#define HWVULKAN_DEVICE_0 "vulkan0"

typedef struct hwvulkan_module_t {
    struct hw_module_t common;
} hwvulkan_module_t;

typedef struct hwvulkan_device_t {
    struct hw_device_t common;

    PFN_vkEnumerateInstanceExtensionProperties EnumerateInstanceExtensionProperties;
    PFN_vkCreateInstance CreateInstance;
    PFN_vkGetInstanceProcAddr GetInstanceProcAddr;
} hwvulkan_device_t;

#ifdef __cplusplus
}
#endif

#endif
EOF

if [ ! -e "$SYSROOT/lib/libhardware.so" ]; then
  "$ANDROID_AR" rcs "$SYSROOT/lib/libhardware.a"
  "$ANDROID_CC" --sysroot="$TOOLCHAIN/sysroot" -I"$SYSROOT/include" -shared -Wl,-soname,libhardware.so -x c - -o "$SYSROOT/lib/libhardware.so" <<'EOF'
#include <hardware/hardware.h>
void __android_hardware_stub(void) {}
EOF
  cp -f "$SYSROOT/lib/libhardware.a" "$SYSROOT/lib/libhardware.so" "$SYSROOT/lib/aarch64-linux-android/"
fi

if [ ! -f "$SYSROOT/lib/pkgconfig/hardware.pc" ]; then
  cat <<EOF > "$SYSROOT/lib/pkgconfig/hardware.pc"
prefix=$SYSROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: hardware
Description: Android libhardware library for cross-build
Version: 1.0
Libs: -L\${libdir} -lhardware
Cflags: -I\${includedir}
EOF
fi

# Android NDK includes liblog in sysroot, but lacks log.pc for pkg-config
if [ ! -f "$SYSROOT/lib/pkgconfig/log.pc" ]; then
  cat <<EOF > "$SYSROOT/lib/pkgconfig/log.pc"
prefix=$TOOLCHAIN/sysroot/usr
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib/aarch64-linux-android/${API}
includedir=\${prefix}/include

Name: log
Description: Android NDK liblog pkg-config descriptor
Version: ${API}
Libs: -L\${libdir} -llog
Cflags: -I\${includedir}
EOF
fi

# Fallback libsync stub + .pc ONLY if libsync.so is not already provided in $SYSROOT/lib
if [ ! -e "$SYSROOT/lib/libsync.so" ]; then
  "$ANDROID_AR" rcs "$SYSROOT/lib/libsync.a"
  "$ANDROID_CC" --sysroot="$TOOLCHAIN/sysroot" -I"$SYSROOT/include" -shared -Wl,-soname,libsync.so -x c - -o "$SYSROOT/lib/libsync.so" <<'EOF'
#include <sync.h>
void __android_sync_compat_anchor(void) {}
EOF
  cp -f "$SYSROOT/lib/libsync.a" "$SYSROOT/lib/libsync.so" "$SYSROOT/lib/aarch64-linux-android/"
fi

if [ ! -f "$SYSROOT/lib/pkgconfig/sync.pc" ]; then
  cat <<EOF > "$SYSROOT/lib/pkgconfig/sync.pc"
prefix=$SYSROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: sync
Description: Android libsync compatibility library for cross-build
Version: 1.0
Libs: -L\${libdir} -lsync
Cflags: -I\${includedir}
EOF
fi

# Provide VNDK symbol stubs in a separate library without masking NDK libnativewindow.so / libandroid.so
NDK_LIB_DIR="$TOOLCHAIN/sysroot/usr/lib/aarch64-linux-android/${API}"
rm -f "$SYSROOT/lib/libnativewindow.so" "$SYSROOT/lib/aarch64-linux-android/libnativewindow.so"

"$ANDROID_CC" --sysroot="$TOOLCHAIN/sysroot" -I"$SYSROOT/include" -fPIC -shared \
  -Wl,-soname,libnativewindow_vndk.so \
  -x c - -o "$SYSROOT/lib/libnativewindow_vndk.so" <<'EOF'
#include <vndk/hardware_buffer.h>
__attribute__((weak))
const native_handle_t *AHardwareBuffer_getNativeHandle(const AHardwareBuffer *buffer) {
    (void)buffer;
    return 0;
}
__attribute__((weak))
int AHardwareBuffer_createFromHandle(const AHardwareBuffer_Desc *desc,
                                     const native_handle_t *handle,
                                     int32_t method,
                                     AHardwareBuffer **outBuffer) {
    (void)desc; (void)handle; (void)method;
    if (outBuffer) *outBuffer = 0;
    return -1;
}
EOF
cp -f "$SYSROOT/lib/libnativewindow_vndk.so" "$SYSROOT/lib/aarch64-linux-android/"

cat <<EOF > "$SYSROOT/lib/pkgconfig/nativewindow.pc"
prefix=$SYSROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=$TOOLCHAIN/sysroot/usr/include

Name: nativewindow
Description: Android libnativewindow with VNDK symbols for cross-build
Version: ${API}
Libs: -L$NDK_LIB_DIR -L\${libdir} -lnativewindow -landroid -lnativewindow_vndk
Cflags: -I$SYSROOT/include -I\${includedir}
EOF

sync_pc_files

TARGET_PC_DIRS="$SYSROOT/lib/aarch64-linux-android/pkgconfig:$SYSROOT/lib/pkgconfig:$SYSROOT/share/pkgconfig"

cat <<EOF > "$PKG_WRAPPER"
#!/usr/bin/env bash
export PKG_CONFIG_DIR=""
export PKG_CONFIG_LIBDIR="$TARGET_PC_DIRS"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
exec pkg-config "\$@"
EOF
chmod +x "$PKG_WRAPPER"

export CC="$ANDROID_CC"
export CXX="$ANDROID_CXX"
export AR="$ANDROID_AR"
export RANLIB="$ANDROID_RANLIB"
export STRIP="$ANDROID_STRIP"
export LD="$ANDROID_LD"
export PKG_CONFIG="$PKG_WRAPPER"
export PKG_CONFIG_LIBDIR="$TARGET_PC_DIRS"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
export ACLOCAL_PATH="$SYSROOT/share/aclocal:/usr/share/aclocal"
export ACLOCAL="aclocal -I $SYSROOT/share/aclocal -I /usr/share/aclocal"
export CPPFLAGS="--sysroot=$TOOLCHAIN/sysroot -I$SYSROOT/include -include $SYSROOT/include/sync.h -DPANVK_GRALLOC_HIDL_MAPPER4"
export CFLAGS="--sysroot=$TOOLCHAIN/sysroot -I$SYSROOT/include -include $SYSROOT/include/sync.h -DPANVK_GRALLOC_HIDL_MAPPER4"
export CXXFLAGS="--sysroot=$TOOLCHAIN/sysroot -I$SYSROOT/include -include $SYSROOT/include/sync.h -DPANVK_GRALLOC_HIDL_MAPPER4"
export LDFLAGS="--sysroot=$TOOLCHAIN/sysroot -L$NDK_LIB_DIR -L$SYSROOT/lib -llog -lnativewindow -landroid -lnativewindow_vndk"

cat <<EOF > "$CROSS_FILE"
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
strip = '$STRIP'
pkg-config = '$PKG_WRAPPER'

[built-in options]
c_args = ['--sysroot=$TOOLCHAIN/sysroot', '-I$SYSROOT/include', '-include', '$SYSROOT/include/sync.h', '-DPANVK_GRALLOC_HIDL_MAPPER4']
cpp_args = ['--sysroot=$TOOLCHAIN/sysroot', '-I$SYSROOT/include', '-include', '$SYSROOT/include/sync.h', '-DPANVK_GRALLOC_HIDL_MAPPER4']
c_link_args = ['--sysroot=$TOOLCHAIN/sysroot', '-L$NDK_LIB_DIR', '-L$SYSROOT/lib', '-llog', '-lnativewindow', '-landroid', '-lnativewindow_vndk']
cpp_link_args = ['--sysroot=$TOOLCHAIN/sysroot', '-L$NDK_LIB_DIR', '-L$SYSROOT/lib', '-llog', '-lnativewindow', '-landroid', '-lnativewindow_vndk']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8-a'
endian = 'little'
EOF

echo "==> Building libdrm for Android arm64..."
rm -rf /tmp/libdrm-src /tmp/build-libdrm
git clone --depth 1 https://gitlab.freedesktop.org/mesa/drm.git /tmp/libdrm-src
"$MESON_BIN" setup /tmp/build-libdrm /tmp/libdrm-src \
  --cross-file "$CROSS_FILE" \
  --prefix="$SYSROOT" \
  -Dbuildtype=release \
  -Dudev=false \
  -Dvalgrind=disabled \
  -Dtests=false
ninja -C /tmp/build-libdrm install
sync_pc_files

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
    ac_cv_c_undeclared_builtin_options='none needed' \
    "$@"
  make -j"$(nproc)"
  make install
  popd >/dev/null

  sync_pc_files
  if [ -n "$pc_check" ]; then
    for pkg in $pc_check; do
      "$PKG_WRAPPER" --exists "$pkg"
    done
  fi
}

if has_platform "x11"; then
  echo "==> Building X11 & XCB dependencies for Android arm64 into $SYSROOT..."
  mkdir -p "$XORG_DEPS_DIR"
  build_autotools_dep "util-macros" "https://gitlab.freedesktop.org/xorg/util/macros.git" "xorg-macros"
  build_autotools_dep "xorgproto" "https://gitlab.freedesktop.org/xorg/proto/xorgproto.git" "xproto"
  build_autotools_dep "xcb-proto" "https://gitlab.freedesktop.org/xorg/proto/xcbproto.git" "xcb-proto"
  build_autotools_dep "libxtrans" "https://gitlab.freedesktop.org/xorg/lib/libxtrans.git" "xtrans"
  build_autotools_dep "libXau" "https://gitlab.freedesktop.org/xorg/lib/libxau.git" "xau"
  build_autotools_dep "libXdmcp" "https://gitlab.freedesktop.org/xorg/lib/libxdmcp.git" "xdmcp"
  build_autotools_dep "libxcb" "https://gitlab.freedesktop.org/xorg/lib/libxcb.git" "xcb xcb-dri3 xcb-present xcb-randr xcb-xfixes xcb-sync xcb-shm" --enable-xkb --disable-xevie --disable-xprint
  build_autotools_dep "libX11" "https://gitlab.freedesktop.org/xorg/lib/libx11.git" "x11 x11-xcb" --enable-malloc0returnsnull=yes --disable-specs
  build_autotools_dep "libXext" "https://gitlab.freedesktop.org/xorg/lib/libxext.git" "xext" --disable-specs
  build_autotools_dep "libXfixes" "https://gitlab.freedesktop.org/xorg/lib/libxfixes.git" "xfixes" --disable-specs
  build_autotools_dep "libXrender" "https://gitlab.freedesktop.org/xorg/lib/libxrender.git" "xrender"
  build_autotools_dep "libXrandr" "https://gitlab.freedesktop.org/xorg/lib/libxrandr.git" "xrandr" --disable-specs
  build_autotools_dep "xcb-util-keysyms" "https://github.com/gitlab-freedesktop-mirrors/libxcb-keysyms.git" "xcb-keysyms"
  build_autotools_dep "libxshmfence" "https://gitlab.freedesktop.org/xorg/lib/libxshmfence.git" "xshmfence"
fi

echo "==> Building Mesa PanVK (Mali-G52 / kbase) for Android arm64 with platforms=$PLATFORMS..."
rm -rf build-android
"$MESON_BIN" setup build-android "$SRC_DIR" \
  --cross-file "$CROSS_FILE" \
  -Dbuildtype=release \
  -Dplatforms="$PLATFORMS" \
  -Dandroid-stub=false \
  -Dandroid-strict=false \
  -Dandroid-libbacktrace=disabled \
  -Dplatform-sdk-version="$API" \
  -Dgallium-drivers='[]' \
  -Dvulkan-drivers=panfrost \
  -Dvulkan-beta=true \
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
  -Dopengl=false \
  -Dgles1=disabled \
  -Dgles2=disabled \
  -Dglvnd=disabled \
  -Dvalgrind=disabled \
  -Dshared-glapi=disabled

ninja -C build-android

echo "==> Collecting artifacts into dist/..."
mkdir -p dist
rm -f dist/*
find build-android -name "libvulkan_panfrost.so" -exec cp {} dist/ \;
find build-android -name "*panfrost*icd*.json" -exec cp {} dist/ \;
if [ -n "$MAPPER4_PREBUILT_DIR" ] && [ -d "$MAPPER4_PREBUILT_DIR/lib" ]; then
  cp -rn "$MAPPER4_PREBUILT_DIR/lib/"*.so* dist/ 2>/dev/null || true
fi
ls -lh dist/
