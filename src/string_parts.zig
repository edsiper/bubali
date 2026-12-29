//! Size and copy consecutive primitives without any observable conversion.
//! The source must stay dense and stable until the write completes.
const std = @import("std");
const ops = @import("operations.zig");
const val = @import("value.zig");
const V = val.Value;
const Parts = @This();

bytes: usize,
units: usize,
integers: bool = false,

fn digits(buffer: *[11]u8, value: V) []const u8 {
    const i: i32 = @intFromFloat(value.asNum());
    if (ops.integerString(i)) |hit| return hit.bytes();
    return @import("text.zig").shortInteger(buffer, i);
}

/// Leave both counts unchanged on failure so a caller can publish
/// the prefix and resume immediately before the rejected element.
pub inline fn add(p: *Parts, part: V) bool {
    if (part.isString()) {
        const piece = part.ptr(val.String);
        if (piece.data.len > ops.max_string_bytes - p.bytes) return false;
        p.bytes += piece.data.len;
        p.units += piece.length;
        return true;
    }
    if (!part.isSmallInteger()) return false;
    var buffer: [11]u8 = undefined;
    const n = digits(&buffer, part).len;
    if (n > ops.max_string_bytes - p.bytes) return false;
    p.bytes += n;
    p.units += n;
    p.integers = true;
    return true;
}

pub const Writer = struct {
    items: []const V,
    integers: bool,
    prefix: []const u8 = "",
    // A non-null separator also allows null and undefined elements.
    separator: ?[]const u8 = null,

    pub fn fill(w: Writer, out: []u8) void {
        if (w.separator) |sep| {
            if (w.integers) w.copy(out, true, sep, true) else w.copy(out, true, sep, false);
        } else if (w.integers) {
            w.copy(out, false, "", true);
        } else {
            w.copy(out, false, "", false);
        }
    }

    inline fn copy(w: Writer, out: []u8, comptime join: bool, sep: []const u8, comptime integers: bool) void {
        @memcpy(out[0..w.prefix.len], w.prefix);
        var pos = w.prefix.len;
        for (w.items, 0..) |part, i| {
            if (join) {
                if (i != 0) {
                    @memcpy(out[pos..][0..sep.len], sep);
                    pos += sep.len;
                }
                // Only Array.prototype.join treats nullish values as empty.
                if (part.nullish()) continue;
            }
            var buffer: [11]u8 = undefined;
            const bytes = if (integers and !part.isString()) digits(&buffer, part) else part.bytes();
            @memcpy(out[pos..][0..bytes.len], bytes);
            pos += bytes.len;
        }
        std.debug.assert(pos == out.len);
    }
};
