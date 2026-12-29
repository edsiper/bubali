//! RegExp intrinsics and the matching protocols shared by String methods.
const std = @import("std");
const bc = @import("bytecode.zig");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const mem = @import("heap.zig");
const Object = mem.Object;
const Name = mem.Name;
const V = @import("value.zig").Value;
const String = @import("value.zig").String;
const pattern = @import("pattern.zig");
const matcher = @import("pattern_match.zig");
const text = @import("text.zig");
const eq = text.eq;
const b = @import("builtins.zig");
const arg = b.arg;
const ops = @import("operations.zig");
const iter = @import("iterator.zig");
const strings = @import("strings.zig");
const buffers = @import("buffers.zig");

const attributes = [_]struct { Name, u8 }{
    .{ "hasIndices", 'd' }, .{ "global", 'g' },      .{ "ignoreCase", 'i' }, .{ "linear", 'l' }, .{ "multiline", 'm' }, .{ "dotAll", 's' },
    .{ "unicode", 'u' },    .{ "unicodeSets", 'v' }, .{ "sticky", 'y' },
};
fn has(s: Name, c: u8) bool {
    return std.mem.findScalar(u8, s, c) != null;
}

fn legacyAccessor(vm: *VM, key: Name, slot: usize) Error!void {
    const a = vm.storage.allocator();
    const get = try b.native(vm, .regexp_legacy, try std.mem.concat(a, u8, &.{ "get ", key }), 0, V.int(slot));
    const set = if (slot == 11 or vm.options.dialect.d8) try b.native(vm, .regexp_legacy, try std.mem.concat(a, u8, &.{ "set ", key }), 1, V.int(slot)) else V.undef;
    try Object.from(vm.realm.regexp_ctor).put(vm.a, key, .{ .enumerable = false, .accessor = true, .writable = false, .get = get, .set = set });
}

// Static match properties need the original subject, even when a script
// assigns RegExp.input or modifies the array returned by exec. Keep only
// the two strings and offsets, materializing requested captures on demand.
pub const LastMatch = struct {
    input: V = V.undef,
    subject: V = V.undef,
    spans: [22]usize = @splat(pattern.none),
    count: usize = 0,
};

pub fn legacy(vm: *VM, n: mem.Native, this: V, args: []const V) Error!V {
    if (!vm.realm.regexp_ctor.is(this)) return vm.typeError("Incompatible RegExp static receiver");
    const r = &vm.realm.last_match;
    const i: usize = @intFromFloat(n.data.asNum());
    if (n.name[0] == 's') {
        if (i != 11) return V.undef;
        r.input = try subjectString(vm, arg(args, 0));
        return V.undef;
    }
    const value = if (i == 11) r.input else r.subject;
    if (value.is(V.empty)) return vm.typeError("Legacy RegExp state is unavailable");
    if (value.is(V.undef)) return vm.str("");
    if (i == 11) return value;
    const s = value.bytes();
    if (i == 12) return vm.heap.stringSpan(value, s[0..r.spans[0]]);
    if (i == 13) return vm.heap.stringSpan(value, s[r.spans[1]..]);
    if ((i < 10 and i >= r.count) or (i == 10 and r.count <= 1)) return vm.str("");
    const begin = r.spans[i * 2];
    const end = r.spans[i * 2 + 1];
    if (begin == pattern.none or end == pattern.none) return vm.str("");
    return vm.heap.stringSpan(value, s[begin..end]);
}

pub fn saveMatch(vm: *VM, this: V, subject: V, offsets: []const usize) void {
    if (Object.from(this).realm != vm.realm) return;
    const r = &vm.realm.last_match;
    if (!Object.from(this).data.regexp.legacy) {
        r.input = V.empty;
        r.subject = V.empty;
        return;
    }
    legacyMatch(vm, subject, offsets);
}

fn legacyMatch(vm: *VM, subject: V, offsets: []const usize) void {
    const r = &vm.realm.last_match;
    r.input = subject;
    r.subject = subject;
    r.count = offsets.len / 2;
    const n = @min(offsets.len, 20);
    @memcpy(r.spans[0..n], offsets[0..n]);
    if (offsets.len > 2) @memcpy(r.spans[20..22], offsets[offsets.len - 2 ..]);
}

pub fn install(vm: *VM) Error!void {
    const proto = vm.proto(.regexp);
    vm.realm.regexp_ctor = try vm.get(proto, "constructor");
    try buffers.species(vm, vm.realm.regexp_ctor);
    const long = [_]Name{ "lastMatch", "lastParen", "input", "leftContext", "rightContext" };
    const short = [_]Name{ "$&", "$+", "$_", "$`", "$'" };
    for (long, short, [_]usize{ 0, 10, 11, 12, 13 }) |key, alias, i| {
        try legacyAccessor(vm, key, i);
        try legacyAccessor(vm, alias, i);
    }
    inline for (1..10) |i| try legacyAccessor(vm, std.fmt.comptimePrint("${d}", .{i}), i);
    try b.methods(vm, vm.realm.regexp_ctor, .regexp, &.{.{ "escape", 1 }});
    try b.methods(vm, proto, .regexp, &.{ .{ "exec", 1 }, .{ "test", 1 }, .{ "toString", 0 }, .{ "compile", 2 } });
    try buffers.getter(vm, proto, "source", .regexp, "get source", V.undef);
    try buffers.getter(vm, proto, "flags", .regexp, "get flags", V.undef);
    for (attributes) |item| {
        if (item[1] == 'l' and !vm.options.dialect.linear_regexp) continue;
        const name = try std.mem.concat(vm.storage.allocator(), u8, &.{ "get ", item[0] });
        try buffers.getter(vm, proto, item[0], .regexp, name, V.undef);
    }
    inline for (.{ rt.Symbol.match, rt.Symbol.matchAll, rt.Symbol.search, rt.Symbol.split, rt.Symbol.replace }) |symbol| {
        const name = "[Symbol." ++ @tagName(symbol) ++ "]";
        const len = if (symbol == .split or symbol == .replace) 2 else 1;
        try b.symbolMethod(vm, proto, symbol, try b.native(vm, .regexp, name, len, V.undef));
    }
    const holder = Object.from(proto);
    vm.realm.regexp_exec_index = holder.props.getIndex("exec").?;
    vm.realm.regexp_replace_index = holder.props.getIndex(vm.sym(.replace).bytes()).?;
    vm.realm.regexp_revision = vm.heap.revision(holder) orelse 0;
}

// The only own property of a fresh RegExp is non-configurable lastIndex.
// Any shadow, prototype swap or redefinition of a getter sends the lookup
// to the full protocol. Plain data writes can keep a prototype revision,
// so inspect the live exec slot before eliding that call.
fn pristine(vm: *VM, this: V) bool {
    if (!isRegexp(this)) return false;
    const obj = Object.from(this);
    const proto = vm.proto(.regexp);
    const revision = vm.realm.regexp_revision;
    return obj.realm == vm.realm and obj.proto.is(proto) and obj.props.count() == 1 and
        revision != 0 and Object.from(proto).header.revision == revision;
}

fn originalExec(vm: *VM, method: V) bool {
    if (!method.isObject()) return false;
    const obj = Object.from(method);
    return obj.realm == vm.realm and obj.data == .native and
        obj.data.native.family == .regexp and eq(obj.data.native.name, "exec");
}

fn standardExec(vm: *VM, this: V) bool {
    return pristine(vm, this) and originalExecSlot(vm);
}

fn originalExecSlot(vm: *VM) bool {
    const d = Object.from(vm.proto(.regexp)).props.at(vm.realm.regexp_exec_index);
    return !d.accessor and originalExec(vm, d.value);
}

// RegExp.prototype.test performs an indirect call to exec. Protect the
// prototype and the original method while the caller is optimized. A
// live method check also covers writes that preserve a dictionary slot.
fn watchedExec(f: *rt.Frame, this: V) bool {
    const vm = f.vm;
    if (!pristine(vm, this)) return false;
    const proto = Object.from(vm.proto(.regexp));
    const desc = proto.props.at(vm.realm.regexp_exec_index);
    if (desc.accessor or !desc.value.isObject()) return false;
    const img = f.code.optimized orelse return originalExec(vm, desc.value);
    if (img.regexp_guard == null) {
        if (!originalExec(vm, desc.value)) return false;
        img.regexp_guard = @import("jit_watch.zig").install(vm, f.code, &.{ proto, Object.from(desc.value) });
        return true;
    }
    const guard = img.regexp_guard.?;
    if (guard.realm != vm.realm or guard.link == null) return originalExec(vm, desc.value);
    if (Object.from(desc.value).header.revision != guard.ids[1]) return false;
    vm.stats.regexp_prototype_hits += 1;
    return true;
}

fn make(vm: *VM, proto: V, data: mem.Pattern) Error!V {
    return vm.heap.object(proto, .{ .regexp = data });
}

pub fn literal(vm: *VM, program: *const pattern.Program, owner: ?*bc.Program) Error!V {
    return make(vm, vm.proto(.regexp), .{ .program = program, .unit = owner });
}

fn compile(vm: *VM, source: Name, flags: Name) Error!mem.Pattern {
    if (vm.regexp_cache.lookup(source, flags, vm.options.dialect)) |owner| {
        vm.stats.regexp_cache_hits += 1;
        return .{ .program = owner.program, .owner = owner };
    }
    var arena = std.heap.ArenaAllocator.init(vm.heap.payloadAllocator());
    errdefer arena.deinit();
    const a = arena.allocator();
    const code = pattern.compileWith(a, try a.dupe(u8, source), try a.dupe(u8, flags), vm.options.dialect) catch |err| switch (err) {
        error.NonLinear => return vm.fail(.syntax_error, try std.mem.concat(vm.temp(), u8, &.{ "Invalid regular expression: /", source, "/", flags, ": Cannot be executed in linear time" })),
        error.NegatedStringSet => return vm.fail(.syntax_error, try std.mem.concat(vm.temp(), u8, &.{ "Invalid regular expression: /", source, "/", flags, ": Negated character class may contain strings" })),
        error.UnterminatedGroup => return vm.fail(.syntax_error, if (vm.options.dialect.d8) try std.mem.concat(vm.temp(), u8, &.{ "Invalid regular expression: /", source, "/", flags, ": Unterminated group" }) else "Invalid regular expression"),
        error.InvalidPattern => return vm.fail(.syntax_error, "Invalid regular expression"),
        else => return error.OutOfMemory,
    };
    const owner = try a.create(@import("pattern_cache.zig").Owner);
    owner.* = .{ .program = code, .arena = arena, .dialect = vm.options.dialect };
    vm.heap.external_since_gc +|= arena.queryCapacity();
    vm.regexp_cache.insert(owner);
    return .{ .program = code, .owner = owner };
}

pub fn dynamic(vm: *VM, source: Name, flags: Name, proto: V) Error!V {
    const data = try compile(vm, source, flags);
    errdefer data.owner.?.release();
    return make(vm, proto, data);
}

fn isRegexp(v: V) bool {
    return v.isObject() and Object.from(v).data == .regexp;
}

pub fn construct(vm: *VM, args: []const V, target: V) Error!V {
    const input = arg(args, 0);
    var flags = arg(args, 1);
    const regex = try strings.isRegExp(vm, input);
    if (target.is(V.undef) and regex and flags.is(V.undef) and (try vm.get(input, "constructor")).is(vm.realm.regexp_ctor)) return input;
    var value = input;
    if (isRegexp(input)) {
        const program = Object.from(input).data.regexp.program;
        value = try vm.str(program.source);
        if (flags.is(V.undef)) flags = try vm.str(program.options);
    } else if (regex) {
        value = try vm.get(input, "source");
        if (flags.is(V.undef)) flags = try vm.get(input, "flags");
    }
    const proto = try vm.prototypeFrom(if (target.is(V.undef)) vm.realm.regexp_ctor else target, .regexp);
    const raw = if (value.is(V.undef)) "" else try vm.string(value);
    const options = if (flags.is(V.undef)) "" else try vm.string(flags);
    const result = try dynamic(vm, raw, options, proto);
    Object.from(result).data.regexp.legacy = target.is(V.undef) or target.is(vm.realm.regexp_ctor);
    return result;
}

fn recompile(vm: *VM, this: V, input: V, flags: V) Error!V {
    if (!isRegexp(this) or Object.from(this).realm != vm.realm or !Object.from(this).data.regexp.legacy) return vm.typeError("Incompatible RegExp.compile receiver");
    const result = if (isRegexp(input)) blk: {
        if (!flags.is(V.undef)) return vm.typeError("Cannot supply flags to compile a RegExp");
        const src = Object.from(input).data.regexp.program;
        break :blk try compile(vm, src.source, src.options);
    } else try compile(vm, if (input.is(V.undef)) "" else try vm.string(input), if (flags.is(V.undef)) "" else try vm.string(flags));
    const re = Object.from(this).data.regexp;
    if (re.owner) |owner| owner.release();
    // Recompilation changes the pattern, leaving the receiver's published
    // descriptor in place. The final Set can throw on a frozen lastIndex.
    re.program = result.program;
    re.owner = result.owner;
    re.unit = result.unit;
    try vm.set(this, "lastIndex", V.zero);
    return this;
}

fn appendEscape(vm: *VM, out: *text.Bytes, c: u21, wide: bool) Error!void {
    const digits = "0123456789abcdef";
    try out.appendSlice(vm.temp(), if (wide) "\\u" else "\\x");
    if (wide) {
        try out.append(vm.temp(), digits[(c >> 12) & 15]);
        try out.append(vm.temp(), digits[(c >> 8) & 15]);
    }
    try out.append(vm.temp(), digits[(c >> 4) & 15]);
    try out.append(vm.temp(), digits[c & 15]);
}

fn escape(vm: *VM, value: V) Error!V {
    if (!value.isString()) return vm.typeError("RegExp.escape requires a string");
    const s = value.bytes();
    const a = vm.temp();
    var out: text.Bytes = .empty;
    var pos: usize = 0;
    while (pos < s.len) {
        const first = pos == 0;
        const cp = text.codePoint(s, &pos);
        if (cp <= 127) {
            const c: u8 = @intCast(cp);
            if ((first and std.ascii.isAlphanumeric(c)) or has(" ,-#&!%:;@~'`\"=<>", c)) {
                try appendEscape(vm, &out, cp, false);
            } else if (c >= 9 and c <= 13) {
                try out.append(a, '\\');
                try out.append(a, "tnvfr"[c - 9]);
            } else {
                if (has("^$\\.*+?()[]{}|/", c)) try out.append(a, '\\');
                try out.append(a, c);
            }
        } else if ((cp >= 0xd800 and cp <= 0xdfff) or text.isSpace(cp)) {
            try appendEscape(vm, &out, cp, cp > 255);
        } else try text.append(&out, a, cp);
    }
    return vm.str(out.items);
}

fn sourceString(vm: *VM, s: Name) Error!V {
    if (s.len == 0) return vm.str("(?:)");
    var pos: usize = 0;
    var out: text.Bytes = .empty;
    var escaped = false;
    var bracket = false;
    while (pos < s.len) {
        const c = text.read(s, &pos);
        if (text.isLine(c)) {
            if (!escaped) try out.append(vm.temp(), '\\');
            try out.appendSlice(vm.temp(), switch (c) {
                10 => "n",
                13 => "r",
                0x2028 => "u2028",
                else => "u2029",
            });
        } else {
            if (!escaped) {
                if (c == '[') bracket = true;
                if (c == ']') bracket = false;
                if (c == '/' and !bracket) try out.append(vm.temp(), '\\');
            }
            try text.appendUnit(&out, vm.temp(), c);
        }
        escaped = c == '\\' and !escaped;
    }
    return vm.str(out.items);
}

fn getter(vm: *VM, this: V, name: Name) Error!V {
    if (eq(name, "flags")) {
        var flags: [attributes.len]u8 = undefined;
        var n: usize = 0;
        const direct = vm.options.fuel == 0 and vm.options.interrupt == null and
            !vm.callLimitReached() and pristine(vm, this);
        for (attributes) |attr| {
            if (attr[1] == 'l' and !vm.options.dialect.linear_regexp) continue;
            if (direct) {
                if (!has(Object.from(this).data.regexp.program.options, attr[1])) continue;
            } else if (!ops.truthy(try vm.get(this, attr[0]))) continue;
            flags[n] = attr[1];
            n += 1;
        }
        return vm.str(flags[0..n]);
    }
    if (this.is(vm.proto(.regexp))) return if (eq(name, "source")) vm.str("(?:)") else V.undef;
    if (!isRegexp(this)) return vm.typeError("Expected a RegExp");
    const prog = Object.from(this).data.regexp.program;
    if (eq(name, "source")) return sourceString(vm, prog.source);
    for (attributes) |attr| if (eq(name, attr[0])) return V.boolean(has(prog.options, attr[1]));
    unreachable;
}

fn subjectString(vm: *VM, v: V) Error!V {
    return if (v.isString()) v else vm.str(try vm.string(v));
}

fn buildCaptures(vm: *VM, subject: V, program: *const pattern.Program, offsets: []const usize, index: usize, indices: bool) Error!V {
    const s = subject.bytes();
    const array = try vm.object(.array, .array);
    const obj = Object.from(array);
    try obj.initElements(&vm.heap, &.{}, program.groups.len, null);
    var groups = V.undef;
    for (program.groups, 0..) |name, i| {
        const start = offsets[i * 2];
        const end = offsets[i * 2 + 1];
        const capture = if (start == pattern.none or end == pattern.none) V.undef else if (!indices) try vm.heap.stringSpan(subject, s[start..end]) else blk: {
            const meta = subject.ptr(String);
            break :blk try vm.array(&.{ V.int(meta.unitsBefore(start)), V.int(meta.unitsBefore(end)) });
        };
        obj.itemList().appendAssumeCapacity(capture);
        if (name.len != 0) {
            if (groups.is(V.undef)) groups = try vm.heap.object(V.nil, .ordinary);
            if (!capture.is(V.undef) or !Object.from(groups).props.contains(name)) try vm.put(groups, name, capture);
        }
    }
    obj.data.array.length = @intCast(obj.itemSlice().len);
    if (indices) {
        try obj.put(vm.a, "groups", .{ .value = groups });
    } else {
        const has_indices = program.flags.indices;
        const data = [_]V{ V.int(index), subject, groups, if (has_indices) try buildCaptures(vm, subject, program, offsets, index, true) else V.undef };
        const count: usize = if (has_indices) 4 else 3;
        const site = &vm.heap.shapes_table.?.match_result[@intFromBool(has_indices)];
        if (site.*) |layout| {
            const slots = try vm.heap.payloadAllocator().alloc(V, layout.capacity());
            @memcpy(slots[0..count], data[0..count]);
            obj.props.layout = layout;
            obj.props.storage.slots = slots.ptr;
        } else {
            const keys = [_]Name{ "index", "input", "groups", "indices" };
            for (0..count) |i| try obj.put(vm.a, keys[i], .{ .value = data[i] });
            site.* = obj.props.layout;
        }
    }
    return array;
}

// lastIndex is always an own, non-configurable data property. Look
// it up again after conversion, which may have changed writability or
// reallocated the object's dictionary. Keep normal strictness on failure.
fn lastIndex(vm: *VM, this: V, value: V) Error!void {
    if (Object.from(this).props.valuePtr("lastIndex", true)) |slot| {
        slot.* = value;
    } else try vm.set(this, "lastIndex", value);
}

const native = @import("jit_pattern.zig");
const Match = struct {
    offsets: []const usize,
    index: usize,
    program: *const pattern.Program,
};

// A RegExp's initial dictionary starts with the non-configurable lastIndex.
// Extra properties cannot move it. Require both conversion and assignment
// to be inert before keeping the pointer across one or more matches.
fn numericIndex(obj: *Object) ?*V {
    const d = &obj.props.storage.dict.?.values()[0];
    return if (d.writable and d.value.isNumber()) &d.value else null;
}

pub const ExecResult = enum { array, test_match, index };

// A generated caller has already validated the native callee and fuel.
// Require inert lastIndex reads and writes. Test performs a second
// method lookup and call, so it also needs the normal exec protocol.
pub fn inlineExec(frame: *rt.Frame, this: V, subject: V, comptime result: ExecResult, comptime in_region: bool) Error!?V {
    const test_only = result == .test_match;
    const vm = frame.vm;
    if (in_region and (!subject.isString() or vm.needsCollection())) return null;
    if (test_only) {
        if (vm.options.max_call_depth -| vm.call_depth < 2 or !watchedExec(frame, this)) return null;
    } else if (!isRegexp(this)) return null;
    const obj = Object.from(this);
    const program = obj.data.regexp.program;
    if (in_region) {
        // SSA reads may reuse a field across this call. A global or
        // sticky expression can write lastIndex, even on failure.
        const flags = program.flags;
        if (flags.global or flags.sticky) return null;
    }
    const last = numericIndex(obj) orelse return null;
    frame.needs_poll = true;
    const meta = subject.ptr(String);
    if (!vm.metered() and vm.options.parent_interrupt == null and meta.data.len < 64) {
        if (byteMask(vm, meta, program, false)) |bits| {
            vm.stats.regexp_fast_exec += 1;
            for (meta.data, 0..) |c, i| if (selected(bits, c)) {
                const offsets = [_]usize{ i, i + 1 };
                saveMatch(vm, this, subject, &offsets);
                if (test_only) return V.yes;
                const index = meta.unitsBefore(i);
                if (result == .index) return V.int(index);
                return try buildCaptures(vm, subject, program, &offsets, index, false);
            };
            return if (test_only) V.no else V.nil;
        }
    }
    var slots: native.Slots = undefined;
    const hit = matchAt(vm, this, subject, &slots, try ops.length(vm, last.*), last) catch |err| switch (err) {
        // No result, capture or lastIndex write has occurred. Re-enter
        // the real frame before creating an exception with a JS stack.
        error.PatternLimit => if (in_region) return null else return vm.rangeError("Regular expression backtracking limit exceeded"),
        else => |e| return e,
    };
    vm.stats.regexp_fast_exec += 1;
    if (test_only) return V.boolean(hit != null);
    const found = hit orelse return V.nil;
    if (result == .index) return V.int(found.index);
    return try buildCaptures(vm, subject, found.program, found.offsets, found.index, false);
}

fn builtinExec(vm: *VM, this: V, subject: V, test_only: bool) Error!V {
    var slots: native.Slots = undefined;
    const hit = try rawExec(vm, this, subject, &slots) orelse return V.nil;
    if (test_only) return V.yes;
    return buildCaptures(vm, subject, hit.program, hit.offsets, hit.index, false);
}

// The offsets borrow either slots or the matcher scratch arena. Consume
// them before invoking JavaScript, which may also recompile the pattern.
fn rawExec(vm: *VM, this: V, subject: V, slots: *native.Slots) Error!?Match {
    if (!isRegexp(this)) return vm.typeError("RegExp.exec requires a RegExp");
    const last = try ops.length(vm, Object.from(this).props.valuePtr("lastIndex", false).?.*);
    return matchAt(vm, this, subject, slots, last, null) catch |err| switch (err) {
        error.PatternLimit => return vm.rangeError("Regular expression backtracking limit exceeded"),
        else => |e| return e,
    };
}

inline fn scan(vm: *VM, program: *const pattern.Program, meta: *const String, byte: usize, slots: *native.Slots) (Error || error{PatternLimit})!?[]const usize {
    const s = meta.data;
    const ascii = meta.length == s.len;
    const result: ?[]const usize = blk: {
        switch (if (ascii) native.search(vm, program, s, byte, slots) else native.unicodeSearch(vm, program, meta, byte, slots)) {
            .found => |offsets| break :blk offsets,
            .miss => break :blk null,
            .fallback => {},
        }
        break :blk try matcher.searchWith(vm.temp(), program, s, byte, program.flags.sticky, vm.meter(), slots, ascii);
    };
    // Compiled programs do not charge for the text they scan. They are fast
    // where they apply: a run or a prefix search, never repeated attempts.
    // A Unicode match that starts inside a surrogate pair begins before byte.
    const scanned = if (result) |r| r[1] -| byte else if (program.anchored or program.flags.sticky) 0 else s.len -| byte;
    if (scanned >= 64) try vm.work(12 * scanned);
    return result;
}

// A verified numeric lastIndex requires no JavaScript conversion. Native
// matching and the fallback matcher never call user code. Commit through
// this slot only in that case, before allocating the captures array.
fn matchAt(vm: *VM, this: V, subject: V, slots: *native.Slots, last: usize, writable: ?*V) (Error || error{PatternLimit})!?Match {
    const re = Object.from(this).data.regexp;
    const program = re.program;
    const s = subject.bytes();
    const update = program.flags.global or program.flags.sticky;
    const start = if (update) last else 0;
    // The subject already indexes UTF-16 positions. Use it for lastIndex
    // without retaining every previously matched document on the RegExp.
    const meta = subject.ptr(String);
    const ascii = meta.length == s.len;
    const beyond = start > meta.length;
    const byte = if (ascii) start else meta.offset(start);
    const result = if (beyond) null else try scan(vm, program, meta, byte, slots);
    const offsets = result orelse {
        if (update) {
            if (writable) |slot| slot.* = V.zero else try lastIndex(vm, this, V.zero);
        }
        return null;
    };
    const begin = offsets[0];
    const end = offsets[1];
    const index = if (ascii) begin else if (begin == byte) start else meta.unitsBefore(begin);
    if (update) {
        const next = V.int(if (ascii) end else meta.unitsBefore(end));
        if (writable) |slot| slot.* = next else try lastIndex(vm, this, next);
    }
    saveMatch(vm, this, subject, offsets);
    return .{ .offsets = offsets, .index = index, .program = program };
}

fn exec(vm: *VM, this: V, subject: V) Error!V {
    return execResult(vm, this, subject, false);
}

fn execResult(vm: *VM, this: V, subject: V, test_only: bool) Error!V {
    const direct = standardExec(vm, this);
    const method = if (direct) V.undef else try vm.get(this, "exec");
    if (!direct and !ops.callable(method)) return builtinExec(vm, this, subject, test_only);
    // Retain the call and fuel limits. A user getter may return the
    // original exec after changing the RegExp or its prototype.
    if (direct or (isRegexp(this) and originalExec(vm, method))) {
        try vm.tick();
        if (vm.callLimitReached()) return vm.rangeError("Maximum call stack size exceeded");
        vm.call_depth += 1;
        defer vm.call_depth -= 1;
        vm.stats.regexp_fast_exec += 1;
        return builtinExec(vm, this, subject, test_only);
    }
    const result = try vm.call(method, this, &.{subject});
    if (!(result.isObject() or result.is(V.nil))) return vm.typeError("Expected a match object or null");
    return result;
}

fn advance(subject: V, i: usize, full: bool) usize {
    const s = subject.bytes();
    if (!full or i >= s.len) return i + 1;
    var pos = subject.ptr(String).offset(i);
    if (pos < s.len and text.codePoint(s, &pos) > 0xffff) return i + 2;
    return i + 1;
}

fn advanceEmpty(vm: *VM, this: V, subject: V, full: bool) Error!void {
    const index = try ops.length(vm, try vm.get(this, "lastIndex"));
    try vm.set(this, "lastIndex", V.int(advance(subject, index, full)));
}

fn species(vm: *VM, this: V) Error!V {
    if (vm.protectors.regexp_species and this.isObject()) {
        const obj = Object.from(this);
        if (obj.data == .regexp and obj.realm == vm.realm and obj.proto.is(vm.proto(.regexp)) and vm.canSkipBuiltin()) return vm.realm.regexp_ctor;
    }
    const ctor = try vm.get(this, "constructor");
    if (ctor.is(V.undef)) return vm.realm.regexp_ctor;
    if (!ctor.isObject()) return vm.typeError("Invalid RegExp constructor");
    const custom = try vm.get(ctor, vm.sym(.species).bytes());
    if (custom.nullish()) return vm.realm.regexp_ctor;
    if (!ops.constructor(custom)) return vm.typeError("Invalid RegExp species");
    return custom;
}

// These built-in consumers can use match ranges directly.
// After the last observable conversion, verify that no call, getter or
// setter can intervene. Keep byte positions until a JS index is required.
const Scan = struct {
    vm: *VM,
    re: V,
    subject: V,
    meta: *const String,
    program: *const pattern.Program,
    last: *V,

    fn init(vm: *VM, re: V, subject: V) ?Scan {
        if (!vm.canSkipBuiltin() or vm.options.parent_interrupt != null or
            vm.options.dialect.native_syntax or !standardExec(vm, re)) return null;
        const obj = Object.from(re);
        return .{
            .vm = vm,
            .re = re,
            .subject = subject,
            .meta = subject.ptr(String),
            .program = obj.data.regexp.program,
            .last = numericIndex(obj) orelse return null,
        };
    }

    fn next(self: *const Scan, pos: usize, slots: *native.Slots) Error!?[]const usize {
        self.vm.stats.regexp_fast_exec += 1;
        const offsets = (scan(self.vm, self.program, self.meta, pos, slots) catch |err| switch (err) {
            error.PatternLimit => return self.vm.rangeError("Regular expression backtracking limit exceeded"),
            else => |e| return e,
        }) orelse return null;
        saveMatch(self.vm, self.re, self.subject, offsets);
        return offsets;
    }

    // The fresh result cannot escape during matching. Use the ordinary
    // growth and write barriers if its initial slots cannot be filled.
    inline fn push(self: *const Scan, out: *Object, value: V) Error!void {
        const items = out.itemList();
        if (!out.flags.clean and items.items.len < items.capacity) {
            std.debug.assert(out.elementStorage() == .dynamic or out.elementStorage() == .embedded);
            items.appendAssumeCapacity(value);
            out.data.array.length += 1;
        } else try out.append(&self.vm.heap, value);
    }

    fn part(self: *const Scan, out: *Object, first: usize, end: usize) Error!void {
        const v = if (first == pattern.none or end == pattern.none) V.undef else try self.vm.heap.stringSpan(self.subject, self.meta.data[first..end]);
        try self.push(out, v);
    }

    noinline fn index(self: *const Scan) Error!V {
        const previous = self.last.*;
        self.last.* = V.zero;
        var slots: native.Slots = undefined;
        const hit = try self.next(0, &slots);
        self.last.* = previous;
        return if (hit) |offsets| V.int(self.meta.unitsBefore(offsets[0])) else V.int(-1);
    }

    noinline fn collect(self: *const Scan) Error!V {
        self.last.* = V.zero;
        const bytes = self.meta.data;
        const p = self.program;
        const full = p.flags.full();
        if (p.ordered == null and p.entry.next == null and p.entry.action == .pass and p.groups.len == 1) return self.emptyMatches();

        const array = try self.vm.array(&.{});
        const out = Object.from(array);
        if (dot(p)) |all_lines| return self.dots(out, all_lines);
        if (byteMask(self.vm, self.meta, p, true)) |mask| {
            var end: usize = 0;
            for (bytes, 0..) |c, i| if (selected(mask, c)) {
                try self.part(out, i, i + 1);
                end = i + 1;
            };
            self.vm.stats.regexp_fast_exec += 1 + @as(u64, out.indexedLength());
            if (end == 0) return V.nil;
            saveMatch(self.vm, self.re, self.subject, &.{ end - 1, end });
            return array;
        }
        var slots: native.Slots = undefined;
        var pos: usize = 0;
        // A failed final exec resets lastIndex to zero. A matching error
        // leaves it at the position where the failing search began.
        errdefer self.last.* = V.int(self.meta.unitsBefore(pos));
        while (try self.next(pos, &slots)) |offsets| {
            const begin = offsets[0];
            pos = offsets[1];
            try self.part(out, begin, pos);
            if (begin == pos) _ = matcher.step(bytes, &pos, full, false) orelse break;
        }
        return if (out.indexedLength() == 0) V.nil else array;
    }

    // A single unconditional empty match succeeds at every boundary,
    // including the end. Unicode modes advance by whole code points.
    fn emptyMatches(self: *const Scan) Error!V {
        const s = self.meta.data;
        var count = self.meta.length + 1;
        if (self.program.flags.full() and self.meta.length != s.len) {
            count = 1;
            var pos: usize = 0;
            while (matcher.step(s, &pos, true, false) != null) count += 1;
        }
        const array = try self.vm.arrayWithCapacity(&.{}, count);
        const empty = try self.vm.str("");
        const out = Object.from(array);
        @memset(out.itemList().addManyAsSliceAssumeCapacity(count), empty);
        out.data.array.length = @intCast(count);
        self.vm.stats.regexp_fast_exec += 1 + count;
        saveMatch(self.vm, self.re, self.subject, &.{ s.len, s.len });
        return array;
    }

    // Accept a single dot enclosed by zero or more complete captures.
    // Each capture has the same bounds as the match. The instruction
    // itself supplies dotAll because inline modifiers can change it.
    fn dot(program: *const pattern.Program) ?bool {
        if (program.ordered != null or program.flags.sticky or program.groups.len > 10) return null;
        var p = program.entry;
        for (1..program.groups.len) |i| {
            if (p.action != .save or p.action.save != 2 * i) return null;
            p = p.next orelse return null;
        }
        if (p.action != .test_char or p.action.test_char.value != .dot or p.action.test_char.invert) return null;
        const all_lines = p.flags.dot_all;
        var i = program.groups.len;
        while (i > 1) {
            i -= 1;
            p = p.next orelse return null;
            if (p.action != .save or p.action.save != 2 * i + 1) return null;
        }
        return if (p.next == null) all_lines else null;
    }

    fn dots(self: *const Scan, out: *Object, all_lines: bool) Error!V {
        const s = self.meta.data;
        var begin: usize = 0;
        var end: usize = 0;
        var pos: usize = 0;
        while (pos < s.len) {
            const start = pos;
            const c = matcher.step(s, &pos, self.program.flags.full(), false).?;
            if (!all_lines and text.isLine(c)) continue;
            begin = start;
            end = pos;
            try self.part(out, start, pos);
        }
        self.vm.stats.regexp_fast_exec += 1 + @as(u64, out.indexedLength());
        if (end == 0) return V.nil;
        var slots: [20]usize = undefined;
        for (0..self.program.groups.len) |i| slots[2 * i ..][0..2].* = .{ begin, end };
        saveMatch(self.vm, self.re, self.subject, slots[0 .. self.program.groups.len * 2]);
        return out.valueOf();
    }

    noinline fn separate(self: *const Scan, out: *Object, limit: u32) Error!void {
        const s = self.meta.data;
        var slots: native.Slots = undefined;
        var start: usize = 0;
        var pos: usize = 0;
        // A custom species may retain the splitter. Publish the position
        // of the last sticky attempt, including an early limit or a miss.
        var observed: usize = 0;
        defer self.last.* = V.int(self.meta.unitsBefore(observed));
        const Filter = @import("pattern_first.zig").Filter;
        const filter: Filter = if (s.len >= 8 and self.program.ordered == null) blk: {
            const cache = self.program.cache;
            if (cache.first == null) cache.first = Filter.init(self.program);
            break :blk cache.first.?;
        } else .{ .bits = std.math.maxInt(u128) };
        while (pos < s.len) {
            // The filter rejects only ASCII bytes, each one code unit.
            while (pos < s.len and filter.rejects(s, pos)) pos += 1;
            if (pos == s.len) {
                observed = 0;
                break;
            }
            observed = pos;
            if (try self.next(pos, &slots)) |offsets| {
                const end = offsets[1];
                observed = end;
                if (end != start) {
                    try self.part(out, start, pos);
                    if (out.indexedLength() == limit) return;
                    for (1..self.program.groups.len) |i| {
                        try self.part(out, offsets[i * 2], offsets[i * 2 + 1]);
                        if (out.indexedLength() == limit) return;
                    }
                    pos = end;
                    start = end;
                    continue;
                }
            } else observed = 0;
            _ = matcher.step(s, &pos, self.program.flags.full(), false).?;
        }
        try self.part(out, start, s.len);
    }
};

fn match(vm: *VM, this: V, subject: V) Error!V {
    const flags = try vm.string(try vm.get(this, "flags"));
    if (!has(flags, 'g')) return exec(vm, this, subject);
    const full = has(flags, 'u') or has(flags, 'v');
    if (Scan.init(vm, this, subject)) |direct| {
        const real = direct.program.flags;
        if (real.global and real.full() == full) return direct.collect();
    }
    try vm.set(this, "lastIndex", V.zero);
    const out = try vm.array(&.{});
    while (true) {
        try vm.tick();
        const item = try exec(vm, this, subject);
        if (item.is(V.nil)) return if (Object.from(out).indexedLength() == 0) V.nil else out;
        const str = try subjectString(vm, try vm.get(item, "0"));
        try Object.from(out).append(&vm.heap, str);
        if (str.bytes().len == 0) try advanceEmpty(vm, this, subject, full);
    }
}

fn matchAll(vm: *VM, this: V, subject: V) Error!V {
    const ctor = try species(vm, this);
    const flags = try vm.string(try vm.get(this, "flags"));
    const re = try vm.construct(ctor, &.{ this, try vm.str(flags) }, ctor);
    try vm.set(re, "lastIndex", V.int(try ops.length(vm, try vm.get(this, "lastIndex"))));
    const obj = try iter.create(vm, re, .regexp);
    const cursor = Object.from(obj).data.iterator;
    cursor.extra = subject;
    cursor.global = has(flags, 'g');
    cursor.unicode = has(flags, 'u') or has(flags, 'v');
    return obj;
}

pub fn nextMatch(vm: *VM, cursor: *mem.Iterator) Error!iter.Result {
    const item = try exec(vm, cursor.target, cursor.extra);
    if (item.is(V.nil)) {
        cursor.done = true;
        return .{};
    }
    if (!cursor.global) cursor.done = true else if ((try vm.string(try vm.get(item, "0"))).len == 0) try advanceEmpty(vm, cursor.target, cursor.extra, cursor.unicode);
    return .{ .value = item, .done = false };
}

fn search(vm: *VM, this: V, subject: V) Error!V {
    if (Scan.init(vm, this, subject)) |direct| return direct.index();
    const previous = try vm.get(this, "lastIndex");
    if (!ops.sameValue(previous, V.zero)) try vm.set(this, "lastIndex", V.zero);
    const result = try exec(vm, this, subject);
    if (!ops.sameValue(previous, try vm.get(this, "lastIndex"))) try vm.set(this, "lastIndex", previous);
    return if (result.is(V.nil)) V.int(-1) else vm.get(result, "index");
}

fn split(vm: *VM, this: V, subject: V, limit_arg: V) Error!V {
    const ctor = try species(vm, this);
    const flags = try vm.string(try vm.get(this, "flags"));
    const full = has(flags, 'u') or has(flags, 'v');
    const sticky = if (has(flags, 'y')) flags else try std.mem.concat(vm.temp(), u8, &.{ flags, "y" });
    const re = try vm.construct(ctor, &.{ this, try vm.str(sticky) }, ctor);
    const array = try vm.array(&.{});
    const out = Object.from(array);
    const limit = if (limit_arg.is(V.undef)) std.math.maxInt(u32) else text.toUint32(try vm.number(limit_arg));
    if (limit == 0) return array;
    const s = subject.bytes();
    const meta = subject.ptr(String);
    const length = meta.length;
    if (length == 0) {
        if ((try exec(vm, re, subject)).is(V.nil)) try out.append(&vm.heap, subject);
        return array;
    }
    // The species constructor and limit conversion both run before
    // we check the live exec method and the actual sticky flags.
    if (Scan.init(vm, re, subject)) |direct| {
        const real = direct.program.flags;
        if (real.sticky and real.full() == full) {
            try direct.separate(out, limit);
            return array;
        }
    }
    var start: usize = 0;
    var pos: usize = 0;
    var start_byte: usize = 0;
    while (pos < length) {
        try vm.tick();
        try vm.set(re, "lastIndex", V.int(pos));
        const item = try exec(vm, re, subject);
        const end = if (item.is(V.nil)) start else @min(length, try ops.length(vm, try vm.get(re, "lastIndex")));
        if (end == start) {
            pos = advance(subject, pos, full);
            continue;
        }
        const byte = meta.offset(pos);
        try out.append(&vm.heap, try vm.heap.stringSpan(subject, s[start_byte..byte]));
        if (out.indexedLength() == limit) return array;
        start_byte = meta.offset(end);
        start = end;
        const count = try ops.length(vm, try vm.get(item, "length"));
        var i: usize = 1;
        while (i < count) : (i += 1) {
            try vm.tick();
            try out.append(&vm.heap, try vm.getIndex(item, i));
            if (out.indexedLength() == limit) return array;
        }
        pos = start;
    }
    try out.append(&vm.heap, try vm.heap.stringSpan(subject, s[start_byte..]));
    return array;
}

// For a direct return, neither argument escapes a successful intrinsic
// replacement. Store only bytecode indices in the image. A closure's
// captures and its table can both change between invocations.
pub const LiteralReplace = packed struct(u64) {
    pc: bc.Index,
    capture: bc.Index,

    pub fn plan(code: *const bc.Code, pc: bc.Index, joins: []const bool) ?LiteralReplace {
        const site = at(code, pc) orelse return null;
        if (joins[pc + 1] or joins[pc + 2]) return null;
        return site;
    }

    pub fn at(code: *const bc.Code, pc: bc.Index) ?LiteralReplace {
        if (code.async_fn or code.generator or pc + 3 >= code.insts.len) return null;
        const re, const second, const call, const ret = code.insts[pc..][0..4].*;
        if (re.op != .regexp or call.op != .call or call.d != re.a or call.e != 2 or second.a != re.a + 1 or call.c == bc.none or
            call.b == re.a or call.b == second.a or call.c == re.a or call.c == second.a or
            re.handler != bc.none or second.handler != bc.none or call.handler != bc.none or ret.op != .ret or ret.a != call.a) return null;
        const builtin = call.builtinCall();
        if (builtin.intrinsic != .string_replace or builtin.revision == 0 or builtin.via_call) return null;
        const pattern_code = code.tables().patterns[re.b];
        if (!pattern_code.flags.global or pattern_code.flags.sticky or pattern_code.ordered != null or
            pattern_code.groups.len != 1 or pattern_code.entry.next != null or pattern_code.entry.action != .test_char) return null;
        const capture = switch (second.op) {
            .constant => blk: {
                if (second.c != 0) return null;
                const value = code.constants[second.b];
                if (!value.isString() or has(value.bytes(), '$')) return null;
                break :blk bc.none;
            },
            .closure => tableCapture(code.children[second.b]) orelse return null,
            else => return null,
        };
        return .{ .pc = pc, .capture = capture };
    }

    pub const Projected = struct {
        const Source = @import("jit_resume.zig").Source;
        site: LiteralReplace,
        code: *const bc.Code,
        subject: Source,
        callee: Source,

        pub fn run(f: *rt.Frame, p: *const Projected, spills: [*]const V) callconv(.c) u64 {
            const subject = p.subject.read(f, spills);
            const callee = p.callee.read(f, spills);
            return (p.site.execute(f, p.code, callee, subject, true) orelse V.empty).bits;
        }
    };

    // An inlined wrapper has a different callee and capture vector.
    // Its own argument and method checks precede the replacement.
    fn execute(site: LiteralReplace, f: *rt.Frame, code: *const bc.Code, callee: V, subject: V, comptime in_region: bool) ?V {
        const vm = f.vm;
        if (!subject.isString() or !f.inline_allowed or f.deopt_requested or f.fuel_limited or vm.heap.budget != null or vm.needsSafepoint() or
            vm.options.dialect.native_syntax or vm.options.dialect.coverage != .off or
            (vm.options.jit != .auto and vm.options.jit != .optimized)) return null;
        const proto = Object.from(vm.proto(.regexp));
        if (vm.realm.regexp_revision == 0 or proto.header.revision != vm.realm.regexp_revision or
            !canInlineReplace(vm) or !originalExecSlot(vm)) return null;
        const re, const second = code.insts[site.pc..][0..2].*;
        const mask = byteMask(vm, subject.ptr(String), code.tables().patterns[re.b], true) orelse return null;
        var table: ?*const Object = null;
        var repl: Name = "";
        if (site.capture == bc.none) {
            repl = code.constants[second.b].bytes();
        } else {
            const child = code.children[second.b];
            if (child.optimized == null or !child.tiering.stable()) return null;
            const cap = child.captures[site.capture];
            const cell = if (in_region) blk: {
                if (cap.local or !callee.isObject() or Object.from(callee).functionCode() != code) return null;
                break :blk Object.from(callee).data.function.context.captures[cap.index];
            } else if (cap.local) f.registers[cap.index] else f.captures[cap.index];
            table = readTable(vm, cell) orelse return null;
        }
        if (!in_region) f.pc = site.pc;
        const result = ByteReplacement.resolve(vm, null, subject, mask, table, repl) catch |err| {
            f.failure = err;
            return null;
        } orelse return null;
        f.needs_poll = true;
        vm.stats.regexp_fast_replace += 1;
        vm.stats.inline_hits += 1;
        vm.stats.virtual_objects += if (table == null) @as(u64, 1) else 2;
        if (vm.options.inline_counters) vm.stats.regexp_literal_replacements += 1;
        return result;
    }

    // A miss resumes at the regexp literal, before either argument has
    // been created. All observable checks must precede the first write.
    pub fn run(ptr: *anyopaque, raw: u64) callconv(.c) bc.Status {
        const f: *rt.Frame = @ptrCast(@alignCast(ptr));
        const site: LiteralReplace = @bitCast(raw);
        const call = f.code.insts[site.pc + 2];
        const builtin = call.builtinCall();
        const method = f.registers[call.b];
        if (!method.isObject() or builtin.intrinsic != .string_replace or builtin.revision == 0 or
            Object.from(method).realm != f.vm.realm or Object.from(method).header.revision != builtin.revision) return .deopt;
        f.registers[call.a] = site.execute(f, f.code, f.callee, f.registers[call.c], false) orelse return if (f.failure != null) .failed else .deopt;
        return .done;
    }
};

fn canInlineReplace(vm: *VM) bool {
    if (!vm.canSkipBuiltin() or vm.options.parent_interrupt != null or vm.wasm_run != null or
        vm.options.max_call_depth -| vm.call_depth < 4 or !vm.nativeRoom(4)) return false;
    const d = Object.from(vm.proto(.regexp)).props.at(vm.realm.regexp_replace_index);
    if (d.accessor or !d.value.isObject()) return false;
    const obj = Object.from(d.value);
    return obj.realm == vm.realm and obj.data == .native and obj.data.native.family == .regexp and eq(obj.data.native.name, "[Symbol.replace]");
}

// The JIT checked String.prototype.replace. Check the live @@replace
// slot as well. replaceDirect guards exec before making any changes.
pub fn inlineReplace(f: *rt.Frame, subject: V, this: V, replacement: V) Error!?V {
    const vm = f.vm;
    if (!subject.isString() or !pristine(vm, this) or !canInlineReplace(vm)) return null;
    const callback = ops.callable(replacement);
    if (!callback and !replacement.isString()) return null;
    if (vm.needsSafepoint()) try vm.safepoint();
    f.needs_poll = true;
    // Model both native calls while a JS replacement function runs.
    // The match spans live in scratch space until the last callback.
    vm.gc_block += 2;
    vm.call_depth += 2;
    defer {
        vm.gc_block -= 2;
        vm.call_depth -= 2;
    }
    return replaceDirect(vm, this, subject, replacement, callback, if (callback) "" else replacement.bytes());
}

// Verify the whole callback before eliding a call. After the parameter
// prologue, only `return capturedTable[parameter]` is allowed. The
// capture may have been reassigned since the function was optimized.
fn replacementTable(vm: *VM, replacement: V) ?*const Object {
    const f = vm.frame orelse return null;
    if (vm.gc_block == 0) return null;
    return inlineTable(f, replacement);
}

fn inlineTable(f: *rt.Frame, replacement: V) ?*const Object {
    const vm = f.vm;
    if (!f.inline_allowed or f.deopt_requested) return null;
    if (!replacement.isObject() or (vm.options.jit != .auto and vm.options.jit != .optimized) or
        vm.options.dialect.coverage != .off or vm.options.dialect.native_syntax or
        vm.options.parent_interrupt != null or !vm.canSkipBuiltin()) return null;
    const obj = Object.from(replacement);
    const code = obj.functionCode() orelse return null;
    if (obj.realm != vm.realm or code.optimized == null or !code.tiering.stable()) return null;
    const capture = tableCapture(code) orelse return null;
    return readTable(vm, obj.data.function.context.captures[capture]);
}

fn readTable(vm: *VM, cell: V) ?*const Object {
    if (cell.tag() != .cell) return null;
    const receiver = cell.ptr(@import("value.zig").Cell).value;
    if (!receiver.isObject() or receiver.is(vm.realm.global)) return null;
    const table = Object.from(receiver);
    if (table.realm != vm.realm or table.data != .ordinary or table.props.layout == null) return null;
    return table;
}

fn tableCapture(code: *const bc.Code) ?bc.Index {
    if ((code.kind != .function and code.kind != .arrow) or
        code.generator or code.async_fn or code.eval_mode or !code.simple_parameters or code.length != 1 or code.deferred() != null) return null;
    const body = code.insts;
    if (body.len > 20 or body.len < 7) return null;
    var pc: usize = 0;
    while (pc < body.len) : (pc += 1) switch (body[pc].op) {
        .declare_local, .callee, .init_local => if (code.isBoxed(body[pc].a)) return null,
        .move => if (body[pc].a != body[pc].b) return null,
        .argument => break,
        else => return null,
    };
    if (pc + 7 > body.len) return null;
    const param, const local, const base, const key, const index, const get, const ret = body[pc..][0..7].*;
    if (param.b != 0 or local.op != .init_local or local.b != param.a or code.isBoxed(local.a)) return null;
    if (base.op != .read_up or base.a == local.a or key.op != .read_local or key.b != local.a or key.a == base.a) return null;
    if (index.op != .index_key or index.b != key.a or index.c != base.a or index.a == base.a) return null;
    if (get.op != .get or get.b != base.a or get.c != index.a or get.e != 0 or get.d != bc.none or
        ret.op != .ret or ret.a != get.a) return null;
    return base.b;
}

// An inlined caller can reuse a previous load of lastIndex. Require
// writable positive zero, the exact value left by the global scan.
// Exit before a callback, coercion or collection can observe the frame.
pub fn regionReplace(f: *rt.Frame, subject: V, this: V, replacement: V) Error!?V {
    const vm = f.vm;
    if (!subject.isString() or !standardExec(vm, this) or !canInlineReplace(vm) or
        vm.options.dialect.coverage != .off or vm.needsSafepoint() or vm.heap.budget != null) return null;
    const obj = Object.from(this);
    const last = numericIndex(obj) orelse return null;
    if (!last.is(V.zero)) return null;
    const mask = byteMask(vm, subject.ptr(String), obj.data.regexp.program, true) orelse return null;
    const table = if (replacement.isString()) null else inlineTable(f, replacement) orelse return null;
    const text_value = if (table == null) replacement.bytes() else "";
    if (has(text_value, '$')) return null;
    f.needs_poll = true;
    const value = (try ByteReplacement.resolve(vm, this, subject, mask, table, text_value)) orelse return null;
    vm.stats.regexp_fast_replace += 1;
    return value;
}

/// Slot numbers for a replace callback. Layouts live for the life of
/// the engine. A different table can share a layout and a write can
/// keep that layout, so the cache never stores a JS value.
pub const ReplacementKeys = struct {
    const Layout = @import("shapes.zig").Layout;
    const missing = std.math.maxInt(u8);

    comptime {
        std.debug.assert(@import("shapes.zig").max_fields < missing);
    }

    layout: ?*const Layout = null,
    mask: [2]u64 = undefined,
    slots: [256]u8 = @splat(0),

    fn lookup(self: *ReplacementKeys, layout: *const Layout, mask: [2]u64) *const [256]u8 {
        if (self.layout == layout and self.mask[0] == mask[0] and self.mask[1] == mask[1]) return &self.slots;
        // Zero skips the byte. Mark possible matches as missing until
        // the layout supplies an own field. Keep bytes 128..255 zero
        // so a mixed UTF-16 subject needs no extra bounds check.
        @memset(self.slots[0..128], 0);
        for (mask, 0..) |word, k| {
            var bits = word;
            while (bits != 0) : (bits &= bits - 1) {
                const c = k * 64 + @ctz(bits);
                self.slots[c] = missing;
            }
        }
        for (layout.names, 0..) |key, i| {
            if (key.len == 1 and self.slots[key[0]] == missing) self.slots[key[0]] = @intCast(i + 1);
        }
        self.layout = layout;
        self.mask = mask;
        return &self.slots;
    }
};

// A global one-character match either copies a fixed string or indexes
// a table with that character. Resolve every needed entry before writing
// anything. Accessors, missing properties and conversions must run on the
// normal path with all matches collected before the first callback.
const ByteReplacement = struct {
    // The sizing pass checks every value. Heap.fillString completes
    // the copy before another callback or collection can run.
    const Map = struct {
        slots: [*]const V,
        indices: *const [256]u8,
    };

    input: Name,
    mask: [2]u64,
    repl: Name,
    mapping: ?Map,
    hits: []const u16,

    pub fn fill(self: ByteReplacement, out: []u8) void {
        var from: usize = 0;
        var used: usize = 0;
        if (self.hits.len != 0) {
            for (self.hits) |index| {
                const i: usize = index;
                const c = self.input[i];
                self.piece(out, &from, &used, i, c);
            }
        } else for (self.input, 0..) |c, i| {
            if (!selected(self.mask, c)) continue;
            self.piece(out, &from, &used, i, c);
        }
        @memcpy(out[used..], self.input[from..]);
    }

    inline fn piece(self: ByteReplacement, out: []u8, from: *usize, used: *usize, i: usize, c: u8) void {
        const gap = i - from.*;
        @memcpy(out[used.*..][0..gap], self.input[from.*..i]);
        used.* += gap;
        const part = if (self.mapping) |map| map.slots[map.indices[c] - 1].ptr(String).data else self.repl;
        @memcpy(out[used.*..][0..part.len], part);
        used.* += part.len;
        from.* = i + 1;
    }

    // RegExp legacy properties keep byte offsets. Each matching ASCII
    // byte removes exactly one UTF-16 unit, even in a mixed subject.
    fn run(vm: *VM, this: V, subject: V, mask: [2]u64, replacement: V, callback: bool, repl: Name) Error!?V {
        const obj = if (callback) replacementTable(vm, replacement) orelse return null else null;
        if (!callback and has(repl, '$')) return null;
        return resolve(vm, this, subject, mask, obj, repl);
    }

    // Without a receiver this is a fresh same-realm literal with legacy accessors.
    fn resolve(vm: *VM, this: ?V, subject: V, mask: [2]u64, obj: ?*const Object, repl: Name) Error!?V {
        const input = subject.ptr(String);
        // Keep the positions from the sizing pass when all of them fit.
        // A longer scan replays the mask instead of allocating a list.
        var hits: [64]u16 = undefined;
        var mapping: ?Map = null;
        var count: usize = 0;
        var last: usize = 0;
        var bytes: usize = 0;
        var units: usize = 0;
        if (obj) |table| {
            const layout = table.props.layout.?;
            const indices = vm.replacement_keys.lookup(layout, mask);
            const slots = table.props.storage.slots;
            mapping = .{ .slots = slots, .indices = indices };
            for (input.data, 0..) |c, i| {
                const pos = indices[c];
                if (pos == 0) continue;
                if (pos == ReplacementKeys.missing) return null;
                const part = slots[pos - 1];
                if (!part.isString()) return null;
                const str = part.ptr(String);
                bytes +|= str.data.len;
                if (bytes > ops.max_string_bytes) return null;
                units += str.length;
                hits[count % hits.len] = @truncate(i);
                count += 1;
                last = i;
            }
        } else for (input.data, 0..) |c, i| {
            if (!selected(mask, c)) continue;
            hits[count % hits.len] = @truncate(i);
            count += 1;
            last = i;
        }
        if (count == 0) {
            vm.stats.regexp_fast_exec += 1;
            return subject;
        }
        if (obj == null) {
            bytes = count *| repl.len;
            if (bytes > ops.max_string_bytes) return null;
            units = count * text.len(repl);
        }
        bytes +|= input.data.len - count;
        if (bytes > ops.max_string_bytes) return null;
        units += input.length - count;
        if (this) |receiver| saveMatch(vm, receiver, subject, &.{ last, last + 1 }) else legacyMatch(vm, subject, &.{ last, last + 1 });
        vm.stats.regexp_fast_exec += 1 + count;
        if (obj != null) vm.stats.regexp_table_hits += count;
        return try vm.heap.fillString(bytes, units, ByteReplacement{
            .hits = if (count <= hits.len and last <= std.math.maxInt(u16)) hits[0..count] else &.{},
            .input = input.data,
            .mask = mask,
            .repl = repl,
            .mapping = mapping,
        });
    }
};

inline fn selected(mask: [2]u64, c: u8) bool {
    return c < 128 and (mask[c >> 6] >> @truncate(c)) & 1 != 0;
}

// Only use a byte scan if all possible matches in this subject are
// single ASCII bytes. Preserve the generic paths for sticky matches,
// captures, metered scans and native-syntax diagnostics.
fn byteMask(vm: *VM, subject: *const String, program: *const pattern.Program, global: bool) ?[2]u64 {
    if (program.flags.global != global or program.flags.sticky or program.ordered != null or
        program.groups.len != 1 or vm.options.dialect.native_syntax) return null;
    const ascii = subject.data.len == subject.length;
    const warmed = if (ascii) program.cache.attempted else program.cache.wide_attempted;
    if (!warmed) return null;
    const bits = @import("pattern_first.zig").Filter.singleCharacter(program) orelse return null;
    if (!ascii and !program.entry.action.test_char.asciiOnly(program.entry.flags)) return null;
    return bits;
}

// On a hot single-character pattern the matcher's slot buffer can hold
// every (index, start, end) triple for a short ASCII subject. The failed
// final search leaves lastIndex at zero. Only the last hit is observable.
fn collectAscii(vm: *VM, this: V, subject: V, bits: [2]u64, slots: *native.Slots) ?std.ArrayList(usize) {
    const input = subject.bytes();
    if (input.len > slots.len / 3 or input.len != subject.ptr(String).length) return null;
    var spans: std.ArrayList(usize) = .initBuffer(slots);
    for (input, 0..) |c, i| {
        if ((bits[c >> 6] >> @truncate(c)) & 1 != 0) spans.appendSliceAssumeCapacity(&.{ i, i, i + 1 });
    }
    if (spans.items.len != 0) saveMatch(vm, this, subject, spans.items[spans.items.len - 2 ..]);
    vm.stats.regexp_fast_exec += 1 + spans.items.len / 3;
    return spans;
}

// The built-in protocol never exposes the match arrays to a replacement
// function. Retain offsets and UTF-16 indices instead. Gather every match
// first, because a callback can observe lastIndex and the legacy captures,
// recompile the regexp or even replace exec before the next callback.
fn replaceDirect(vm: *VM, this: V, subject: V, replacement: V, callback: bool, repl: Name) Error!?V {
    if (vm.metered() or vm.options.parent_interrupt != null or
        vm.options.max_call_depth -| vm.call_depth <= 1 or !vm.nativeRoom(2) or
        !standardExec(vm, this)) return null;
    const obj = Object.from(this);
    const last = numericIndex(obj) orelse return null;
    const program = obj.data.regexp.program;
    const flags = program.flags;
    const groups = program.groups.len;
    if (groups > 32) return null;
    for (program.groups) |name| if (name.len != 0) return null;
    vm.stats.regexp_fast_replace += 1;
    if (flags.global) last.* = V.zero;
    const s = subject.bytes();
    const stride = groups * 2 + 1;
    var spans: std.ArrayList(usize) = .empty;
    var slots: native.Slots = undefined;
    const hits = if (byteMask(vm, subject.ptr(String), program, true)) |mask| blk: {
        if (try ByteReplacement.run(vm, this, subject, mask, replacement, callback, repl)) |done| return done;
        break :blk collectAscii(vm, this, subject, mask, &slots);
    } else null;
    if (hits) |small| {
        spans = small;
    } else while (true) {
        vm.stats.regexp_fast_exec += 1;
        const hit = (matchAt(vm, this, subject, &slots, try ops.length(vm, last.*), last) catch |err| switch (err) {
            error.PatternLimit => return vm.rangeError("Regular expression backtracking limit exceeded"),
            else => |e| return e,
        }) orelse break;
        const span = try spans.addManyAsSlice(vm.temp(), stride);
        span[0] = hit.index;
        @memcpy(span[1..], hit.offsets[0 .. groups * 2]);
        if (!flags.global) break;
        if (span[1] == span[2]) {
            var pos = span[2];
            const step: usize = if (flags.full() and pos < s.len and text.codePoint(s, &pos) > 0xffff) 2 else 1;
            last.* = V.int(hit.index + step);
        }
    }
    if (spans.items.len == 0) return subject;
    if (!callback and repl.len == 0 and spans.items.len == stride) {
        if (spans.items[1] == 0) return try vm.heap.stringSpan(subject, s[spans.items[2]..]);
        if (spans.items[2] == s.len) return try vm.heap.stringSpan(subject, s[0..spans.items[1]]);
    }

    const a = vm.temp();
    const substitute = !callback and has(repl, '$');
    var cursor: usize = 0;
    var out: text.Bytes = .empty;
    var args: [34]V = undefined;
    var i: usize = 0;
    while (i < spans.items.len) : (i += stride) {
        const index = spans.items[i];
        const offsets = spans.items[i + 1 ..][0 .. groups * 2];
        const start = offsets[0];
        const end = offsets[1];
        if (callback or substitute) {
            for (args[0..groups], 0..) |*part, j| {
                const begin = offsets[2 * j];
                const stop = offsets[2 * j + 1];
                part.* = if (begin == pattern.none or stop == pattern.none) V.undef else try vm.heap.stringSpan(subject, s[begin..stop]);
            }
        }
        const sub = if (callback) blk: {
            args[groups] = V.int(index);
            args[groups + 1] = subject;
            const result = try @import("execution.zig").nativeCallback(vm, replacement, args[0 .. groups + 2]);
            break :blk if (result.isString()) result.bytes() else try vm.string(result);
        } else repl;
        if (start < cursor) continue;
        try out.appendSlice(a, s[cursor..start]);
        if (substitute) {
            try strings.substitute(vm, &out, s, start, end, s[start..end], repl, args[1..groups], V.undef);
        } else try out.appendSlice(a, sub);
        if (out.items.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
        cursor = end;
    }
    try out.appendSlice(a, s[cursor..]);
    return try vm.str(out.items);
}

fn replace(vm: *VM, this: V, subject: V, replacement: V) Error!V {
    const callback = ops.callable(replacement);
    const repl = if (callback) "" else try vm.string(replacement);
    if (try replaceDirect(vm, this, subject, replacement, callback, repl)) |result| return result;
    const flags = try vm.string(try vm.get(this, "flags"));
    const global = has(flags, 'g');
    const full = has(flags, 'u') or has(flags, 'v');
    if (global) try vm.set(this, "lastIndex", V.zero);
    // Collect all matches before running the replacement callbacks. A
    // callback may itself change lastIndex, compile, or mutate the RegExp.
    var matches: std.ArrayList(V) = .empty;
    while (true) {
        try vm.tick();
        const item = try exec(vm, this, subject);
        if (item.is(V.nil)) break;
        try matches.append(vm.temp(), item);
        if (!global) break;
        if ((try vm.string(try vm.get(item, "0"))).len == 0) try advanceEmpty(vm, this, subject, full);
    }
    const s = subject.bytes();
    const meta = subject.ptr(String);
    const length = meta.length;
    var out: text.Bytes = .empty;
    var cursor: usize = 0;
    var cursor_byte: usize = 0;
    for (matches.items) |item| {
        const count = (try ops.length(vm, try vm.get(item, "length"))) -| 1;
        if (count > 1024 * 1024) return vm.rangeError("Too many captures");
        const matched = try subjectString(vm, try vm.get(item, "0"));
        const match_len = matched.ptr(String).length;
        const index = @min(length, try ops.length(vm, try vm.get(item, "index")));
        const args = try vm.temp().alloc(V, count + 4);
        args[0] = matched;
        for (args[1 .. 1 + count], 1..) |*capture, i| {
            const v = try vm.getIndex(item, i);
            capture.* = if (v.is(V.undef)) v else try subjectString(vm, v);
        }
        const groups = try vm.get(item, "groups");
        const start = meta.offset(index);
        const end = meta.offset(index + match_len);
        var sub: text.Bytes = .empty;
        if (callback) {
            args[count + 1] = V.int(index);
            args[count + 2] = subject;
            args[count + 3] = groups;
            const value = try vm.call(replacement, V.undef, args[0..if (groups.is(V.undef)) count + 3 else count + 4]);
            try sub.appendSlice(vm.temp(), try vm.string(value));
        } else {
            const named = if (groups.is(V.undef)) groups else try @import("objects.zig").box(vm, groups);
            try strings.substitute(vm, &sub, s, start, end, matched.bytes(), repl, args[1 .. count + 1], named);
        }
        if (index < cursor) continue;
        try out.appendSlice(vm.temp(), s[cursor_byte..start]);
        try out.appendSlice(vm.temp(), sub.items);
        if (out.items.len > 128 * 1024 * 1024) return vm.rangeError("Invalid string length");
        cursor = index + match_len;
        cursor_byte = end;
    }
    try out.appendSlice(vm.temp(), s[cursor_byte..]);
    return vm.str(out.items);
}

pub fn invoke(vm: *VM, name: Name, this: V, args: []const V) Error!V {
    const first = arg(args, 0);
    const second = arg(args, 1);
    if (eq(name, "escape")) return escape(vm, first);
    if (!this.isObject() and std.mem.startsWith(u8, name, "[Symbol.")) {
        const receiver = try vm.describe(this);
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Method RegExp.prototype.@@", name[8 .. name.len - 1], " called on incompatible receiver ", receiver }));
    }
    if (!this.isObject()) {
        if (vm.options.dialect.d8 and eq(name, "get flags")) return @import("diagnostics.zig").typeError(vm, &.{ "RegExp.prototype.flags getter called on non-object ", try vm.describe(this) });
        return vm.typeError(try std.mem.concat(vm.temp(), u8, &.{ "Method RegExp.prototype.", name, " called on incompatible receiver ", try vm.describe(this) }));
    }
    if (std.mem.startsWith(u8, name, "get ")) return getter(vm, this, name[4..]);
    if (eq(name, "compile")) return recompile(vm, this, first, second);
    if (eq(name, "toString")) {
        const source = try vm.string(try vm.get(this, "source"));
        const flags = try vm.string(try vm.get(this, "flags"));
        return vm.str(try std.mem.concat(vm.temp(), u8, &.{ "/", source, "/", flags }));
    }
    if (eq(name, "exec") and !isRegexp(this)) return vm.typeError("RegExp.exec requires a RegExp");
    const subject = try subjectString(vm, first);
    if (eq(name, "exec")) return builtinExec(vm, this, subject, false);
    if (eq(name, "test")) return V.boolean(!(try execResult(vm, this, subject, true)).is(V.nil));
    if (eq(name, "[Symbol.match]")) return match(vm, this, subject);
    if (eq(name, "[Symbol.matchAll]")) return matchAll(vm, this, subject);
    if (eq(name, "[Symbol.search]")) return search(vm, this, subject);
    if (eq(name, "[Symbol.split]")) return split(vm, this, subject, second);
    if (eq(name, "[Symbol.replace]")) return replace(vm, this, subject, second);
    unreachable;
}
