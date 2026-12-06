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
c_link_args = ['--sysroot=$TOOLCHAIN/sysroot', '-L$SYSROOT/lib', '-llog']
cpp_link_args = ['--sysroot=$TOOLCHAIN/sysroot', '-L$SYSROOT/lib', '-llog']

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8-a'
endian = 'little'
EOF
