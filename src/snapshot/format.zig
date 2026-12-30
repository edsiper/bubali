//! Portable little-endian primitives. The wire format has no Zig struct
//! images, padding, enum bit patterns, VM addresses or executable pages.
const std = @import("std");
const rt = @import("../vm.zig");
const val = @import("../value.zig");
const V = val.Value;
const Allocator = std.mem.Allocator;
const Name = []const u8;

pub const Error = rt.Error || error{
    InvalidSnapshot,
    UnsupportedSnapshotVersion,
    SnapshotIncompatible,
    SnapshotBusy,
    UnsupportedSnapshotState,
    SnapshotTooLarge,
    SnapshotKeyUnavailable,
};

pub const version: u16 = 3;
const magic = "BUBALI\x00\x00";
const header_len = magic.len + 2 + 2 + 4;
const Mac = std.crypto.auth.hmac.sha2.HmacSha256;
pub const Key = [Mac.key_length]u8;
pub const max_bytes = 256 * 1024 * 1024;
pub const max_records = 4 * 1024 * 1024;

// Untrusted storage must not be able to manufacture private runtime slots
// or suspended register files. A host can provide a durable key. Without
// one, engines within a process can exchange images until the process exits.
var process_key: ?Key = null;
var mutex: std.atomic.Mutex = .unlocked;

fn keyFor(options: rt.Options) Error!Key {
    if (options.snapshot_key) |key| return key;
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
    defer mutex.unlock();
    if (process_key == null) {
        const io = options.io orelse std.Io.Threaded.global_single_threaded.io();
        var bytes: Key = undefined;
        io.randomSecure(&bytes) catch return error.SnapshotKeyUnavailable;
        process_key = bytes;
    }
    return process_key.?;
}

pub fn open(options: rt.Options, bytes: Name) Error!Reader {
    if (bytes.len > max_bytes) return error.SnapshotTooLarge;
    if (bytes.len < header_len + Mac.mac_length or !std.mem.startsWith(u8, bytes, magic)) return error.InvalidSnapshot;
    const end = bytes.len - Mac.mac_length;
    var r = Reader{ .data = bytes[0..end], .pos = magic.len };
    r.format = try r.int(u16);
    if (r.format != version and r.format != 2) return error.UnsupportedSnapshotVersion;
    if (try r.int(u16) != 0 or try r.int(u32) != end - header_len) return error.InvalidSnapshot;
    var expected: [Mac.mac_length]u8 = undefined;
    Mac.create(&expected, bytes[0..end], &try keyFor(options));
    if (!std.crypto.timing_safe.eql([Mac.mac_length]u8, expected, bytes[end..][0..Mac.mac_length].*)) return error.InvalidSnapshot;
    return r;
}

pub const Writer = struct {
    a: Allocator,
    buf: std.ArrayList(u8) = .empty,
    scratch: Allocator,
    ids: std.AutoHashMapUnmanaged(V, u32) = .empty,
    nodes: std.ArrayList(V) = .empty,

    pub fn begin(w: *Writer) Error!void {
        try w.raw(magic);
        try w.int(u16, version);
        try w.int(u16, 0);
        try w.int(u32, 0);
    }

    pub fn finish(w: *Writer, options: rt.Options) Error![]u8 {
        w.setSize(header_len - 4);
        var mac: [Mac.mac_length]u8 = undefined;
        Mac.create(&mac, w.buf.items, &try keyFor(options));
        try w.raw(&mac);
        return w.buf.toOwnedSlice(w.a);
    }

    pub fn raw(w: *Writer, data: Name) Error!void {
        if (data.len > max_bytes - w.buf.items.len) return error.SnapshotTooLarge;
        try w.buf.appendSlice(w.a, data);
    }

    pub fn int(w: *Writer, comptime T: type, n: T) Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, n, .little);
        try w.raw(&buf);
    }

    pub fn count(w: *Writer, n: usize) Error!void {
        try w.int(u32, std.math.cast(u32, n) orelse return error.SnapshotTooLarge);
    }

    pub fn setSize(w: *Writer, offset: usize) void {
        std.mem.writeInt(u32, w.buf.items[offset..][0..4], @intCast(w.buf.items.len - offset - 4), .little);
    }

    pub fn bytes(w: *Writer, data: Name) Error!void {
        try w.count(data.len);
        try w.raw(data);
    }

    // Keep only the tag of a reference. Its payload becomes a one-based
    // index. Appending newly encountered nodes makes cycles non-recursive.
    pub fn value(w: *Writer, v: V) Error!void {
        if (v.isNumber() or v.tag() == .primitive) return w.int(u64, v.bits);
        const entry = try w.ids.getOrPut(w.scratch, v);
        if (!entry.found_existing) {
            if (w.nodes.items.len >= max_records) return error.SnapshotTooLarge;
            try w.nodes.append(w.scratch, v);
            entry.value_ptr.* = @intCast(w.nodes.items.len);
        }
        try w.int(u64, wireTag(v) | entry.value_ptr.*);
    }

    pub fn values(w: *Writer, list: []const V) Error!void {
        try w.count(list.len);
        for (list) |v| try w.value(v);
    }

    /// Only pointer-free records and explicit Value references can use
    /// this helper. New pointer fields require an explicit wire encoding.
    pub fn write(w: *Writer, x: anytype) Error!void {
        const T = @TypeOf(x);
        if (T == V) return w.value(x);
        if (T == Name) return w.bytes(x);
        switch (@typeInfo(T)) {
            .void => {},
            .bool => try w.int(u8, @intFromBool(x)),
            .int => try w.int(WireInt(T), x),
            .float => try w.int(@Int(.unsigned, @bitSizeOf(T)), @bitCast(x)),
            .@"enum" => try w.int(u8, @intCast(@backingInt(x))),
            .optional => {
                try w.write(x != null);
                if (x) |present| try w.write(present);
            },
            .array => for (x) |item| try w.write(item),
            .@"struct" => |info| inline for (info.field_names) |field| try w.write(@field(x, field)),
            else => @compileError("missing snapshot encoding for " ++ @typeName(T)),
        }
    }
};

fn WireInt(comptime T: type) type {
    const info = @typeInfo(T).int;
    return @Int(info.signedness, if (T == usize) 64 else if (info.bits <= 8) 8 else if (info.bits <= 16) 16 else if (info.bits <= 32) 32 else if (info.bits <= 64) 64 else 128);
}

pub const Reader = struct {
    format: u16 = version,
    data: Name,
    pos: usize = 0,
    nodes: []const V = &.{},

    pub fn remaining(r: Reader) usize {
        return r.data.len - r.pos;
    }
    pub fn done(r: Reader) Error!void {
        if (r.remaining() != 0) return error.InvalidSnapshot;
    }
    pub fn raw(r: *Reader, n: usize) Error!Name {
        if (n > r.remaining()) return error.InvalidSnapshot;
        defer r.pos += n;
        return r.data[r.pos..][0..n];
    }
    pub fn int(r: *Reader, comptime T: type) Error!T {
        const s = try r.raw(@sizeOf(T));
        return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
    }
    // Check the minimum serialized width before allocating a vector.
    pub fn count(r: *Reader, width: usize) Error!usize {
        const n = try r.int(u32);
        if (n > r.remaining() / width) return error.InvalidSnapshot;
        return n;
    }
    pub fn bytes(r: *Reader) Error!Name {
        return r.raw(try r.int(u32));
    }
    pub fn id(r: *Reader, n: usize) Error!usize {
        const i = try r.int(u32);
        if (i >= n) return error.InvalidSnapshot;
        return i;
    }
    pub fn value(r: *Reader) Error!V {
        const bits = try r.int(u64);
        if (bits < V.boundary) {
            const v = V.num(@bitCast(bits));
            if (v.bits != bits) return error.InvalidSnapshot;
            return v;
        }
        if (bits <= V.empty.bits) return .{ .bits = bits };
        const i = bits & V.pointer_mask;
        if (i == 0 or i > r.nodes.len) return error.InvalidSnapshot;
        const v = r.nodes[@intCast(i - 1)];
        if (wireTag(v) != bits & ~V.pointer_mask) return error.InvalidSnapshot;
        return v;
    }
    pub fn values(r: *Reader, a: Allocator) Error![]V {
        const data = try a.alloc(V, try r.count(8));
        errdefer a.free(data);
        for (data) |*v| v.* = try r.value();
        return data;
    }
    pub fn read(r: *Reader, comptime T: type) Error!T {
        if (T == V) return r.value();
        if (T == Name) return r.bytes();
        switch (@typeInfo(T)) {
            .void => return {},
            .bool => return switch (try r.int(u8)) {
                0 => false,
                1 => true,
                else => error.InvalidSnapshot,
            },
            .int => return std.math.cast(T, try r.int(WireInt(T))) orelse error.InvalidSnapshot,
            .float => return @bitCast(try r.int(@Int(.unsigned, @bitSizeOf(T)))),
            .@"enum" => return std.enums.fromInt(T, try r.int(u8)) orelse error.InvalidSnapshot,
            .optional => |info| return if (try r.read(bool)) try r.read(info.child) else null,
            .array => |info| {
                var x: T = undefined;
                for (&x) |*item| item.* = try r.read(info.child);
                return x;
            },
            .@"struct" => |info| {
                var x: T = undefined;
                inline for (info.field_names, info.field_types) |field, F| @field(x, field) = try r.read(F);
                return x;
            },
            else => @compileError("missing snapshot decoding for " ++ @typeName(T)),
        }
    }
};

// Preserve the object reference encoding independent of the live tag.
fn wireTag(v: V) u64 {
    return if (v.isObject()) 0xfffb000000000000 else v.bits & ~V.pointer_mask;
}
