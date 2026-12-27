//! Intl.Collator and String.prototype.localeCompare.
const std = @import("std");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Name = []const u8;
const eq = @import("text.zig").eq;
const opt = @import("intl_options.zig");
const State = opt.State;
const loc = @import("intl_locale.zig");
const col = @import("collation.zig");
pub fn init(vm: *VM, s: *State, m: *opt.Match, o: V, usage: Name) Error!void {
    const option = if (try opt.unicodeOption(vm, o, "collation")) |co| try std.ascii.allocLowerString(vm.temp(), co) else "";
    const numeric = try opt.boolean(vm, o, "numeric");
    const first = try opt.option(vm, o, "caseFirst", &loc.cases, null);
    const lang = m.selected.base.lang;
    // d8 preserves a valid, unoverridden extension on the resolved
    // locale even though a search collator uses its own ordering.
    const search = eq(usage, "search");
    const available: []const Name = if (search and !vm.options.dialect.d8) &.{} else loc.collations(lang);
    const co = m.requested.get("co") orelse "";
    const fallback: Name = if (eq(usage, "sort") and eq(lang, "zh")) @import("intl_order.zig").chineseDefault(m.selected.base.script, m.selected.base.region) else "default";
    const selected = try m.key(vm, "co", if (opt.oneOf(option, available)) option else null, opt.oneOf(co, available), fallback);
    const kn = m.requested.get("kn");
    const numeric_name = try m.key(vm, "kn", if (numeric) |n| if (n) "" else "false" else null, kn != null and (kn.?.len == 0 or eq(kn.?, "false")), "false");
    const kf = try m.key(vm, "kf", first, opt.oneOf(m.requested.get("kf") orelse "", &loc.cases), if (eq(usage, "sort") and (eq(lang, "da") or eq(lang, "mt"))) "upper" else "false");
    try s.put(vm, "usage", usage);
    try s.put(vm, "sensitivity", try m.string(vm, o, "sensitivity", &.{ "base", "accent", "case", "variant" }, "variant"));
    try s.set(vm, "ignorePunctuation", V.boolean(try opt.boolean(vm, o, "ignorePunctuation") orelse (eq(usage, "sort") and eq(lang, "th"))));
    try s.put(vm, "collation", if (search) "default" else selected);
    try s.set(vm, "numeric", V.boolean(numeric_name.len == 0));
    try s.put(vm, "caseFirst", kf);
}
pub fn prepare(s: *State) void {
    s.collator = .init(.{
        .lang = std.mem.sliceTo(s.locale_id.bytes(), '-'),
        .locale = s.locale_id.bytes(),
        .collation = s.str("collation"),
        .sensitivity = std.meta.stringToEnum(@FieldType(col.Options, "sensitivity"), s.str("sensitivity")).?,
        .search = eq(s.str("usage"), "search"),
        .upper_first = eq(s.str("caseFirst"), "upper"),
        .lower_first = eq(s.str("caseFirst"), "lower"),
        .ignore_punctuation = s.get("ignorePunctuation").is(V.yes),
        .numeric = s.get("numeric").is(V.yes),
    });
}

pub fn compare(vm: *VM, s: *const State, x: Name, y: Name) Error!V {
    if (eq(x, y)) return V.zero;
    if (s.collator.asciiOrder(x, y)) |result| return number(result);
    const options = s.collator.options();
    // Comparison can run many times inside a native sort with no VM
    // safepoint between calls. Release both keys before returning.
    var storage: [4096]u8 = undefined;
    var small = std.heap.FixedBufferAllocator.init(&storage);
    if (x.len + y.len < 256) {
        if (order(small.allocator(), x, y, options)) |result| return result else |err| switch (err) {
            error.OutOfMemory => {},
        }
    }
    try vm.work(128 * (x.len + y.len));
    var arena = std.heap.ArenaAllocator.init(vm.heap.workingAllocator());
    defer arena.deinit();
    return order(arena.allocator(), x, y, options);
}

fn order(a: std.mem.Allocator, x: Name, y: Name, options: col.Options) std.mem.Allocator.Error!V {
    const one = try col.Key.make(a, x, options);
    const two = try col.Key.make(a, y, options);
    return number(one.order(two));
}

fn number(result: std.math.Order) V {
    return V.int(switch (result) {
        .lt => @as(i32, -1),
        .eq => 0,
        .gt => 1,
    });
}
