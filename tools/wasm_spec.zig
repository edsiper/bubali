//! Run one or more suites converted with wasm-tools json-from-wast.
//! Each wast file gets a fresh store. Binary validation can run on its own.
const std = @import("std");
const bubali = @import("bubali");
const wasm = bubali.wasm;
const w = wasm.types;
const Io = std.Io;
const A = std.mem.Allocator;
const Json = std.json.Value;
const Name = []const u8;
const print = std.debug.print;

fn eq(s: Name, t: Name) bool {
    return std.mem.eql(u8, s, t);
}
fn get(j: Json, s: Name) Json {
    return j.object.get(s) orelse .null;
}
fn str(j: Json, s: Name) Name {
    const v = get(j, s);
    return if (v == .string) v.string else "";
}
fn less(_: void, l: Name, r: Name) bool {
    return std.mem.lessThan(u8, l, r);
}
const Results = struct {
    files: usize = 0,
    total: usize = 0,
    failed: usize = 0,
    text: usize = 0,
    verbose: bool = false,
    version: w.Version = .v3,
    validation_only: bool = false,
    mode: bubali.JitMode = .auto,
    executed: u64 = 0,
    native: u64 = 0,
    compiled: u64 = 0,
    modules: usize = 0,
    actions: usize = 0,
};
const V = bubali.Value;
const VM = bubali.Engine;
const store = wasm.store;
const link = wasm.link;
const Raw = w.Raw;
fn runFile(io: Io, dir: Io.Dir, path: Name, results: *Results) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = try dir.readFileAlloc(io, path, a, .limited(100 * 1024 * 1024));
    const root = try std.json.parseFromSliceLeaky(Json, a, data, .{});
    const file = str(root, "source_filename");
    const base = std.fs.path.dirname(path) orelse ".";
    results.files += 1;
    if (results.verbose) print("FILE {s}\n", .{file});
    var engine = try VM.init(std.heap.smp_allocator, .{ .io = io, .jit = results.mode });
    defer engine.deinit();
    var suite = try Suite.init(&engine, a);
    for (get(root, "commands").array.items) |cmd| {
        try engine.safepoint();
        const line = get(cmd, "line").integer;
        const action = str(cmd, "type");
        if (results.verbose) print("  {s}:{d} {s}\n", .{ file, line, action });
        const binary = str(cmd, "binary_filename");
        if (eq(str(cmd, "module_type"), "text") and binary.len == 0) {
            results.text += 1;
            continue;
        }
        if (str(cmd, "module_type").len == 0) {
            if (results.validation_only) continue;
            results.total += 1;
            results.actions += 1;
            suite.action(cmd) catch |err| {
                results.failed += 1;
                print("FAIL {s}:{d} {s} {t} {s} {s}\n", .{ file, line, action, err, str(cmd, "text"), try failureReason(&engine) });
            };
            continue;
        }
        const bad = eq(action, "assert_invalid") or eq(action, "assert_malformed");
        const name = try std.fs.path.join(a, &.{ base, if (binary.len > 0) binary else str(cmd, "filename") });
        const bytes = try dir.readFileAlloc(io, name, a, .limited(100 * 1024 * 1024));
        var d = w.Diagnostic{};
        results.total += 1;
        results.modules += 1;
        if (wasm.decodeVersion(engine.a, bytes, &d, results.version)) |module| {
            if (bad) {
                module.deinit();
                results.failed += 1;
                print("FAIL {s}:{d} {s} accepted {s} ({s})\n", .{ file, line, name, action, str(cmd, "text") });
            } else if (results.validation_only) module.deinit() else {
                const owner = try link.wrap(&engine, module);
                suite.checkModule(owner, cmd) catch |err| {
                    results.failed += 1;
                    print("FAIL {s}:{d} {s} {t} {s} {s}\n", .{ file, line, name, err, str(cmd, "text"), try failureReason(&engine) });
                };
            }
        } else |err| {
            if (err != error.InvalidModule) return err;
            if (!bad) {
                results.failed += 1;
                print("FAIL {s}:{d} {s} @{d} {s}\n", .{ file, line, name, d.offset, d.message });
            }
        }
    }
    results.executed += engine.stats.wasm_interpreted;
    results.native += engine.stats.wasm_entries;
    results.compiled += engine.stats.wasm_compilations;
}
fn failureReason(vm: *VM) !Name {
    const ex = vm.exception;
    vm.exception = V.undef;
    if (!ex.isObject()) return "";
    const msg = try vm.get(ex, "message");
    return if (msg.isString()) msg.bytes() else "<exception>";
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2) {
        print("Usage: bubali-wasm-spec DIRECTORY [SUBSTRING] [--v2] [--verbose] [--validate] [--jit=MODE]\n", .{});
        return 2;
    }
    var results = Results{};
    var filter: Name = "";
    for (args[2..]) |arg| {
        if (eq(arg, "--validate")) results.validation_only = true else if (eq(arg, "--jit=off")) results.mode = .off else if (eq(arg, "--jit=optimized")) results.mode = .optimized else if (eq(arg, "--jit=baseline")) results.mode = .baseline else if (eq(arg, "--jit=auto")) results.mode = .auto else if (eq(arg, "--v2")) results.version = .v2 else if (eq(arg, "--verbose")) results.verbose = true else filter = arg;
    }
    const dir = try Io.Dir.cwd().openDir(io, args[1], .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList(Name) = .empty;
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !eq(entry.basename, "test.json") or std.mem.find(u8, entry.path, filter) == null) continue;
        try files.append(a, try a.dupe(u8, entry.path));
    }
    if (files.items.len == 0) return error.NoTests;
    std.mem.sort(Name, files.items, {}, less);
    for (files.items) |path| try runFile(io, dir, path, &results);
    print("{d} modules, {d} actions, {d} compiled, {d} native and {d} interpreter entries\n", .{ results.modules, results.actions, results.compiled, results.native, results.executed });
    print("WebAssembly {d}/{d} passed, {d} failed, {d} files, {d} text-only modules excluded\n", .{ results.total - results.failed, results.total, results.failed, results.files, results.text });
    return if (results.failed == 0) 0 else 1;
}

fn width(t: Name) u8 {
    return if (eq(t, "i8")) 8 else if (eq(t, "i16")) 16 else if (eq(t, "f32") or eq(t, "i32")) 32 else 64;
}
fn lane(s: Name, k: u8) !Raw {
    const bits: Raw = if (s[0] == '-') @bitCast(try std.fmt.parseInt(i128, s, 10)) else try std.fmt.parseInt(Raw, s, 10);
    return bits & ((@as(Raw, 1) << @intCast(k)) - 1);
}
fn checkNumber(s: Name, k: u8, bits: Raw) !bool {
    if (std.mem.startsWith(u8, s, "nan:")) {
        const canonical: Raw = if (k == 32) 0x7fc00000 else 0x7ff8000000000000;
        return if (eq(s, "nan:canonical")) (bits & ~(@as(Raw, 1) << @intCast(k - 1))) == canonical else bits & canonical == canonical;
    }
    return try lane(s, k) == bits;
}
fn trapText(expected: Name, actual: Name) bool {
    if (std.mem.find(u8, actual, expected) != null) return true;
    const pairs = [_]struct { Name, Name }{
        .{ "out of bounds memory access", "memory access out of bounds" },
        .{ "out of bounds table access", "table index is out of bounds" },
        .{ "out of bounds array access", "array element access out of bounds" },
        .{ "undefined element", "table index is out of bounds" },
        .{ "uninitialized element", "null function or function signature mismatch" },
        .{ "indirect call", "null function or function signature mismatch" },
        .{ "integer divide by zero", "divide by zero" },
        .{ "cast failure", "illegal cast" },
        .{ "null ", "dereferencing a null pointer" },
    };
    for (pairs) |pair| if (std.mem.startsWith(u8, expected, pair[0]) and eq(actual, pair[1])) return true;
    return false;
}
const Suite = struct {
    vm: *VM,
    a: A,
    imports: V,
    last: V = V.undef,
    instances: std.StringHashMapUnmanaged(V) = .empty,
    definitions: std.StringHashMapUnmanaged(V) = .empty,
    refs: std.StringHashMapUnmanaged(V) = .empty,

    fn init(vm: *VM, a: A) !Suite {
        const imports = try vm.heap.object(V.nil, .ordinary);
        try vm.retain(imports);
        const m = try link.compile(vm, @embedFile("spectest.wasm"));
        const s = try link.instantiate(vm, m, V.undef);
        try vm.put(imports, "spectest", store.instance(s).exports);
        return .{ .vm = vm, .a = a, .imports = imports };
    }
    fn ref(s: *Suite, key: Name) !Raw {
        const entry = try s.refs.getOrPut(s.a, key);
        if (!entry.found_existing) {
            const v = try s.vm.object(.object, .ordinary);
            try s.vm.retain(v);
            entry.value_ptr.* = v;
        }
        return entry.value_ptr.bits;
    }
    fn input(s: *Suite, item: Json) !Raw {
        const t = str(item, "type");
        const val = str(item, "value");
        if (eq(t, "v128")) {
            const k = width(str(item, "lane_type"));
            var x: Raw = 0;
            for (get(item, "value").array.items, 0..) |v, i| x |= (try lane(v.string, k)) << @intCast(i * k);
            return x;
        }
        if (std.mem.endsWith(u8, t, "ref")) return if (eq(val, "null")) store.nil else s.ref(val);
        return lane(val, width(t));
    }
    fn check(s: *Suite, item: Json, bits: Raw, t: w.Type) anyerror!bool {
        const kind = str(item, "type");
        if (eq(kind, "either")) {
            for (get(item, "values").array.items) |alt| if (try s.check(alt, bits, t)) return true;
            return false;
        }
        if (eq(kind, "v128")) {
            if (t != .v128) return false;
            const k = width(str(item, "lane_type"));
            const mask = (@as(Raw, 1) << @intCast(k)) - 1;
            for (get(item, "value").array.items, 0..) |v, i| if (!try checkNumber(v.string, k, (bits >> @intCast(i * k)) & mask)) return false;
            return true;
        }
        const val = str(item, "value");
        if (t.ref()) {
            if (eq(val, "null") or eq(kind, "refnull") or std.mem.startsWith(u8, kind, "null")) return bits == store.nil;
            if (bits == store.nil) return false;
            if (val.len != 0) return bits == try s.ref(val);
            const got = store.referenceType(store.value(bits));
            if (eq(kind, "anyref") or eq(kind, "externref")) return true;
            if (eq(kind, "eqref")) return w.Type.eqref.accepts(got);
            return eq(kind, @tagName(got));
        }
        if (!eq(kind, @tagName(t))) return false;
        return checkNumber(val, width(kind), bits);
    }
    fn current(s: *Suite, name: Name) !V {
        if (name.len == 0) {
            if (!s.last.isObject()) return error.UnknownInstance;
            return s.last;
        }
        return s.instances.get(name) orelse error.UnknownInstance;
    }
    fn create(s: *Suite, module: V, name: Name) !void {
        const v = try link.instantiate(s.vm, module, s.imports);
        if (s.last.isObject()) s.vm.release(s.last);
        s.last = v;
        try s.vm.retain(v);
        if (name.len != 0) {
            try s.vm.retain(v);
            try s.instances.put(s.a, name, v);
        }
    }
    fn checkModule(s: *Suite, module: V, cmd: Json) !void {
        const kind = str(cmd, "type");
        if (eq(kind, "module_definition")) {
            try s.vm.retain(module);
            try s.definitions.put(s.a, str(cmd, "name"), module);
        } else if (eq(kind, "module")) {
            try s.create(module, str(cmd, "name"));
        } else {
            const link_failure = eq(kind, "assert_unlinkable");
            if (!link_failure and !eq(kind, "assert_uninstantiable")) return error.UnknownCommand;
            if (link.instantiate(s.vm, module, s.imports)) |_| return error.ExpectedFailure else |err| {
                if (err != error.Exception) return err;
                const reason = s.vm.exception;
                const name = (try s.vm.get(reason, "name")).bytes();
                const message = (try s.vm.get(reason, "message")).bytes();
                if (link_failure) {
                    if (!eq(name, "LinkError") and !(eq(name, "TypeError") and eq(str(cmd, "text"), "unknown import"))) return error.WrongLinkFailure;
                } else if (!eq(name, "RuntimeError") or !trapText(str(cmd, "text"), message)) return error.WrongInstantiationFailure;
                s.vm.exception = V.undef;
            }
        }
    }
    fn action(s: *Suite, cmd: Json) !void {
        const vm = s.vm;
        const kind = str(cmd, "type");
        if (eq(kind, "module_instance")) {
            const m = s.definitions.get(str(cmd, "module")) orelse return error.UnknownDefinition;
            return s.create(m, str(cmd, "instance"));
        }
        if (eq(kind, "register")) {
            const v = try s.current(str(cmd, "name"));
            return vm.put(s.imports, (try vm.utf8String(str(cmd, "as"))).bytes(), store.instance(v).exports);
        }
        const act = get(cmd, "action");
        const inst = try s.current(str(act, "module"));
        const obj = try vm.get(store.instance(inst).exports, (try vm.utf8String(str(act, "field"))).bytes());
        const expected = get(cmd, "expected");
        if (eq(str(act, "type"), "get")) {
            const g = store.globalValue(obj) orelse return error.UnknownGlobal;
            if (eq(kind, "action")) return;
            if (expected.array.items.len != 1 or !try s.check(expected.array.items[0], g.get(), g.kind.ty)) return error.WrongGlobal;
            return;
        }
        if (!store.isFunction(obj)) return error.UnknownFunction;
        const sig = store.signature(obj);
        const args = get(act, "args").array.items;
        const params = try vm.temp().alloc(Raw, args.len);
        for (args, params) |item, *p| p.* = try s.input(item);
        const out = try vm.temp().alloc(Raw, sig.results.len);
        wasm.run.invoke(vm, obj, params, out) catch |err| {
            if (err != error.Exception) return err;
            const ex = vm.exception;
            if (eq(kind, "assert_exception")) {
                if (!store.isException(ex)) return error.ExpectedException;
            } else if (eq(kind, "assert_trap")) {
                if (!eq((try vm.get(ex, "name")).bytes(), "RuntimeError") or !trapText(str(cmd, "text"), (try vm.get(ex, "message")).bytes())) return error.WrongTrap;
            } else if (eq(kind, "assert_exhaustion")) {
                if (!eq((try vm.get(ex, "name")).bytes(), "RangeError")) return error.ExpectedExhaustion;
            } else return err;
            vm.exception = V.undef;
            return;
        };
        if (eq(kind, "action")) return;
        if (!eq(kind, "assert_return")) return error.ExpectedTrap;
        if (expected.array.items.len != out.len) return error.ResultLength;
        for (out, expected.array.items, sig.results) |x, v, t| {
            if (!try s.check(v, x, t)) {
                print("  result 0x{x} expected {s} {s}\n", .{ x, str(v, "type"), str(v, "value") });
                return error.ResultMismatch;
            }
        }
    }
};
