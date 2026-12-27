#!/usr/bin/env bash
# Compile an isolated sampling build from an unmodified snapshot.
set -euo pipefail
test "$#" = 2 || { echo "Usage: instrument.sh SOURCE_TREE NEW_OUTPUT_DIR" >&2; exit 2; }
src=$(realpath "$1")
tools=$(cd "$(dirname "$0")" && pwd)
mkdir "$2"
cd "$2"
cp -RL "$src/src" .
cp "$tools/profile_pc.zig" src/
sed -e '/^    const times = /i\    print("@sample-begin");' \
    -e '/^    const signature = /i\    print("@sample-end");' "$src/benchmarks/measure.js" > measure.js
grep -q '@sample-begin' measure.js
grep -q '@sample-end' measure.js
sed -i -E '/^pub fn invoke\(vm: \*VM, name: Name, [a-z]+: \[\]const V\) Error!V \{/s/^(.*Name, )([a-z]+)(: .*)$/\1\2\3\n    if (@import("profile_pc.zig").marker(name, \2)) return V.undef;/' src/console.zig
sed -i '/^pub fn compile(a: /a\    @import("profile_pc.zig").reset();
    /^        offsets\[i\] = as.position();/a\        const profile_start = as.position();\n        defer if (ins.op == .get) @import("profile_pc.zig").read(profile_start, as.position(), false);
    /^    const memory = try publish(as.bytes.items);/a\    @import("profile_pc.zig").publish(code, memory, offsets);' src/jit.zig
test "$(grep -c profile_pc src/console.zig)" = 1
test "$(grep -c profile_pc src/jit.zig)" = 3
if test -f src/jit_inline_lower.zig; then
    # Classify each entire nested read, including both the local cache
    # and its checked fill. Bytecode PCs alone assign it to a call.
    sed -i '/^    for (steps, 0\.\.) |s, step_index| {/a\        const nested_start = as.position();\n        defer switch (s.op) { .field, .property, .primitive, .wide, .keyed, .element, .metadata => @import("profile_pc.zig").read(nested_start, as.position(), true), .view => |v| if (!v.write) @import("profile_pc.zig").read(nested_start, as.position(), true), else => {} };' src/jit_inline_lower.zig
    test "$(grep -c nested_start src/jit_inline_lower.zig)" = 2
fi
zig build-exe -O fast --dep bubali -Mroot=src/main.zig -O fast -Mbubali=src/root.zig -femit-bin=bubali
nm -n -S bubali > symbols.txt
grep -E 'execution\.(knownCallStub|polymorphicCallStub)' symbols.txt
