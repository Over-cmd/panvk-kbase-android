name: Build PanVK Android (kbase)

on:
  workflow_dispatch:
  push:
    branches:
      - mesa-26.3.0-mali-g52

jobs:
  build-arm64:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout repository
        uses: actions/checkout@v4
        with:
          submodules: recursive

      - name: Install build dependencies
        run: |
          sudo apt-get update
          sudo apt-get install -y \
            ninja-build \
            python3-pip \
            python3-setuptools \
            python3-wheel \
            pkg-config \
            glslang-tools \
            flex \
            bison
          pip3 install --break-system-packages meson mako pyyaml

      - name: Setup Android NDK
        uses: android-actions/setup-android@v3

      - name: Install NDK
        run: |
          sdkmanager --install "ndk;29.0.14206865"

      - name: Build Mesa PanVK with kbase
        env:
          NDK: /usr/local/lib/android/sdk/ndk/29.0.14206865
          API: 29
        run: |
          TOOLCHAIN=$NDK/toolchains/llvm/prebuilt/linux-x86_64
          TARGET=aarch64-linux-android$API

          cat <<EOF > /tmp/android-aarch64.ini
          [binaries]
          c = '$TOOLCHAIN/bin/$TARGET-clang'
          cpp = '$TOOLCHAIN/bin/$TARGET-clang++'
          ar = '$TOOLCHAIN/bin/llvm-ar'
          strip = '$TOOLCHAIN/bin/llvm-strip'
          pkgconfig = 'pkg-config'

          [built-in options]
          c_args = ['-D__ANDROID_API__=$API']
          cpp_args = ['-D__ANDROID_API__=$API']

          [host_machine]
          system = 'android'
          cpu_family = 'aarch64'
          cpu = 'armv8-a'
          endian = 'little'
          EOF

          # Si el código fuente de Mesa está en una subcarpeta (p. ej. ./mesa o ./src), ajústalo aquí
          SRC_DIR="."
          if [ -d "mesa/src" ]; then
            SRC_DIR="mesa"
          fi

          meson setup build-android "$SRC_DIR" \
            --cross-file /tmp/android-aarch64.ini \
            -Dbuildtype=release \
            -Dplatforms=android \
            -Dplatform-sdk-version=$API \
            -Dandroid-stub=true \
            -Dgallium-drivers= \
            -Dvulkan-drivers=panfrost \
            -Dpanfrost-kmds=kbase \
            -Dpanfrost-rust=false \
            -Dvulkan-icd-dir=share/vulkan/icd.d \
            -Dllvm=disabled \
            -Dmesa-clc=auto \
            -Dglx=disabled \
            -Degl=disabled \
            -Dgbm=disabled

          ninja -C build-android

      - name: Collect artifacts
        run: |
          mkdir -p dist
          find build-android -name "libvulkan_panfrost.so" -exec cp {} dist/ \;
          find build-android -name "*panfrost*icd*.json" -exec cp {} dist/ \;
          ls -lh dist/

      - name: Upload driver artifact
        uses: actions/upload-artifact@v4
        with:
          name: panvk-android-arm64-kbase
          path: dist/
