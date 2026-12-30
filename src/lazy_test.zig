//! Deferred functions must end up with the same code as when the whole
//! program is compiled at once. Compare both trees instruction by
//! instruction, then exercise the first entry in every tier.
const std = @import("std");
const bubali = @import("root.zig");
const bc = @import("bytecode.zig");
const compiler = @import("compiler.zig");
const lex = @import("lexer.zig");
const V = @import("value.zig").Value;
const testing = std.testing;
const Engine = bubali.Engine;

pub const Counts = struct { functions: usize = 0, deferred: usize = 0, nested: usize = 0 };

fn same(label: []const u8, code: *const bc.Code, ok: bool) error{Different}!void {
    if (ok) return;
    std.debug.print("{s}: function '{s}' at {s}...\n", .{ label, code.name, code.source[0..@min(80, code.source.len)] });
    return error.Different;
}

/// The captures of a deferred function follow the syntax tree's order.
/// Matching storage in the parent gives the correspondence of the indices.
fn captures(a: std.mem.Allocator, x: *const bc.Code, y: *const bc.Code, outer: []const u32) ![]u32 {
    try same("capture count", x, x.captures.len == y.captures.len);
    const map = try a.alloc(u32, x.captures.len);
    for (map, x.captures) |*to, cap| {
        const index = if (cap.local) cap.index else outer[cap.index];
        to.* = for (y.captures, 0..) |other, i| {
            if (other.local == cap.local and other.index == index) break @intCast(i);
        } else {
            try same("captured binding", x, false);
            unreachable;
        };
    }
    return map;
}

fn equalValue(x: V, y: V) bool {
    return if (x.isString() and y.isString()) std.mem.eql(u8, x.bytes(), y.bytes()) else x.bits == y.bits;
}

pub fn compare(a: std.mem.Allocator, x: *const bc.Code, y: *const bc.Code, outer: []const u32) !void {
    const map = try captures(a, x, y, outer);
    inline for (.{ "regs", "kind", "strict", "generator", "async_fn", "length", "params_offset", "simple_parameters", "forward_pc", "forward_slot", "has_templates", "has_tail_calls", "field_init", "default_ctor", "opaque_source" }) |field|
        try same(field, x, @field(x, field) == @field(y, field));
    inline for (.{ "name", "source", "filename" }) |field| try same(field, x, std.mem.eql(u8, @field(x, field), @field(y, field)));
    try same("constructor source", x, std.mem.eql(u8, x.tables().constructor_source, y.tables().constructor_source));
    try same("boxed", x, std.mem.eql(bool, x.boxed, y.boxed));
    try same("mapped", x, (x.tables().mapped_args == null) == (y.tables().mapped_args == null));
    if (x.tables().mapped_args) |slots| try same("mapped", x, std.mem.eql(u32, slots, y.tables().mapped_args.?));
    try same("keys", x, x.keys.len == y.keys.len);
    for (x.keys, y.keys) |k, l| try same("key", x, std.mem.eql(u8, k, l));
    try same("constants", x, x.constants.len == y.constants.len);
    for (x.constants, y.constants) |v, w| try same("constant", x, equalValue(v, w));
    try same("patterns", x, x.tables().patterns.len == y.tables().patterns.len);
    try same("plans", x, x.tables().class_plans.len == y.tables().class_plans.len);
    try same("literals", x, x.tables().literals.len == y.tables().literals.len);
    try same("positions", x, std.mem.eql(u8, x.positions.compiled.changes(), y.positions.compiled.changes()));
    try same("instruction count", x, x.insts.len == y.insts.len);
    for (x.insts, y.insts) |i, j| {
        var want = i;
        const got = j;
        switch (i.op) {
            .read_up => want.b = map[i.b],
            .write_up => want.a = map[i.a],
            else => {},
        }
        try same("slot", x, i.slot == j.slot);
        if (i.slot == .binding) try same("binding name", x, std.mem.eql(u8, i.payload.binding[0..i.e], j.payload.binding[0..j.e]));
        inline for (@typeInfo(bc.Inst).@"struct".field_names) |field| {
            if (comptime !std.mem.eql(u8, field, "payload")) try same(field, x, std.meta.eql(@field(want, field), @field(got, field)));
        }
    }
    try same("children", x, x.children.len == y.children.len);
    for (x.children, y.children) |k, l| try compare(a, k, l, map);
}

/// Compile a script both ways. Also used to check complete libraries.
pub const Goal = enum { script, strict, module };

fn compileAs(a: std.mem.Allocator, source: []const u8, goal: Goal, diag: *lex.Diagnostic, dialect: lex.Dialect) lex.Error!*bc.Code {
    if (goal != .module) return compiler.compileIn(a, a, source, "x.js", diag, goal == .strict, dialect);
    const m = try a.create(@import("module_record.zig").Module);
    m.* = .{ .filename = "x.js" };
    return compiler.compileModule(a, a, source, m, diag, dialect, .v3);
}

pub fn check(gpa: std.mem.Allocator, source: []const u8, goal: Goal) !Counts {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var left: lex.Diagnostic = .{};
    var right: lex.Diagnostic = .{};
    const eager = compileAs(a, source, goal, &left, .{ .lazy = false }) catch |err| {
        // Errors have to be reported at once, with the same message.
        try testing.expectError(err, compileAs(a, source, goal, &right, .{}));
        try testing.expectEqualStrings(left.message, right.message);
        try testing.expectEqual(left.loc, right.loc);
        return .{};
    };
    const code = try compileAs(a, source, goal, &right, .{});
    var counts: Counts = .{};
    try expand(a, code, &right, &counts, false);
    try compare(a, eager, code, &.{});
    return counts;
}

fn expand(a: std.mem.Allocator, code: *bc.Code, diag: *lex.Diagnostic, counts: *Counts, inside: bool) !void {
    counts.functions += 1;
    const deferred = code.deferred() != null;
    if (deferred) {
        counts.deferred += 1;
        counts.nested += @intFromBool(inside);
        var temporary = std.heap.ArenaAllocator.init(a);
        defer temporary.deinit();
        compiler.materialize(temporary.allocator(), a, code, diag, .{}) catch |err| {
            std.debug.print("materialize {s}: {s}\n", .{ code.name, diag.message });
            return err;
        };
    }
    for (code.children) |child| try expand(a, child, diag, counts, inside or deferred);
}

const samples = [_][]const u8{
    // Captures through several levels, with shadowing in every kind of scope.
    \\function outer(a, b) {
    \\  let i = 1, x = 2; const k = 3; var late = 4;
    \\  function first() { for (let i = 0; i < 3; i++) { x += i } return i + x + k; /* padding padding padding */ }
    \\  const second = (x) => { { let k = x; k++ } return [x, k, late, a, arguments.length]; /* padding padding */ };
    \\  function third() { try { throw b } catch (b) { return b } finally { b = a } /* padding padding padding padding */ }
    \\  return class Named { #p = x; static s = k; get v() { return this.#p + third() + Named.s /* padding padding */ } };
    \\}
    ,
    // Defaults cannot see body variables. The function's own name can be shadowed.
    \\var free = 1; (function () { var free = 2, body = 3;
    \\  function defaults(p = () => body, q = free, { r = p, ...s } = {}, [t, , u = q] = []) { var body = 9, free; return [p(), q, r, s, t, u, body, free] }
    \\  const f = function self(n) { if (n) { self = 1; return self(n - 1) } return typeof self /* padding padding */ };
    \\  const g = function self(n) { var self = n; return self /* padding padding padding padding padding */ };
    \\  label: for (const v of [1, 2]) { for (const w in { v }) { if (w) continue label; else break label } }
    \\  return [defaults, f, g] })();
    ,
    // The method, arrow and generator contexts have to survive parsing again.
    \\const o = { async *gen(await_, y) { for await (const v of y) yield* [v, await await_]; /* padding padding padding */ },
    \\  get prop() { return super.prop ?? new.target /* padding padding padding padding padding padding padding */ },
    \\  ['computed' + 1](a) { "use strict"; const f = async (q) => { await q; return () => super.x + a }; return f /* padding */ } };
    \\function* g() { const h = () => { yield_ = 1; return this /* padding padding padding padding padding padding */ }; yield h }
    \\for (var arrow = (x) => { return 'a' in x /* padding padding padding padding padding padding padding */ }; false;);
    \\const tag = (s) => { return s`x${s => { return s }}y` + `${[1, 2].map((z) => { return z * 2 /* padding padding */ })}` };
    ,
    // The parser releases these bodies before it knows that the compiler
    // needs them at once: called in place, passed to such a call, or inside
    // a scope that is resolved at run time.
    \\(function (root, factory) { root.api = factory(function helper(x) { return x + root.length /* padding padding */ }) })(this || [], function (h) { let kept = 1;
    \\  return { a() { return h(kept) + (() => { return this.b + arguments.length /* padding padding */ })() }, b: class { #q = 2; read() { return (() => { return this.#q + kept /* padding padding */ })() } } } });
    \\function scoped(o) { with (o) { var f = function named(n) { return n ? named(n - 1) : (() => { return p + o.p /* padding */ })() /* padding padding */ } } return f }
    \\function direct(s) { const inner = (v) => { const deep = function () { return [v, s, arguments.length] /* padding padding */ }; return deep }; eval(s); return inner /* padding */ }
    \\var \\u0061bc = 1; function escapes() { return `${\\u0061bc}\\n` + "\\x41" + abc + ((q) => { return q + \\u0061bc /* padding padding padding padding */ })("\\u{42}") }
    ,
    // Programs with an early error report it when they are loaded.
    "function f() { let a = 1; { var a = 2 } return 'padding padding padding padding padding padding' }",
    "function f() { let a = 1; let a = 2; return 'padding padding padding padding padding padding' }",
    "function f() { foo: for (;;) { break bar } return 'padding padding padding padding padding padding' }",
    "function f() { 'use strict'; eval = 1; return 'padding padding padding padding padding padding' }",
    "function f() { return this.#missing + 'padding padding padding padding padding padding padding' }",
    "function f() { return /(/.test('padding padding padding padding padding padding padding padding') }",
    "function f() { try {} catch ([e]) { var e } return 'padding padding padding padding padding padding' }",
    "function f() { return { __proto__: 1, '__proto__': 2, padding: 'padding padding padding padding' } }",
    "function f() { ({ a = 1 }); return 'padding padding padding padding padding padding padding' }",
    "function f() { a?.b.c = 1; return 'padding padding padding padding padding padding padding' }",
    "class A { x = () => { return arguments; /* padding padding padding padding padding padding */ } }",
    "function f() { super.x; return 'padding padding padding padding padding padding padding' }",
    // These forms are compiled at once. The result is the same either way.
    "function f(a) { with (a) { return b } } function g(a) { return eval(a) + 'padding padding padding' }",
    "function f() { if (1) { function inner() {} } return inner; /* padding padding padding padding */ }",
};

test "deferred functions compile to the same code" {
    for (samples) |source| {
        for (std.enums.values(Goal)) |goal| _ = try check(testing.allocator, source, goal);
    }
    const counts = try check(testing.allocator, samples[0], .script);
    try testing.expect(counts.deferred >= 4 and counts.nested >= 3);
}

test "switch labels and statements reuse the same scratch registers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(a, "function f(x) { switch (x) {");
    for (0..256) |i| {
        try source.print(a, "case {d}: var a = x + 1, b = a * x; if (b) return b; break;\n", .{i});
    }
    try source.appendSlice(a, "} return x }");
    var diag: lex.Diagnostic = .{};
    const root = try compiler.compileIn(a, a, source.items, "x.js", &diag, false, .{ .lazy = false });
    try testing.expect(root.children[0].regs < 32);
    _ = try check(testing.allocator, source.items, .script);
}

test "parsing gives back the trees of functions that compile later" {
    // Without releasing them, each repetition adds about 5 KB of nodes.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    for (0..500) |i| try source.print(testing.allocator, "function f{d}(a, b) {{ if (a.x === b.y) {{ return [a.x, b.y, {{ a, b, c: a + b * 2 }}].map((v) => {{ return f0(v, a.z.w) + v.length - 1; }}); }} for (let i = 0; i < a.length; i++) b.push(a[i] + i); return b; }}\n", .{i});
    var used: [2]usize = undefined;
    for (&used, [_]bool{ true, false }) |*bytes, lazy| {
        var tree = testing.FailingAllocator.init(testing.allocator, .{});
        var syntax = std.heap.ArenaAllocator.init(tree.allocator());
        defer syntax.deinit();
        var diag: lex.Diagnostic = .{};
        const program = try @import("parser.zig").parseEval(syntax.allocator(), source.items, &diag, false, .normal, .{ .lazy = lazy });
        try testing.expectEqual(500, program.body.len);
        try testing.expectEqual(lazy, program.body[0].data.fn_decl.summary != null);
        bytes.* = tree.allocated_bytes;
    }
    try testing.expect(used[0] * 5 < used[1]);
}

test "deferred functions acquire optional tables in the program arena" {
    const source =
        \\function f(a) {
        \\    class Child { constructor(v) { this.v = v } }
        \\    return { instance: new Child(arguments[0]), pattern: /test/i };
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: lex.Diagnostic = .{};
    const root = try compiler.compileIn(a, a, source, "x.js", &diag, false, .{});
    const code = root.children[0];
    try testing.expect(code.deferred() != null and code.extra_tables == null);
    try testing.expectEqual(0, code.tables().patterns.len);
    {
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        try compiler.materialize(scratch.allocator(), a, code, &diag, .{});
    }
    try testing.expect(code.deferred() == null);
    try testing.expectEqual(1, code.tables().mapped_args.?.len);
    try testing.expectEqual(1, code.tables().patterns.len);
    try testing.expectEqual(1, code.tables().literals.len);
    try testing.expectEqualStrings("instance", code.tables().literals[0].names[0]);
    try testing.expect(code.children[0].tables().constructor_source.len != 0);
}

test "a failed allocation leaves a deferred function ready for another try" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: lex.Diagnostic = .{};
    const root = try compiler.compileIn(a, a, samples[0], "x.js", &diag, false, .{});
    const code = root.children[0];
    var attempts: usize = 0;
    while (code.deferred() != null) : (attempts += 1) {
        var fail = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = attempts });
        var scratch = std.heap.ArenaAllocator.init(fail.allocator());
        defer scratch.deinit();
        compiler.materialize(scratch.allocator(), a, code, &diag, .{}) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            try testing.expectEqual(1, code.insts.len);
        };
    }
    try testing.expect(attempts > 0 and code.insts.len > 1);
}

test "deferred functions run the first time through every kind of call" {
    for ([_]bubali.JitMode{ .off, .baseline, .optimized, .auto }) |mode| {
        if (mode != .off and !bubali.jit_supported) continue;
        var vm = try Engine.init(testing.allocator, .{ .jit = mode, .threshold = 2, .gc_interval = 5 });
        defer vm.deinit();
        const result = try vm.eval(
            \\const pad = 'padding padding padding padding padding padding'; let hits = 0;
            \\const o = { get g() { hits++; return pad.length + hits + 'getter getter getter getter' .length },
            \\  set s(v) { hits += v; this.saved = [v, 'setter setter setter setter setter setter setter'] },
            \\  *it() { for (let i = 0; i < 3; i++) yield i + hits * 0; return 'iterator iterator iterator' } };
            \\class Base { constructor(v) { this.v = v } twice() { hits++; return this.v * 2 /* padding padding padding padding */ } }
            \\class Sub extends Base { twice() { return super.twice() + 1 /* padding padding padding padding padding padding */ } }
            \\function never() { return undefinedName + 'never called, never compiled, never compiled' }
            \\function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2) /* padding padding padding padding */ }
            \\async function wait(v) { const r = await v; hits += r; return [r, 'async async async async async async'] }
            \\let out = []; for (let i = 0; i < 40; i++) {
            \\  out = [o.g > 0, (o.s = 1, o.saved[0]), [...o.it()].join(''), new Sub(i).twice(), [3, 1, 2].sort((a, b) => { return a - b /* padding padding padding padding */ }).join('')] }
            \\out.push(fib(12), Reflect.apply(fib, null, [5]), fib.bind(null, 6)(), never.length, String(never).length);
            \\wait(5).then((r) => { out.push(r[0]); globalThis.done = out.join() + '/' + hits + '/' + pad.length }); void 0
        , "calls.js");
        _ = result;
        try vm.drainJobs();
        try testing.expectEqualStrings("true,1,012,79,123,144,5,8,0,90,5/125/47", (try vm.eval("done", "done.js")).bytes());
        const code = Object.from(try vm.eval("never", "never.js")).functionCode().?;
        try testing.expect(code.deferred() != null);
        try testing.expectError(error.Exception, vm.eval("never()", "throw.js"));
        try testing.expect(code.deferred() == null);
    }
}
const Object = @import("heap.zig").Object;

test "dynamic functions collect feedback before compiling unless native entry was requested" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    for ([_]bubali.Options{ .{}, .{ .baseline_first = true }, .{ .adaptive_osr = false }, .{ .threshold = 8 } }, 0..) |options, i| {
        var vm = try Engine.init(testing.allocator, options);
        defer vm.deinit();
        const functions = try vm.eval(
            \\function make(x,y) {
            \\  const z = 2;
            \\  return eval("(function(n) { return n + x + y + z; })");
            \\}
            \\const callbacks = [new Function("n", "return n+7"), make(1,4),
            \\                   (0,eval)("(function(n) { return n+7; })")];
            \\callbacks
        , "dynamic.js");
        for (Object.from(functions).itemSlice()) |fun| {
            const code = Object.from(fun).functionCode().?;
            try testing.expectEqual(10, (try vm.call(fun, V.undef, &.{V.int(3)})).asNum());
            try testing.expectEqual(i == 0, code.interpreted_feedback);
            try testing.expectEqual(i == 0, code.baseline == null);
            try vm.collect();
            for (0..48) |_| {
                try testing.expectEqual(12, (try vm.call(fun, V.undef, &.{V.int(5)})).asNum());
            }
            try testing.expect(code.optimized != null);
        }
    }
}

test "small scripts avoid new baseline mappings when many source units remain live" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    var vm = try Engine.init(testing.allocator, .{});
    defer vm.deinit();
    var scripts: [128]*bc.Code = undefined;
    for (&scripts) |*slot| slot.* = try vm.compile("42", "unit.js");
    const last = scripts[scripts.len - 1];
    try testing.expectEqual(42, (try vm.run(last)).asNum());
    try testing.expect(last.interpreted_feedback and last.baseline == null);
    for (scripts) |unit| vm.releaseCode(unit);
    try vm.collect();
    const next = try vm.compile("41", "next.js");
    defer vm.releaseCode(next);
    try testing.expectEqual(41, (try vm.run(next)).asNum());
    try testing.expect(next.baseline != null);
}

test "indirect eval owns its source metadata across collection of the creator" {
    var vm = try Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const file = "library/component/renderer/loaders/indirect.js";
    const fun = try vm.eval(
        \\(0, eval)("(function kept(x) { return x + 1 })")
    , file);
    try vm.retain(fun);
    defer vm.release(fun);
    try vm.collect();
    const code = Object.from(fun).functionCode().?;
    try testing.expectEqualStrings(file, code.filename);
    try testing.expectEqualStrings(file, code.importBase());
    try testing.expect(std.mem.find(u8, code.owner.?.script.origin.?, file) != null);
    try testing.expectEqual(9, (try vm.call(fun, V.undef, &.{V.int(8)})).asNum());
}

test "a large script trains deferred functions before optimization and keeps side exits precise" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    const source = "let visits=0; function plus(x) { /*" ++ @as([8192]u8, @splat(' ')) ++
        "*/ visits++; return x+1 } plus;" ++ @as([64 * 1024]u8, @splat(' '));
    for ([_]bubali.Options{ .{}, .{ .adaptive_osr = false }, .{ .baseline_first = true } }) |options| {
        const adaptive = options.adaptive_osr and !options.baseline_first;
        var vm = try Engine.init(testing.allocator, options);
        defer vm.deinit();
        const fun = try vm.eval(source, "library.js");
        const code = Object.from(fun).functionCode().?;
        try testing.expect(code.deferred() != null);
        try testing.expectEqual(@as(f64, 4), (try vm.call(fun, V.undef, &.{V.int(3)})).asNum());
        try testing.expect(code.deferred() == null and code.hasFeedback());
        try testing.expectEqual(adaptive, code.baseline == null);
        try testing.expectEqual(adaptive, code.interpreted_feedback);
        for (0..48) |_| _ = try vm.call(fun, V.undef, &.{V.int(5)});
        try testing.expect(code.optimized != null);
        try vm.collect();
        const changed = try vm.eval("plus('a') + '/' + visits", "change.js");
        try testing.expectEqualStrings("a1/50", changed.bytes());
        try testing.expect(code.baseline != null);
        try testing.expect(vm.stats.deoptimizations > 0);
        try testing.expectEqual(0, vm.stats.fallbacks);
    }
}

test "the first optimized image of a large interpreted body earns its compile cost" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    const a = testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(a);
    try source.appendSlice(a, "function large(x){");
    for (0..220) |_| try source.appendSlice(a, "x+=1;");
    try source.appendSlice(a, "return x} large");
    try source.appendNTimes(a, ' ', 64 * 1024);
    for ([_]bubali.Options{ .{}, .{ .adaptive_osr = false }, .{ .threshold = 8 }, .{ .baseline_first = true } }, 0..) |options, variant| {
        var vm = try Engine.init(a, options);
        defer vm.deinit();
        const fun = try vm.eval(source.items, "large-library.js");
        const code = Object.from(fun).functionCode().?;
        const threshold = if (variant == 0) 4 * options.threshold else options.threshold;
        for (1..threshold) |_| {
            _ = try vm.call(fun, V.undef, &.{V.int(5)});
        }
        try testing.expect(code.insts.len >= 768);
        try testing.expectEqual(variant == 0, code.interpreted_feedback);
        try testing.expect(code.optimized == null);
        try testing.expectEqual(@as(f64, 225), (try vm.call(fun, V.undef, &.{V.int(5)})).asNum());
        try testing.expect(code.optimized != null);
    }
}

test "polymorphic calls can reuse guarded return expressions without installing an image" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    const program =
        \\const group = [];
        \\for (let i = 0; i < 16; i++) {
        \\    group.push(Function("x", "return x + " + i));
        \\    group.push(Function("x", "return (x - " + i + ") * 3 < 0 ? x : 0"));
        \\    group.push(Function("x", "return Math.abs(x - " + i + ")"));
        \\    group.push(Function("x", "return String(x + " + i + ").length"));
        \\}
        \\function dispatch(f, x) {
        \\    const result = f(x);
        \\    return result;
        \\}
        \\for (let k = 0; k < 72; k++) {
        \\    for (let i = 0; i < 16; i++) {
        \\        if (dispatch(group[4*i], k) !== k+i ||
        \\            dispatch(group[4*i+1], k) !== (k < i ? k : 0) ||
        \\            dispatch(group[4*i+2], k) !== Math.abs(k-i) ||
        \\            dispatch(group[4*i+3], k+1200) !== 4) throw "wrong result";
        \\    }
        \\}
        \\group[63]
    ;
    for ([_]bubali.Options{
        .{},
        .{ .baseline_first = true },
        .{ .threshold = 4 },
        .{ .fuel = 4_000_000 },
        .{ .max_heap_bytes = 32 * 1024 * 1024 },
        .{ .profile = true },
    }, 0..) |options, i| {
        var vm = try Engine.init(testing.allocator, options);
        defer vm.deinit();
        const fun = try vm.eval(program, "changing-targets.js");
        const code = Object.from(fun).functionCode().?;
        if (i == 0) {
            try testing.expect(vm.stats.leaf_calls > 3000);
            try testing.expect(code.interpreted_feedback and code.optimized == null);
            // Entry outside the polymorphic call site still gets a normal tier.
            for (0..48) |_| try testing.expectEqual(4, (try vm.call(fun, V.undef, &.{V.int(2000)})).asNum());
            try testing.expect(code.optimized != null);
        } else try testing.expectEqual(0, vm.stats.leaf_calls);
    }
}

test "the first direct job entry can transfer from a deferred strict body" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const forward = try vm.eval(
        \\function finish(x) { return x + 1; }
        \\function forward(x) {
        \\    "use strict";
        \\    return finish(x + 1);
        \\}
        \\forward
    , "first-transfer.js");
    const code = Object.from(forward).functionCode().?;
    try testing.expect(code.deferred() != null);
    const before = vm.stats.tail_calls;
    const result = try @import("execution.zig").jobCallback(&vm, forward, &.{V.int(40)});
    try testing.expect(result.is(V.int(42)));
    try testing.expect(code.deferred() == null);
    try testing.expect(code.has_tail_calls);
    try testing.expectEqual(before + 1, vm.stats.tail_calls);
    try testing.expect(vm.tail_roots == null);
    try testing.expectEqual(0, vm.call_depth);

    // Reflect.apply takes a direct call path from a running JS frame.
    // A cold wrapper must disappear from the reflected stack too.
    const caller = try vm.eval(
        \\function target() { return target.caller === drive; }
        \\function wrapper(x) {
        \\    "use strict";
        \\    return target(x + 1);
        \\}
        \\function drive() { return Reflect.apply(wrapper, null, [1]); }
        \\drive()
    , "first-caller.js");
    try testing.expect(caller.is(V.yes));
    try testing.expectEqual(before + 2, vm.stats.tail_calls);
}

test "deferred siblings share the placeholder and keep independent source positions" {
    const source =
        \\function first(x) {
        \\    const scaled = x * 2; return scaled + x * 3 + 1;
        \\}
        \\function second(x) {
        \\    const shifted = x + 9; return shifted + x * 5 + 2;
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: lex.Diagnostic = .{};
    const root = try compiler.compileIn(a, a, source, "siblings.js", &diag, false, .{});
    const first = root.children[0];
    const second = root.children[1];
    const origin = second.deferred().?;
    try testing.expect(first.deferred().? != origin);
    try testing.expect(first.insts.ptr == second.insts.ptr);
    const placeholder = first.insts.ptr;
    try compiler.materialize(a, a, first, &diag, .{});
    try testing.expect(first.deferred() == null and first.insts.ptr != placeholder);
    try testing.expect(second.deferred() == origin and second.insts.ptr == placeholder);
    const first_loc = first.positions.at(0);
    try compiler.materialize(a, a, second, &diag, .{});
    try testing.expect(second.deferred() == null and second.insts.ptr != placeholder);
    try testing.expectEqual(first_loc, first.positions.at(0));
    try testing.expect(first_loc.line < second.positions.at(0).line);
}

test "a transient shape miss still reads the right slot before a bounded refresh" {
    if (!bubali.jit_supported) return error.SkipZigTest;
    const source =
        "const first={x:17}, second={y:1,x:29}; function read(o){return o.x} read;" ++
        @as([8192]u8, @splat(' '));
    var vm = try Engine.init(testing.allocator, .{});
    defer vm.deinit();
    const fun = try vm.eval(source, "two-shapes.js");
    const code = Object.from(fun).functionCode().?;
    const first = try vm.eval("first", "a.js");
    const second = try vm.eval("second", "b.js");
    for (0..64) |_| try testing.expectEqual(17, (try vm.call(fun, V.undef, &.{first})).asNum());
    try testing.expect(code.interpreted_feedback and code.optimized != null);

    const compiled = vm.stats.optimized_compilations;
    try testing.expectEqual(29, (try vm.call(fun, V.undef, &.{second})).asNum());
    try testing.expectEqual(17, (try vm.call(fun, V.undef, &.{first})).asNum());
    try testing.expectEqual(compiled, vm.stats.optimized_compilations);
    for (0..16) |_| try testing.expectEqual(29, (try vm.call(fun, V.undef, &.{second})).asNum());
    try testing.expectEqual(compiled + 1, vm.stats.optimized_compilations);
    try testing.expectEqual(17, (try vm.call(fun, V.undef, &.{first})).asNum());
    try testing.expectEqual(0, vm.stats.fallbacks);
}
