const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const text = @import("text.zig");
const Name = []const u8;

fn reserved(byte: u8) bool {
    return std.mem.findScalar(u8, ";/?:@&=+$,#", byte) != null;
}

fn safe(cp: u21, legacy: bool, component: bool) bool {
    if (cp > 127) return false;
    const c: u8 = @intCast(cp);
    if (std.ascii.isAlphanumeric(c)) return true;
    if (legacy) return std.mem.findScalar(u8, "@*_+-./", c) != null;
    return std.mem.findScalar(u8, "-_.!~*'()", c) != null or (!component and reserved(c));
}

fn percent(a: std.mem.Allocator, out: *text.Bytes, cp: u21) !void {
    const hex = "0123456789ABCDEF";
    try out.append(a, '%');
    if (cp > 255) {
        try out.append(a, 'u');
        try out.append(a, hex[(cp >> 12) & 15]);
        try out.append(a, hex[(cp >> 8) & 15]);
    }
    try out.append(a, hex[(cp >> 4) & 15]);
    try out.append(a, hex[cp & 15]);
}

fn encode(vm: *VM, s: Name, legacy: bool, component: bool) Error!V {
    const a = vm.temp();
    var out: text.Bytes = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const cp = if (legacy) text.read(s, &i) else text.codePoint(s, &i);
        if (safe(cp, legacy, component)) {
            try out.append(a, @intCast(cp));
        } else if (legacy) {
            try percent(a, &out, cp);
        } else {
            var bytes: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &bytes) catch return vm.fail(.uri_error, "URI malformed");
            for (bytes[0..n]) |byte| try percent(a, &out, byte);
        }
    }
    return vm.str(out.items);
}

fn hexValue(s: Name, len: usize) ?u21 {
    if (s.len < len) return null;
    var cp: u21 = 0;
    for (s[0..len]) |c| {
        const digit = text.digit(c);
        if (digit >= 16) return null;
        cp = cp * 16 + digit;
    }
    return cp;
}

fn decode(vm: *VM, s: Name, legacy: bool, component: bool) Error!V {
    const a = vm.temp();
    var out: text.Bytes = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '%') {
            try out.append(a, s[i]);
            i += 1;
            continue;
        }
        if (legacy) {
            const long = i + 1 < s.len and s[i + 1] == 'u';
            const n: usize = if (long) 4 else 2;
            const start = i + @as(usize, if (long) 2 else 1);
            if (hexValue(s[start..], n)) |cp| {
                try text.append(&out, a, cp);
                i = start + n;
            } else {
                try out.append(a, '%');
                i += 1;
            }
            continue;
        }
        const start = i;
        var bytes: [4]u8 = undefined;
        var n: usize = 1;
        var j: usize = 0;
        while (j < n) : (j += 1) {
            if (i >= s.len or s[i] != '%') return vm.fail(.uri_error, "URI malformed");
            bytes[j] = @intCast(hexValue(s[i + 1 ..], 2) orelse return vm.fail(.uri_error, "URI malformed"));
            if (j == 0) n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return vm.fail(.uri_error, "URI malformed");
            i += 3;
        }
        const cp = std.unicode.utf8Decode(bytes[0..n]) catch return vm.fail(.uri_error, "URI malformed");
        if (cp < 128 and !component and reserved(@intCast(cp))) {
            try out.appendSlice(a, s[start..i]);
        } else try text.append(&out, a, cp);
    }
    return vm.str(out.items);
}

pub fn invoke(vm: *VM, name: Name, value: V) Error!V {
    const s = try vm.string(value);
    const legacy = std.mem.endsWith(u8, name, "escape");
    const component = std.mem.endsWith(u8, name, "Component");
    return if (name[0] == 'e') encode(vm, s, legacy, component) else decode(vm, s, legacy, component);
}
