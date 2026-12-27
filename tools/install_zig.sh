#!/bin/sh
# Download the Zig release that this project uses and verify its checksum.
# Usage: tools/install_zig.sh DIRECTORY
set -eu

version=0.17.1
target=${1:?Usage: tools/install_zig.sh DIRECTORY}
case "$(uname -s)-$(uname -m)" in
Linux-x86_64)
    arch=x86_64
    sum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
    ;;
Linux-aarch64)
    arch=aarch64
    sum=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
    ;;
*)
    echo "install_zig.sh: only Linux on x86-64 and ARM64 is supported" >&2
    exit 1
    ;;
esac
if [ -e "$target" ]; then
    echo "install_zig.sh: $target already exists" >&2
    exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl --fail --silent --show-error --location --retry 5 \
    --output "$work/zig.tar.xz" \
    "https://ziglang.org/download/$version/zig-$arch-linux-$version.tar.xz"
echo "$sum  $work/zig.tar.xz" | sha256sum --check --quiet
mkdir -p "$target"
tar -xJf "$work/zig.tar.xz" -C "$target" --strip-components=1
"$target/zig" version
