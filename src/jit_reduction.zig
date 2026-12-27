//! Widening sums over one validated integer region. The loop guards
//! establish a nonnegative 32-bit index, a unit step and an end within
//! the view. With an integral accumulator of magnitude below 2^52,
//! at most 2^32 16-bit terms or 2^20 32-bit terms leave every partial
//! sum strictly within 2^53. Reordering these additions is then exact.
//! The scalar loop retains fractional inputs, rounding and the tail.
const bc = @import("bytecode.zig");
const loop = @import("jit_loop.zig");
const invalid = 255;

pub const Plan = struct {
    counter: u8,
    sum: u8,
    kind: bc.Indexed,

    pub const max_exponent = 1023 + 52;
    pub const word_limit = 1 << 20;

    pub fn analyze(src: *const loop.Plan) ?Plan {
        if (src.exit_test != invalid or !src.counted or src.num_regions != 1 or src.num_fields != 0 or
            src.iterator_index != 0 or src.spilled or src.has_members or src.comparison == invalid or
            src.output != null or src.countdown != bc.none) return null;
        const index = src.nodes[src.comparison].left;
        const step = src.nodes[index].next;
        const r = src.regions[0];
        if (r.write or r.dynamic or r.index != index or r.flags.counter != 0 or r.precheck != .none) return null;
        switch (r.kind) {
            .uint8, .int8, .uint16, .int16, .uint32, .int32 => {
                if (src.num_calls != 0 or (r.kinds != 0 and r.kinds != r.kind.mask())) return null;
            },
            .char_unit, .char_point => {
                // The ordinary call target guard has already checked the
                // method and its receiver. Wide views carry 32-bit values.
                if (src.num_calls != 1 or src.calls[0].method != r.kind) return null;
            },
            else => return null,
        }

        var total: u8 = invalid;
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.projected or (n.pinned() and n.slot != invalid and n.slot >= 10)) return null;
            if (n.next == invalid or i == index) continue;
            if (total != invalid or n.op != .read_local) return null;
            total = @intCast(i);
        }
        if (total == invalid) return null;
        const update = src.nodes[total].next;
        const add = src.nodes[update];
        if (add.op != .add or (add.left != total and add.right != total)) return null;
        const read = if (add.left == total) add.right else add.left;
        if (read == invalid or src.nodes[read].op != .get or src.nodes[read].left != index) return null;
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == src.comparison or i == step or i == update or i == read) continue;
            switch (n.op) {
                .read_local, .constant, .array, .index_key => {},
                .to_key => if (n.last != 0) return null,
                else => return null,
            }
        }
        return .{ .counter = src.nodes[index].slot, .sum = src.nodes[total].slot, .kind = r.kind };
    }

    pub fn emit(p: Plan, backend: anytype, stats: u32) !void {
        // String storage can change between invocations of the same loop.
        // A direct view can use exactly one of these two representations.
        if (p.kind.isCharacter()) {
            const wide = try backend.wideCharacters();
            try backend.sumIntegers(p, .ascii, stats);
            const done = try backend.decisionJump();
            backend.resolveCall(wide);
            try backend.sumIntegers(p, .uint32, stats);
            backend.resolveCall(done);
        } else try backend.sumIntegers(p, p.kind, stats);
    }
};
