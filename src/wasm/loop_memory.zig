//! A checked address shared by nearby scalar memory operations within one
//! Wasm loop iteration. AArch64 forms the pointer in x15. On x86-64 r15
//! holds the unsigned i32 index into memory zero at rsi. A failure leaves
//! every address untouched for ordinary dispatch.
const Emit = @import("emit.zig");
const E = Emit.E;
const Source = Emit.Source;
const arm = @import("builtin").cpu.arch == .aarch64;
const ops = @import("ops.zig");

pub fn address(e: *Emit, reg: u8) E!void {
    if (arm) {
        try e.word(0x8b20402f | (@as(u32, reg) << 16)); // add x15,x1,wN,uxtw
    } else {
        try e.emit(&.{ 0x45, 0x89, 0xc7 | ((reg & 7) << 3) }); // mov r15d,rNd
    }
}

pub fn guard(e: *Emit, base: Source, extent: u32) E!u32 {
    // Compute the end in 64 bits, including on a 4 GiB memory.
    try e.load(0, base, false);
    if (arm) {
        try e.word(0x91000064 | (extent << 10)); // add x4,x3,#extent
        try e.word(0x8b03002f); // add x15,x1,x3
        try e.word(0xeb02009f); // cmp x4,x2
    } else {
        try e.emit(&.{ 0x48, 0x8d, 0x88 }); // lea rcx,[rax+extent]
        try e.word(extent);
        try e.emit(&.{ 0x41, 0x89, 0xc7, 0x48, 0x39, 0xd1 }); // mov r15d,eax / cmp rcx,rdx
    }
    return e.skip(.below_equal);
}

pub fn access(e: *Emit, operation: u16, offset: u32, value: Source) E!void {
    const size = ops.width(operation);
    const write = operation >= 0x36;
    // Float transfers are bit copies too. Loads can stay in integer
    // registers until a consumer requires a floating-point operand.
    const direct = value == .gpr;
    if (write and !direct) try e.load(0, value, size == 8);
    if (arm) {
        const target: u32 = if (direct) value.gpr else 3;
        const code: u32 = if (write) switch (size) {
            1 => 0x39000000,
            2 => 0x79000000,
            4 => 0xb9000000,
            8 => 0xf9000000,
            else => unreachable,
        } else switch (operation) {
            0x2c => 0x39c00000,
            0x2e => 0x79c00000,
            0x30 => 0x39800000,
            0x32 => 0x79800000,
            0x34 => 0xb9800000,
            else => switch (size) {
                1 => 0x39400000,
                2 => 0x79400000,
                4 => 0xb9400000,
                8 => 0xf9400000,
                else => unreachable,
            },
        };
        if (offset % size == 0) {
            try e.word(code | ((offset / size) << 10) | (15 << 5) | target);
        } else {
            try e.word(0x910001e4 | (offset << 10)); // add x4,x15,#offset
            try e.word(code | (4 << 5) | target);
        }
    } else {
        const reg: u8 = if (direct) value.gpr & 7 else 0;
        const wide = size == 8 or operation == 0x30 or operation == 0x32 or operation == 0x34;
        const rex: u8 = 0x42 | @as(u8, if (wide) 8 else 0) | @as(u8, if (direct) 4 else 0);
        if (write and size == 2) try e.byte(0x66);
        try e.byte(rex);
        if (write) try e.byte(if (size == 1) 0x88 else 0x89) else if (size <= 2) {
            try e.emit(&.{ 0x0f, switch (operation) {
                0x2c, 0x30 => 0xbe,
                0x2e, 0x32 => 0xbf,
                else => if (size == 1) @as(u8, 0xb6) else 0xb7,
            } });
        } else try e.byte(if (operation == 0x34) 0x63 else 0x8b);
        const mod: u8 = if (offset == 0) 0 else if (offset <= 127) 0x40 else 0x80;
        try e.emit(&.{ mod | (reg << 3) | 4, 0x3e }); // [rsi+r15+offset]
        if (mod == 0x40) try e.byte(@intCast(offset)) else if (mod != 0) try e.word(offset);
    }
    if (!write and !direct) try e.saveInt(value);
}
