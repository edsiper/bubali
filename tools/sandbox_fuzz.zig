//! Fuzz the isolated runner and the engine inside it. Three kinds of input:
//! random calls of built-ins, mutated programs from tests/, and generated
//! programs whose output must agree with and without the JIT.
//! Any outcome that means a broken process or message is a finding.
//! Arguments: RUNNER TEST_RUNNER [--seconds=N] [--jobs=N] [--seed=N] [--out=DIR] [--kind=NAME]
const std = @import("std");
const sandbox = @import("bubali").sandbox;
const Allocator = std.mem.Allocator;
const Kind = enum { api, mutate, compare };

const State = struct {
    io: std.Io,
    exe: []const u8,
    /// The test build collects garbage constantly when a script asks for it.
    prober: []const u8,
    seed: u64,
    deadline: i96,
    only: ?Kind,
    out: []const u8,
    corpus: []const []const u8,
    next: std.atomic.Value(u64) = .init(0),
    findings: std.atomic.Value(u32) = .init(0),
    outcomes: [std.enums.values(sandbox.Outcome).len]std.atomic.Value(u64) = @splat(.init(0)),

    fn work(s: *State) void {
        while (std.Io.Clock.awake.now(s.io).nanoseconds < s.deadline) {
            const n = s.next.fetchAdd(1, .monotonic);
            s.one(s.seed +% n) catch |err| {
                std.debug.print("run {d}: {t}\n", .{ s.seed +% n, err });
                _ = s.findings.fetchAdd(1, .monotonic);
            };
        }
    }

    fn run(s: *State, a: Allocator, o: sandbox.Options, source: []const u8) !sandbox.Result {
        const r = try sandbox.run(a, s.io, o, source);
        _ = s.outcomes[@backingInt(r.outcome)].fetchAdd(1, .monotonic);
        return r;
    }

    fn one(s: *State, seed: u64) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        const kind = s.only orelse r.enumValue(Kind);
        const source = switch (kind) {
            .api => try std.fmt.allocPrint(a, "const SEED={d};{s}", .{ @as(u32, @truncate(seed)) | 1, @embedFile("fuzz_api.js") }),
            .mutate => try mutate(a, r, s.corpus),
            .compare => try generate(a, r),
        };
        var o = sandbox.Options{
            .exe = s.exe,
            .timeout_ms = 1000,
            .cpu_seconds = 2,
            .level = if (r.uintLessThan(u8, 4) == 0) .strict else .isolated,
            .eval = r.boolean(),
            .wasm = r.boolean(),
            .random = r.boolean(),
            .clock = r.enumValue(@FieldType(sandbox.Options, "clock")),
            .workers = if (r.uintLessThan(u8, 6) == 0) 2 else 0,
        };
        // Tight limits reach the paths where an allocation fails.
        if (r.uintLessThan(u8, 3) == 0) {
            o.heap_bytes = r.intRangeAtMost(usize, 600 << 10, 8 << 20);
            if (r.boolean()) o.memory_bytes = r.intRangeAtMost(usize, 2 << 20, 24 << 20);
        }
        const stress = r.uintLessThan(u8, 4) == 0;
        const text = if (stress) try std.mem.concat(a, u8, &.{ "//gc\n", source }) else source;
        if (stress) o.exe = s.prober;
        if (kind != .compare) {
            const result = try s.run(a, o, text);
            if (broken(result.outcome)) try s.report(seed, kind, o, text, result, "");
            return;
        }
        o = .{ .exe = if (stress) s.prober else s.exe, .timeout_ms = 3000 };
        const one_result = try s.run(a, o, text);
        if (broken(one_result.outcome)) return s.report(seed, kind, o, text, one_result, "");
        o.level = .strict;
        o.fuel = 1 << 40;
        const other = try s.run(a, o, text);
        if (broken(other.outcome)) return s.report(seed, kind, o, text, other, "");
        for ([_]sandbox.Outcome{ one_result.outcome, other.outcome }) |x| if (x != .ok and x != .exception) return;
        if (one_result.outcome != other.outcome or !std.mem.eql(u8, one_result.stdout, other.stdout) or !std.mem.eql(u8, one_result.message, other.message))
            try s.report(seed, kind, o, text, one_result, "JIT and interpreter differ");
    }

    fn broken(x: sandbox.Outcome) bool {
        return switch (x) {
            .crashed, .forbidden_syscall, .protocol, .setup => true,
            else => false,
        };
    }

    fn report(s: *State, seed: u64, kind: Kind, o: sandbox.Options, source: []const u8, r: sandbox.Result, note: []const u8) !void {
        _ = s.findings.fetchAdd(1, .monotonic);
        var buf: [512]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}/{t}-{d}.js", .{ s.out, kind, seed });
        try std.Io.Dir.cwd().createDirPath(s.io, s.out);
        try std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = source });
        std.debug.print("FINDING {s}: {t} signal={d} {s} level={t} heap={d} memory={d} eval={} wasm={} random={} clock={t} workers={d} {s}\n", .{
            path, r.outcome, r.signal, note, o.level, o.heap_bytes, o.memory_bytes, o.eval, o.wasm, o.random, o.clock, o.workers, r.message[0..@min(200, r.message.len)],
        });
    }
};

/// Tokens are close enough: words, numbers, strings and single characters.
fn tokens(a: Allocator, s: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const start = i;
        const c = s[i];
        i += 1;
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '$') {
            while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '$')) i += 1;
        } else if (c == '"' or c == '\'') {
            while (i < s.len and s[i] != c and s[i] != '\n') i += if (s[i] == '\\') 2 else 1;
            i = @min(i + 1, s.len);
        } else if (c == ' ' or c == '\n') {
            while (i < s.len and (s[i] == ' ' or s[i] == '\n')) i += 1;
        }
        try list.append(a, s[start..i]);
    }
    return list.items;
}

const odd = [_][]const u8{ "0", "-1", "-0", "NaN", "1e9", "2147483647", "-2147483648", "4294967295", "9007199254740993", "0.5", "1n", "null", "undefined", "[]", "{}", "\"\"", "\"length\"", "this", "arguments", "=>", "...", "yield", "await ", "async ", "new ", "delete ", "?.", "??", "**", "(", ")", "{", "}", "[", "]", "`", "/", "\\", "\xff", "\x00", "eval", "Proxy", "Symbol.iterator", ".length=0", ".length=1e6", ";for(let q=0;q<99;q++)", "try{", "}catch(e){}", "class A extends " };

fn keyword(s: []const u8) bool {
    for ([_][]const u8{ "var", "let", "const", "function", "return", "if", "else", "for", "while", "do", "of", "in", "new", "class", "extends", "try", "catch", "finally", "throw", "typeof", "delete", "yield", "await", "async", "switch", "case", "default", "break", "continue", "void", "instanceof", "static", "get", "set", "super", "with" }) |k| {
        if (std.mem.eql(u8, s, k)) return true;
    }
    return false;
}

fn mutate(a: Allocator, r: std.Random, corpus: []const []const u8) ![]const u8 {
    const base = try tokens(a, corpus[r.uintLessThan(usize, corpus.len)]);
    const other = try tokens(a, corpus[r.uintLessThan(usize, corpus.len)]);
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(a, base);
    // One wrong token makes a syntax error of the whole. Change little, and
    // mostly swap like for like.
    for (0..r.intRangeAtMost(usize, 1, 4)) |_| {
        if (list.items.len == 0) break;
        const at = r.uintLessThan(usize, list.items.len);
        const n = @min(list.items.len - at, r.intRangeAtMost(usize, 1, 20));
        const word = struct {
            fn is(s: []const u8) bool {
                return s.len != 0 and (std.ascii.isAlphanumeric(s[0]) or s[0] == '"' or s[0] == '\'');
            }
        }.is;
        if (r.uintLessThan(u8, 8) != 0) {
            // Replace a number with a number, or a name with a name.
            for (0..50) |_| {
                const i = r.uintLessThan(usize, list.items.len);
                const j = r.uintLessThan(usize, list.items.len);
                const x = list.items[i];
                if (x.len == 0 or !word(x)) continue;
                if (std.ascii.isDigit(x[0]) or x[0] == '"' or x[0] == '\'') {
                    list.items[i] = odd[r.uintLessThan(usize, 18)];
                    break;
                }
                const y = list.items[j];
                if (word(y) and std.ascii.isAlphabetic(y[0]) and !keyword(x) and !keyword(y)) {
                    list.items[i] = y;
                    break;
                }
            }
            continue;
        }
        switch (r.uintLessThan(u8, 6)) {
            0 => list.replaceRangeAssumeCapacity(at, n, &.{}),
            1 => list.items[at] = odd[r.uintLessThan(usize, odd.len)],
            2 => try list.insert(a, at, odd[r.uintLessThan(usize, odd.len)]),
            3 => try list.insertSlice(a, at, try a.dupe([]const u8, list.items[at..][0..n])),
            4 => {
                const from = r.uintLessThan(usize, other.len);
                try list.insertSlice(a, at, other[from..@min(other.len, from + 40)]);
            },
            else => list.items[at] = list.items[r.uintLessThan(usize, list.items.len)],
        }
    }
    return std.mem.concat(a, u8, list.items);
}

/// Small typed-looking programs with hot loops, changing types, aliasing and
/// exceptions. They end, and print everything they computed.
const Generator = struct {
    a: Allocator,
    r: std.Random,
    out: std.ArrayList(u8) = .empty,
    loops: u8 = 0,

    fn put(g: *Generator, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try g.out.print(g.a, fmt, args);
    }
    fn below(g: *Generator, n: usize) usize {
        return g.r.uintLessThan(usize, n);
    }
    fn variable(g: *Generator) []const u8 {
        return ([_][]const u8{ "a", "b", "c", "d", "o.x", "o.y", "p.x", "v[0]", "v[1]", "t[1]", "u[2]", "i" })[g.below(12)];
    }
    fn target(g: *Generator) []const u8 {
        return ([_][]const u8{ "a", "b", "c", "d", "o.x", "o.y", "p.x", "v[0]", "v[i&7]", "t[i&3]", "u[i&7]", "v[a&7]" })[g.below(12)];
    }
    fn expression(g: *Generator, depth: u8) Allocator.Error!void {
        if (depth == 0 or g.below(5) == 0) return switch (g.below(4)) {
            0 => g.put("{s}", .{([_][]const u8{ "0", "1", "-1", "3", "0.5", "-0", "NaN", "2147483647", "-2147483648", "4294967295", "1e300", "\"7\"", "\"x\"", "null", "undefined", "true" })[g.below(16)]}),
            else => g.put("{s}", .{g.variable()}),
        };
        switch (g.below(12)) {
            0...5 => {
                try g.put("(", .{});
                try g.expression(depth - 1);
                try g.put("{s}", .{([_][]const u8{ "+", "-", "*", "/", "%", "|0|", "&", "^", "<<", ">>", ">>>", "<", "<=", "===", "!=", "&&", "||", "," })[g.below(18)]});
                try g.expression(depth - 1);
                try g.put(")", .{});
            },
            6 => {
                try g.put("(", .{});
                try g.expression(depth - 1);
                try g.put("?", .{});
                try g.expression(depth - 1);
                try g.put(":", .{});
                try g.expression(depth - 1);
                try g.put(")", .{});
            },
            7 => {
                try g.put("Math.{s}(", .{([_][]const u8{ "abs", "floor", "max", "min", "imul", "trunc", "sign", "clz32", "fround" })[g.below(9)]});
                try g.expression(depth - 1);
                try g.put(",", .{});
                try g.expression(depth - 1);
                try g.put(")", .{});
            },
            8 => {
                try g.put("f{d}(", .{g.below(2)});
                try g.expression(depth - 1);
                try g.put(",", .{});
                try g.expression(depth - 1);
                try g.put(")", .{});
            },
            9 => {
                try g.put("{s}", .{([_][]const u8{ "(- ", "(~", "(!", "(+ ", "(typeof " })[g.below(5)]});
                try g.expression(depth - 1);
                try g.put(")", .{});
            },
            10 => {
                try g.put("v[(", .{});
                try g.expression(depth - 1);
                try g.put(")&{d}]", .{([_]u8{ 7, 15, 255 })[g.below(3)]});
            },
            else => {
                try g.put("String(", .{});
                try g.expression(depth - 1);
                try g.put(").{s}", .{([_][]const u8{ "length", "charCodeAt(0)", "indexOf('1')" })[g.below(3)]});
            },
        }
    }
    fn statement(g: *Generator, depth: u8) Allocator.Error!void {
        const simple = depth == 0;
        switch (g.below(if (simple) 9 else 15)) {
            0...4 => {
                try g.put("{s}{s}", .{ g.target(), ([_][]const u8{ "=", "=", "=", "+=", "-=", "|=" })[g.below(6)] });
                try g.expression(3);
                try g.put(";\n", .{});
            },
            5 => try g.put("{s}{s};\n", .{ g.target(), ([_][]const u8{ "++", "--" })[g.below(2)] }),
            6 => try g.put("{s}\n", .{([_][]const u8{
                "o={x:a,y:b};", "p=o;",        "o={y:a,x:b,z:c};",     "if(v.length<40)v.push(a);", "v.pop();",           "v=[b,a,1.5,c,0,0,0,0];",
                "v.length=8;",  "delete o.x;", "o.y={x:1};",           "p=Object.freeze({x:a});",   "v[a&15]=undefined;", "v=v.slice().reverse();",
                "[a,b]=[b,a];", "({x:c}=o);",  "t=new Int32Array(4);", "u.fill(b);",                "v.sort();",          "o.__proto__=p===o?null:{y:9};",
            })[g.below(18)]}),
            7 => {
                try g.put("if(", .{});
                try g.expression(2);
                try g.put("){s};\n", .{([_][]const u8{ "a=1", "b=\"s\"", "c=o", "d=v", "a=b" })[g.below(5)]});
            },
            8 => {
                try g.put("d=((x,y)=>{{let q=x;x=y;return ", .{});
                try g.expression(2);
                try g.put(";}})(a,b);\n", .{});
            },
            9, 10 => {
                try g.put("if(", .{});
                try g.expression(2);
                try g.put("){{\n", .{});
                try g.statement(depth - 1);
                try g.put("}}else{{\n", .{});
                try g.statement(depth - 1);
                try g.put("}}\n", .{});
            },
            11, 12 => if (g.loops < 2) {
                g.loops += 1;
                const id = g.loops;
                try g.put("for(let j{d}=0;j{d}<{d};j{d}++){{\n", .{ id, id, ([_]u32{ 3, 9, 40 })[g.below(3)], id });
                try g.statement(depth - 1);
                try g.statement(depth - 1);
                if (g.below(3) == 0) try g.put("if(a>{d})break;\n", .{g.below(9)});
                try g.put("}}\n", .{});
                g.loops -= 1;
            },
            13 => {
                try g.put("try{{\n", .{});
                try g.statement(depth - 1);
                try g.put("if(i%{d}===1)throw a;\n", .{g.below(7) + 2});
                try g.statement(depth - 1);
                try g.put("}}catch(e){{c=e;}}finally{{b=c;}}\n", .{});
            },
            else => {
                try g.put("switch(", .{});
                try g.expression(1);
                try g.put("){{case 0:a=1;break;case 1:b=2;case \"x\":c=3;break;default:d=i;}}\n", .{});
            },
        }
    }
};

fn generate(a: Allocator, r: std.Random) ![]const u8 {
    var g = Generator{ .a = a, .r = r };
    try g.put("let a=1,b=2.5,c=\"3\",d=0,i=0,o={{x:1,y:2}},p={{x:3}},v=[1,2,3,4,5,6,7,8],t=new Int32Array(4),u=new Float64Array(8);\n", .{});
    for (0..2) |n| {
        try g.put("function f{d}(x,y){{", .{n});
        if (n == 1) try g.put("if(y===1)return f0(y,x);", .{});
        try g.put("let z=x;{s};return z{s}y;}}\n", .{ ([_][]const u8{ "z+=y", "z=y?x:z", "o.x=z", "if(x>5)z=o.y", "z=v[x&7]" })[g.below(5)], ([_][]const u8{ "+", "-", "*", "|", "<" })[g.below(5)] });
    }
    try g.put("function main(n){{for(i=0;i<n;i++){{\n", .{});
    for (0..r.intRangeAtMost(usize, 2, 7)) |_| try g.statement(3);
    // Strings and nested values must not grow without bound.
    try g.put("if(typeof a===\"string\"&&a.length>99)a=1;if(typeof b===\"string\"&&b.length>99)b=2;if(typeof c===\"string\"&&c.length>99)c=3;if(typeof d===\"string\"&&d.length>99)d=4;\n", .{});
    try g.put("for(const w of [o,p,v])for(const k in w)if(typeof w[k]===\"string\"&&w[k].length>99)w[k]=0;\n}}}}\n", .{});
    try g.put(
        \\function show(x,n){{if(Object.is(x,-0))return "-0";if(typeof x==="function")return "fn";if(x===null||typeof x!=="object")return typeof x+":"+String(x);
        \\if(n===0)return "...";return "{{"+Object.keys(x).slice(0,50).map(k=>k+"="+show(x[k],n-1)).join()+"}}"}}
        \\const all=()=>[a,b,c,d,i,o,p,v,t,u].map(x=>show(x,2)).join(" ");
        \\for(const n of [3,50,{d},2]){{let e="";try{{main(n)}}catch(x){{e=x&&x.name||show(x,1)}}print(e,all())}}
    , .{([_]u32{ 200, 700 })[g.below(2)]});
    return g.out.items;
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.ExpectedRunner;
    var seconds: u32 = 60;
    var jobs: usize = @max(1, (std.Thread.getCpuCount() catch 2) / 2);
    var s = State{
        .io = init.io,
        .exe = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[1], a),
        .prober = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[2], a),
        .seed = @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(init.io).nanoseconds))),
        .deadline = 0,
        .only = null,
        .out = "fuzz-findings",
        .corpus = undefined,
    };
    for (args[3..]) |arg| {
        const at = std.mem.findScalar(u8, arg, '=') orelse return error.InvalidArgument;
        const v = arg[at + 1 ..];
        if (std.mem.eql(u8, arg[0..at], "--seconds")) seconds = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, arg[0..at], "--jobs")) jobs = try std.fmt.parseInt(u8, v, 10) else if (std.mem.eql(u8, arg[0..at], "--seed")) s.seed = try std.fmt.parseInt(u64, v, 10) else if (std.mem.eql(u8, arg[0..at], "--out")) s.out = v else if (std.mem.eql(u8, arg[0..at], "--kind")) s.only = std.meta.stringToEnum(Kind, v) orelse return error.InvalidArgument else return error.InvalidArgument;
    }
    var corpus: std.ArrayList([]const u8) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(init.io, "tests", .{ .iterate = true });
    defer dir.close(init.io);
    var it = dir.iterate();
    while (try it.next(init.io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".js"))
            try corpus.append(a, try dir.readFileAlloc(init.io, entry.name, a, .limited(1 << 20)));
    }
    s.corpus = corpus.items;
    std.debug.print("seed {d}, {d} jobs, {d} s\n", .{ s.seed, jobs, seconds });
    s.deadline = std.Io.Clock.awake.now(init.io).nanoseconds + @as(i96, seconds) * std.time.ns_per_s;
    const threads = try a.alloc(std.Thread, jobs);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, State.work, .{&s});
    for (threads) |t| t.join();
    for (std.enums.values(sandbox.Outcome)) |x| {
        const n = s.outcomes[@backingInt(x)].load(.monotonic);
        if (n != 0) std.debug.print("{t}={d} ", .{ x, n });
    }
    const findings = s.findings.load(.monotonic);
    std.debug.print("\n{d} inputs, {d} findings\n", .{ s.next.load(.monotonic), findings });
    return @intFromBool(findings != 0);
}
