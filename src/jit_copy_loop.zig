//! A run of dst[i++] = src[j++] assignments followed by a matching
//! count decrement. All local and buffer guards precede the first write.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const Object = @import("heap.zig").Object;
const Index = bc.Index;
const V = bc.Value;

const Cursor = struct {
    view: Index,
    index: Index,

    fn read(code: *const bc.Code, h: *const [5]bc.Inst) ?Cursor {
        if (h[0].op != .read_local or h[1].op != .read_local or h[2].op != .to_numeric or h[3].op != .inc or h[4].op != .write_local or
            h[2].b != h[1].a or h[2].a != h[1].a or h[3].b != h[2].a or h[4].b != h[3].a or h[4].a != h[1].b) return null;
        if (h[0].b < 3 or h[1].b < 3 or h[1].b == h[0].b or code.isBoxed(h[0].b) or code.isBoxed(h[1].b)) return null;
        return .{ .view = h[0].b, .index = h[1].b };
    }
};

const Assignment = struct {
    dest: Cursor,
    source: Cursor,

    fn read(code: *const bc.Code, h: *const [14]bc.Inst) ?Assignment {
        const d = Cursor.read(code, h[0..5]) orelse return null;
        const s = Cursor.read(code, h[5..10]) orelse return null;
        if (d.index == s.index or d.index == s.view or s.index == d.view) return null;
        const get = &h[11];
        const set = &h[13];
        if (h[10].op != .index_key or h[10].b != h[6].a or h[10].c != h[5].a or
            get.op != .get or get.b != h[5].a or get.c != h[10].a or get.d != bc.none or get.e != 0) return null;
        if (h[12].op != .index_key or h[12].b != h[1].a or h[12].c != h[0].a or
            set.op != .set or set.c != get.a or set.a != h[0].a or set.b != h[12].a or set.d != bc.none or set.e != 0) return null;
        const temps = [_]Index{ h[0].a, h[1].a, h[3].a, h[5].a, h[6].a, h[8].a, h[10].a, get.a, h[12].a };
        for (temps, 0..) |t, i| {
            if (std.mem.findScalar(Index, temps[0..i], t) != null) return null;
        }
        return .{ .dest = d, .source = s };
    }
};

fn countdown(code: *const bc.Code, h: *const [4]bc.Inst, step: u32) ?Index {
    if (h[0].op != .read_local or h[3].op != .write_local or h[0].b != h[3].a or h[3].b != h[2].a or h[0].b < 3 or code.isBoxed(h[0].b)) return null;
    if (h[1].op == .to_numeric and h[1].b == h[0].a and h[2].op == .dec and h[2].b == h[1].a and step == 1) return h[0].b;
    if (h[1].op != .constant or !code.constants[h[1].b].is(V.int(step)) or h[2].op != .sub or
        h[2].b != h[0].a or h[2].c != h[1].a or h[0].a == h[1].a) return null;
    return h[0].b;
}

fn guard(code: *const bc.Code, h: *const [4]bc.Inst, tail: Index, step: u32) ?Index {
    if (h[0].op != .read_local or h[1].op != .constant or h[0].a == h[1].a or !code.constants[h[1].b].is(V.int(step - 1)) or
        h[2].op != .gt or h[2].b != h[0].a or h[2].c != h[1].a or h[3].op != .if_false or h[3].a != h[2].a or h[3].b != tail + 1 or h[3].c != 1) return null;
    return h[0].b;
}

pub const Copy = struct {
    op: Assignment,
    count: Index,
    step: u8,

    pub fn analyze(code: *const bc.Code, head: Index, tail: Index) ?Copy {
        // The condition and count update each take four instructions.
        // Recognize up to sixteen identical 14-instruction assignments.
        if (tail <= head or tail - head < 22 or tail - head > 14 * 16 + 8 or (tail - head - 8) % 14 != 0) return null;
        const group = (tail - head - 8) / 14;
        const body = code.insts[head..tail];
        const leading = guard(code, body[0..4], tail, group);
        const start: usize = if (leading == null) 0 else 4;
        const bound = leading orelse guard(code, body[body.len - 4 ..][0..4], tail, group) orelse return null;
        // The compiler marks the first dead temporary on the
        // condition. Only the two cursors and count may escape.
        const check: usize = if (leading == null) body.len - 4 else 0;
        const branch = body[check + 3];
        const scratch = branch.e;
        if (branch.d != head + check + 1 or scratch < 3 or bound >= scratch) return null;
        for (body) |ins| switch (ins.op) {
            .write_local => if (ins.a >= scratch) return null,
            .read_local => if (ins.b >= scratch or ins.a < scratch) return null,
            else => if (ins.a < scratch) return null,
        };
        const end = start + 14 * group;
        const count = countdown(code, body[end..][0..4], group) orelse return null;
        if (count != bound) return null;
        const assign = Assignment.read(code, body[start..][0..14]) orelse return null;
        if (count == assign.dest.index or count == assign.dest.view or count == assign.source.index or count == assign.source.view) return null;
        var i = start + 14;
        while (i < end) : (i += 14) {
            const other = Assignment.read(code, body[i..][0..14]) orelse return null;
            if (!std.meta.eql(other, assign)) return null;
        }
        return .{ .op = assign, .count = count, .step = @intCast(group) };
    }

    fn integer(v: V) ?usize {
        if (!v.isNumber()) return null;
        const n = v.asNum();
        return if (n >= 0 and n <= std.math.maxInt(u32) and n == @trunc(n)) @intFromFloat(n) else null;
    }

    pub fn run(p: Copy, f: *rt.Frame) bc.Status {
        const vm = f.vm;
        if (f.deopt_requested or f.code.tiering.invalidated or vm.options.parent_interrupt != null or vm.metered() or
            vm.options.dialect.coverage != .off or vm.realm.profiler.recording != null) return .deopt;
        const regs = f.registers;
        const n = integer(regs[p.count]) orelse return .deopt;
        if (n < p.step or n > 1 << 22) return .deopt;
        const len = n - n % p.step;
        const i = integer(regs[p.op.dest.index]) orelse return .deopt;
        const j = integer(regs[p.op.source.index]) orelse return .deopt;
        const x = regs[p.op.dest.view];
        const y = regs[p.op.source.view];
        if (!x.isObject() or !y.isObject()) return .deopt;
        const dst = Object.from(x);
        const src = Object.from(y);
        // refreshView only publishes a direct kind for fixed views
        // over non-shared, non-resizable buffers. Recheck detachment
        // and writability since both can change after publication.
        const kind = dst.directKind();
        if (src.directKind() != kind) return .deopt;
        switch (kind) {
            .int8, .uint8, .int16, .uint16, .int32, .uint32 => {},
            else => return .deopt,
        }
        const a = dst.data.view;
        const b = src.data.view;
        if (a.direct_buffer.immutable or a.direct_buffer.detached or b.direct_buffer.detached or
            i + len > a.direct_len or j + len > b.direct_len) return .deopt;
        const shift: u6 = @intCast(kind.scale());
        const d = a.direct_buffer.bytes[a.offset + (i << shift) ..][0 .. len << shift];
        const s = b.direct_buffer.bytes[b.offset + (j << shift) ..][0 .. len << shift];
        // Copy in program order. If the destination starts inside
        // the source, later reads must see earlier writes. Equal-width
        // views are element-aligned even at different byte offsets.
        var k: usize = 0;
        while (k < d.len) : (k += 1) d[k] = s[k];
        regs[p.count] = V.int(n - len);
        regs[p.op.dest.index] = V.int(i + len);
        regs[p.op.source.index] = V.int(j + len);
        vm.stats.register_loop_entries += 1;
        vm.stats.typed_copies += 1;
        if (vm.options.inline_counters) vm.stats.typed_hits += len * 2;
        return .done;
    }
};
