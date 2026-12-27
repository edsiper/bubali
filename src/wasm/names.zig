//! Optional name subsections describe frames. A malformed debug name
//! never invalidates an otherwise well-formed binary. Keep the original
//! UTF-8 slices in the immutable source and convert only when requested.
const std = @import("std");
const Reader = @import("reader.zig");
const w = @import("types.zig");

fn read(r: *Reader, m: ?*w.Module, wanted: ?u32) w.DecodeError!?w.Name {
    while (!r.eof()) {
        const kind = try r.byte();
        var part = try r.chunk();
        if (kind == 0) {
            if (m) |module| module.module_name = try part.name();
        } else if (kind == 1) {
            const count = try part.count();
            for (0..count) |_| {
                const i = try part.uint();
                const name = try part.take(try part.uint());
                if (!std.unicode.utf8ValidateSlice(name)) continue;
                if (wanted == i) return name;
                if (m) |module| {
                    const n = module.importsOf(.function);
                    if (i >= n and i - n < module.functions.len) module.functions[i - n].name = name;
                }
            }
        }
    }
    return null;
}
pub fn install(m: *w.Module) void {
    for (m.custom) |custom| {
        if (!std.mem.eql(u8, custom.name, "name")) continue;
        var d = w.Diagnostic{};
        var r = Reader{ .bytes = custom.bytes, .diagnostic = &d };
        _ = read(&r, m, null) catch continue;
    }
}
/// Code can fail validation before the custom section is reached.
pub fn lookup(bytes: w.Name, index: u32) ?w.Name {
    if (bytes.len < 8) return null;
    var d = w.Diagnostic{};
    var r = Reader{ .bytes = bytes, .pos = 8, .diagnostic = &d };
    while (!r.eof()) {
        const id = r.byte() catch return null;
        var section = r.chunk() catch return null;
        if (id != 0 or !std.mem.eql(u8, section.name() catch continue, "name")) continue;
        if (read(&section, null, index) catch null) |name| return name;
    }
    return null;
}
pub fn scriptId(m: *w.Module) u32 {
    if (m.script_id) |id| return id;
    const id = std.hash.XxHash32.hash(0, m.source);
    m.script_id = id;
    return id;
}
