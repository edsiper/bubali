//! Skip matching prefixes of two guarded, unshared typed-array regions.
//! A differing group is left intact for the scalar JIT, so even overlapping
//! views and mismatches in the last lane resume at the exact JS index.
const loop = @import("jit_loop.zig");
const bc = @import("bytecode.zig");
const invalid = 255;

pub const Plan = struct {
    counter: u8,
    kind: bc.Indexed,

    pub fn analyze(src: *const loop.Plan) ?Plan {
        // The general side-exit pass already requires a counted loop with
        // no user calls or stores. Only its induction variable may change.
        if (src.exit_test == invalid or src.num_regions != 2 or !src.counted or src.spilled) return null;
        const test_node = src.nodes[src.exit_test];
        switch (test_node.op) {
            .ne, .strict_ne => if (!src.exit_on_true) return null,
            .eq, .strict_eq => if (src.exit_on_true) return null,
            else => return null,
        }
        const index = src.nodes[src.comparison].left;
        const counter = src.nodes[index];
        const a = src.nodes[test_node.left];
        const b = src.nodes[test_node.right];
        if (a.op != .get or b.op != .get or a.reg == b.reg) return null;
        const kind = src.regions[0].kind;
        switch (kind) {
            .uint8, .int8, .uint16, .int16, .uint32, .int32, .float32, .float64 => {},
            else => return null,
        }
        for (src.regions[0..2]) |r| {
            if (r.dynamic or r.index != index or r.kind != kind or r.flags.counter != 0 or
                r.precheck != .none or (r.kinds != 0 and r.kinds != kind.mask())) return null;
        }
        for (src.nodes[0..src.len], 0..) |n, i| {
            if ((n.next != invalid and i != index) or n.projected) return null;
            // Native scratch slots 14 and 15 must be free on entry.
            if (n.pinned() and n.slot >= 14) return null;
            if (i == src.comparison or i == src.exit_test or i == counter.next or
                i == test_node.left or i == test_node.right) continue;
            switch (n.op) {
                .array, .read_local, .constant, .index_key => {},
                .to_key => if (n.last != 0) return null,
                else => return null,
            }
        }
        return .{ .counter = counter.slot, .kind = kind };
    }

    pub fn lanes(p: Plan) u8 {
        return @as(u8, 16) >> @intCast(p.kind.scale());
    }
};
