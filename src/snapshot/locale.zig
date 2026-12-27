//! Store locale and time-zone identifiers. Offsets into compiled CLDR and
//! collation data are local to this build and are rebuilt on load.
const std = @import("std");
const rt = @import("../vm.zig");
const mem = @import("../heap.zig");
const cldr = @import("../cldr.zig");
const opt = @import("../intl_options.zig");
const V = @import("../value.zig").Value;
const fmt = @import("format.zig");
const Error = fmt.Error;
const fields = .{ "kind", "locale_id", "config", "bound", "input", "extra", "cursor" };
const Table = enum { none, main, shell };

pub fn save(w: *fmt.Writer, s: *const opt.State) Error!void {
    inline for (fields) |field| try w.write(@field(s, field));
    try w.bytes(s.tz.id);
    if (!s.data.exists()) return w.write(Table.none);
    inline for (.{ Table.main, Table.shell }) |kind| {
        const table = cldr.table(@tagName(kind));
        for (0..table.len()) |i| {
            if (table.at(i).index != s.data.index) continue;
            try w.write(kind);
            return w.bytes(table.key(i));
        }
    }
    return error.UnsupportedSnapshotState;
}

pub fn load(vm: *rt.Engine, r: *fmt.Reader, s: *opt.State) Error!void {
    inline for (fields) |field| @field(s, field) = try r.read(@FieldType(opt.State, field));
    const zone = try r.bytes();
    if (zone.len > 256) return error.InvalidSnapshot;
    s.tz = try @import("../temporal_zone.zig").find(vm, zone);
    const table = try r.read(Table);
    if (table != .none) {
        s.data = cldr.table(@tagName(table)).get(try r.bytes());
        if (!s.data.exists()) return error.SnapshotIncompatible;
    }
    if (s.kind != .Segments and s.kind != .SegmentIterator and !s.locale_id.isString()) return error.InvalidSnapshot;
    if (!s.config.is(V.undef) and !s.config.isObject()) return error.InvalidSnapshot;
}

pub fn validate(obj: *mem.Object) Error!void {
    const s = obj.data.intl;
    const items = obj.items.items;
    switch (s.kind) {
        .Collator => {
            const Sensitivity = @FieldType(@import("../collation.zig").Options, "sensitivity");
            if (std.meta.stringToEnum(Sensitivity, s.str("sensitivity")) == null) return error.InvalidSnapshot;
            @import("../intl_collator.zig").prepare(s);
        },
        .SegmentIterator => {
            if (!s.input.isObject()) return error.InvalidSnapshot;
            const segments = mem.Object.from(s.input);
            if (segments.data != .intl or segments.data.intl.kind != .Segments or s.cursor > segments.items.items.len / 3) return error.InvalidSnapshot;
        },
        .Segments, .Segmenter => {
            if (std.meta.stringToEnum(@import("../segmentation.zig").Mode, s.str("granularity")) == null) return error.InvalidSnapshot;
            if (s.kind == .Segmenter) return;
            if (!s.input.isString() or items.len % 3 != 0) return error.InvalidSnapshot;
            var previous = [2]usize{ 0, 0 };
            for (0..items.len / 3) |i| {
                for (&previous, 0..) |*last, j| {
                    const v = items[3 * i + j];
                    if (!v.isNumber() or !(v.asNum() > @as(f64, @floatFromInt(last.*)) and v.asNum() <= @as(f64, @floatFromInt(s.input.bytes().len))) or
                        @trunc(v.asNum()) != v.asNum()) return error.InvalidSnapshot;
                    last.* = @intFromFloat(v.asNum());
                }
            }
        },
        .v8BreakIterator => {
            if (!s.input.isString() or s.cursor > s.input.bytes().len or !s.bound.isNumber() or !s.extra.isNumber()) return error.InvalidSnapshot;
            const methods = @import("../intl_break.zig").keys.len;
            if (items.len != 0 and items.len < methods) return error.InvalidSnapshot;
        },
        else => {},
    }
}
