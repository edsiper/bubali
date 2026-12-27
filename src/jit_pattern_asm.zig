//! Leaf-function assembler for the regular expression compiler. All live
//! values fit in caller-saved registers. The entry takes (text, length,
//! position, slots, budget). There are no calls or changes to the stack.
const std = @import("std");
const arm = @import("builtin").cpu.arch == .aarch64;
const Allocator = std.mem.Allocator;
pub const Error = error{ OutOfMemory, TooLarge };
pub const Register = enum(u4) {
    input,
    limit,
    pos,
    slots,
    budget,
    candidate,
    aux,
    tmp,
    byte,
    fn id(r: Register) u8 {
        if (arm) return @backingInt(r);
        // The first five registers follow the SysV integer argument ABI.
        return switch (r) {
            .input => 7,
            .limit => 6,
            .pos => 2,
            .slots => 1,
            .budget => 8,
            .candidate => 9,
            .aux => 10,
            .tmp => 11,
            .byte => 0,
        };
    }
};
pub const Condition = enum {
    eq,
    ne,
    below,
    above_equal,
    above,
    below_equal,
    always,
    fn code(c: Condition) u8 {
        if (arm) return switch (c) {
            .eq => 0,
            .ne => 1,
            .below => 3,
            .above_equal => 2,
            .above => 8,
            .below_equal => 9,
            .always => 14,
        };
        return switch (c) {
            .eq => 0x84,
            .ne => 0x85,
            .below => 0x82,
            .above_equal => 0x83,
            .above => 0x87,
            .below_equal => 0x86,
            .always => unreachable,
        };
    }
};
pub const Label = u16;
const empty = std.math.maxInt(u32);
const Patch = struct { offset: u32, target: Label };
const Table = struct { bytes: [128]u8, label: Label };

pub const Assembler = struct {
    a: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    labels: std.ArrayList(u32) = .empty,
    patches: std.ArrayList(Patch) = .empty,
    tables: std.ArrayList(Table) = .empty,

    pub fn label(m: *Assembler) Error!Label {
        if (m.labels.items.len >= 8192) return error.TooLarge;
        const id: Label = @intCast(m.labels.items.len);
        try m.labels.append(m.a, empty);
        return id;
    }

    pub fn bind(m: *Assembler, id: Label) void {
        std.debug.assert(m.labels.items[id] == empty);
        m.labels.items[id] = @intCast(m.bytes.items.len);
    }

    fn emit(m: *Assembler, bytes: []const u8) Error!void {
        try m.bytes.appendSlice(m.a, bytes);
    }
    fn word(m: *Assembler, instruction: u32) Error!void {
        std.mem.writeInt(u32, try m.bytes.addManyAsArray(m.a, 4), instruction, .little);
    }

    pub fn begin(m: *Assembler) Error!void {
        if (arm) try m.word(0xd503245f) else try m.emit(&.{ 0xf3, 0x0f, 0x1e, 0xfa });
    }
    pub fn finish(m: *Assembler) Error![]const u8 {
        for (m.tables.items) |*t| {
            m.bind(t.label);
            try m.emit(&t.bytes);
        }
        if (m.bytes.items.len > 512 * 1024) return error.TooLarge;
        for (m.patches.items) |fix| {
            const address = m.labels.items[fix.target];
            std.debug.assert(address != empty);
            const delta = address -% fix.offset;
            const slot = m.bytes.items[fix.offset..][0..4];
            const bits = if (arm) blk: {
                std.debug.assert(delta & 3 == 0);
                const op = std.mem.readInt(u32, slot, .little);
                // Every table has 4-byte alignment, so the ADR immediate
                // uses the same 19-bit high field as a conditional branch.
                break :blk op | (((delta >> 2) & 0x7ffff) << 5);
            } else delta -% 4;
            std.mem.writeInt(u32, slot, bits, .little);
        }
        return m.bytes.items;
    }

    fn patch(m: *Assembler, id: Label) Error!void {
        try m.patches.append(m.a, .{ .offset = @intCast(m.bytes.items.len), .target = id });
    }

    pub fn jump(m: *Assembler, c: Condition, id: Label) Error!void {
        if (arm) {
            try m.patch(id);
            try m.word(0x54000000 | @as(u32, c.code()));
        } else {
            if (c == .always) try m.emit(&.{0xe9}) else try m.emit(&.{ 0x0f, c.code() });
            try m.patch(id);
            try m.word(0);
        }
    }

    fn binary(m: *Assembler, x86: u8, a64: u32, d: Register, s: Register) Error!void {
        if (arm) {
            const operand: u32 = if (x86 == 0x39) @as(u32, d.id()) << 5 else d.id();
            try m.word(a64 | (@as(u32, s.id()) << 16) | operand);
        } else {
            const rex = 0x48 | ((s.id() >> 3) << 2) | (d.id() >> 3);
            try m.emit(&.{ rex, x86, 0xc0 | ((s.id() & 7) << 3) | (d.id() & 7) });
        }
    }
    pub fn mov(m: *Assembler, d: Register, s: Register) Error!void {
        try m.binary(0x89, 0xaa0003e0, d, s);
    }
    pub fn cmp(m: *Assembler, left: Register, right: Register) Error!void {
        try m.binary(0x39, 0xeb00001f, left, right);
    }
    pub fn immediate(m: *Assembler, d: Register, v: u16) Error!void {
        if (arm) {
            try m.word(0xd2800000 | (@as(u32, v) << 5) | @as(u32, d.id()));
        } else {
            if (d.id() >= 8) try m.emit(&.{0x41});
            try m.emit(&.{0xb8 | (d.id() & 7)});
            try m.word(v);
        }
    }
    pub fn absent(m: *Assembler) Error!void {
        if (arm) try m.word(0x92800006) else try m.emit(&.{ 0x49, 0xc7, 0xc2, 0xff, 0xff, 0xff, 0xff });
    }
    fn immediateOp(m: *Assembler, ext: u8, r: Register, n: usize) Error!void {
        if (n > 4095) return error.TooLarge;
        if (arm) {
            const op: u32 = switch (ext) {
                0 => 0x91000000,
                5 => 0xf1000000,
                7 => 0xf100001f,
                else => unreachable,
            };
            try m.word(op | (@as(u32, @intCast(n)) << 10) | (@as(u32, r.id()) << 5) | if (ext == 7) @as(u32, 0) else @as(u32, r.id()));
        } else {
            try m.emit(&.{ 0x48 | (r.id() >> 3), if (n <= 127) 0x83 else 0x81, 0xc0 | (ext << 3) | (r.id() & 7) });
            if (n <= 127) try m.emit(&.{@intCast(n)}) else try m.word(@intCast(n));
        }
    }
    pub fn add(m: *Assembler, r: Register, n: usize) Error!void {
        try m.immediateOp(0, r, n);
    }
    pub fn sub(m: *Assembler, r: Register, n: usize) Error!void {
        try m.immediateOp(5, r, n);
    }
    pub fn compare(m: *Assembler, r: Register, n: usize) Error!void {
        try m.immediateOp(7, r, n);
    }

    fn access(m: *Assembler, r: Register, slot: usize, write: bool) Error!void {
        if (slot >= 4096) return error.TooLarge;
        if (arm) {
            const op: u32 = if (write) 0xf9000060 else 0xf9400060;
            try m.word(op | (@as(u32, @intCast(slot)) << 10) | @as(u32, r.id()));
        } else {
            const rex = 0x48 | ((r.id() >> 3) << 2);
            const addr: u8 = if (slot < 16) 0x41 else 0x81;
            try m.emit(&.{ rex, if (write) 0x89 else 0x8b, addr | ((r.id() & 7) << 3) });
            if (slot < 16) try m.emit(&.{@intCast(slot * 8)}) else try m.word(@intCast(slot * 8));
        }
    }
    pub fn store(m: *Assembler, slot: usize, r: Register) Error!void {
        try m.access(r, slot, true);
    }
    pub fn load(m: *Assembler, r: Register, slot: usize) Error!void {
        try m.access(r, slot, false);
    }

    /// Each classified Unicode character occupies one 64-bit word.
    pub fn classified(m: *Assembler, previous: bool, bit: u6) Error!void {
        if (arm) {
            if (previous) {
                try m.word(0xd1000446);
                try m.word(0xf8667808);
            } else try m.word(0xf8627808);
            try m.word(0xd3400108 | (@as(u32, bit) << 16) | (@as(u32, bit) << 10)); // ubfx x8,x8,#bit,#1
        } else {
            if (previous) try m.emit(&.{ 0x48, 0x0f, 0xba, 0x64, 0xd7, 0xf8 }) // bt [rdi+rdx*8-8],bit
            else try m.emit(&.{ 0x48, 0x0f, 0xba, 0x24, 0xd7 });
            try m.emit(&.{ bit, 0x0f, 0x92, 0xc0, 0x0f, 0xb6, 0xc0 });
        }
    }

    /// Load the subject and capture cursors. The comparison of exact
    /// classified words is valid because they include the raw character.
    pub fn reference(m: *Assembler, wide: bool, ignore: bool) Error!void {
        if (arm) {
            try m.word(if (wide) 0xf8627808 else 0x38626808);
            try m.word(if (wide) 0xf8677806 else 0x38676806);
            if (wide and ignore) {
                try m.word(0xd36bfcc6);
                try m.word(0xd36bfd08);
            }
        } else if (wide) {
            try m.emit(&.{ 0x48, 0x8b, 0x04, 0xd7, 0x4e, 0x8b, 0x14, 0xdf });
            if (ignore) try m.emit(&.{ 0x48, 0xc1, 0xe8, 43, 0x49, 0xc1, 0xea, 43 });
        } else try m.emit(&.{ 0x0f, 0xb6, 0x04, 0x17, 0x46, 0x0f, 0xb6, 0x14, 0x1f });
        if (!wide and ignore) for ([_]Register{ .byte, .aux }) |reg| {
            const done = try m.label();
            try m.compare(reg, 'A');
            try m.jump(.below, done);
            try m.compare(reg, 'Z');
            try m.jump(.above, done);
            try m.add(reg, 32);
            m.bind(done);
        };
        try m.cmp(.byte, .aux);
    }

    pub fn read(m: *Assembler, previous: bool) Error!void {
        if (arm) {
            if (previous) {
                try m.word(0xd1000446);
                try m.word(0x38666808);
            } else try m.word(0x38626808);
        } else if (previous) try m.emit(&.{ 0x0f, 0xb6, 0x44, 0x17, 0xff }) else try m.emit(&.{ 0x0f, 0xb6, 0x04, 0x17 });
    }

    /// Compare one, two or four literal bytes. The length guard has
    /// already established that the entire word fits in the input.
    pub fn compareLiteral(m: *Assembler, offset: usize, bytes: []const u8) Error!void {
        if (offset > 127) return error.TooLarge;
        std.debug.assert(bytes.len == 1 or bytes.len == 2 or bytes.len == 4);
        if (arm) {
            // LDURB, LDURH or LDUR w8, [x0, #offset]. Offsets are in
            // bytes and need not be aligned, including the final chunk.
            const op: u32 = switch (bytes.len) {
                1 => 0x38400008,
                2 => 0x78400008,
                4 => 0xb8400008,
                else => unreachable,
            };
            try m.word(op | (@as(u32, @intCast(offset)) << 12));
            const lo = if (bytes.len == 1) @as(u16, bytes[0]) else std.mem.readInt(u16, bytes[0..2], .little);
            try m.immediate(.aux, lo);
            if (bytes.len == 4) {
                const hi = std.mem.readInt(u16, bytes[2..4], .little);
                if (hi != 0) try m.word(0x72a00006 | (@as(u32, hi) << 5)); // movk w6,hi,lsl #16
            }
            try m.cmp(.byte, .aux);
        } else {
            if (bytes.len == 2) try m.emit(&.{0x66});
            try m.emit(&.{ if (bytes.len == 1) @as(u8, 0x80) else 0x81, 0x7f, @intCast(offset) }); // cmp [rdi+offset],imm
            try m.emit(bytes);
        }
    }

    /// Replace byte by a predicate bit. The caller has proved the input
    /// is ASCII. Share identical tables, including repeated word tests.
    pub fn lookup(m: *Assembler, table: *const [128]u8) Error!void {
        const id = for (m.tables.items) |*t| {
            if (std.mem.eql(u8, &t.bytes, table)) break t.label;
        } else blk: {
            const id = try m.label();
            try m.tables.append(m.a, .{ .label = id, .bytes = table.* });
            break :blk id;
        };
        if (arm) {
            try m.patch(id);
            try m.word(0x10000006); // adr x6,table
            try m.word(0x386868c8); // ldrb w8,[x6,x8]
        } else {
            try m.emit(&.{ 0x4c, 0x8d, 0x15 }); // lea r10,[rip+table]
            try m.patch(id);
            try m.word(0);
            try m.emit(&.{ 0x41, 0x0f, 0xb6, 0x04, 0x02 }); // movzx eax,[r10+rax]
        }
    }

    pub fn result(m: *Assembler, status: u8) Error!void {
        if (arm) {
            try m.word(0x52800000 | (@as(u32, status) << 5));
            try m.word(0xd65f03c0);
        } else {
            try m.emit(&.{0xb8});
            try m.word(status);
            try m.emit(&.{0xc3});
        }
    }
};
