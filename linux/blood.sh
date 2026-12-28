#!/bin/sh
set -eu
sdk="$PWD/.dev/wgpu-29.0.1.1"
# Blood requires native headers from external packages to be in system include paths.
# Mount the SDK only for this build, leaving the host's /usr/local untouched.
export BLOOD_CC="$PWD/linux/wgpu-clang"
exec bwrap --bind / / --dev-bind /dev /dev --proc /proc \
    --ro-bind "$sdk/include" /usr/local/include \
    --ro-bind "$sdk/lib" /usr/local/lib \
    blood "$@"
