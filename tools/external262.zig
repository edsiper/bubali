//! External shell adapters. Selection, metadata, strictness and async
//! completion are shared with the in-process Test262 runner.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const process = @import("child.zig");
const Result = process.Result;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn validInclude(path: Str) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eq(part, ".") or eq(part, "..") or std.mem.findAny(u8, part, "\\:") != null) return false;
    }
    return true;
}

pub fn contains(s: Str, item: Str) bool {
    var words = std.mem.tokenizeAny(u8, s, " ,\t\r\n");
    while (words.next()) |word| if (eq(std.mem.trim(u8, word, "'\""), item)) return true;
    return false;
}

pub fn completed(output: Str) bool {
    var count: usize = 0;
    var lines = std.mem.tokenizeAny(u8, output, "\r\n");
    while (lines.next()) |line| {
        if (eq(line, "Test262:AsyncTestComplete")) count += 1;
        if (std.mem.startsWith(u8, line, "Test262:AsyncTestFailure")) return false;
    }
    return count == 1;
}

pub const Failure = struct { category: enum { parse, runtime, crash, timeout, output, async, preflight }, detail: Str };
pub const Kind = enum { v8, rust };
pub const Options = struct {
    kind: Kind,
    exe: Str,
    root: Str,
    adapter: ?Str = null,
    proposals: bool = false,
    seconds: usize = 45,
};

const sentinel = "__test262_preflight_unresolvable__.js";
const first_import = "import \"./" ++ sentinel ++ "\";\n";

fn isException(kind: Kind, r: Result, expected: Str) bool {
    if (r.status != .exited or r.status.exited != 1 or expected.len == 0) return false;
    const message = if (kind == .rust) r.stderr else if (r.stdout.len > 0) r.stdout else r.stderr;
    const line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
    const prefix = if (kind == .rust) line else if (std.mem.find(u8, line, ": ")) |pos| line[pos + 2 ..] else line;
    const tag = prefix[0 .. std.mem.findScalar(u8, prefix, ':') orelse prefix.len];
    return eq(tag, expected);
}

fn crashed(r: Result) bool {
    return r.status != .exited or r.status.exited == 101;
}

const flags = [_]struct { Str, Str }{
    .{ "ShadowRealm", "--harmony-shadow-realm" },
    .{ "decorators", "--js-decorators" },
    .{ "source-phase-imports", "--js-source-phase-imports" },
    .{ "immutable-arraybuffer", "--js-immutable-arraybuffer" },
    .{ "import-defer", "--js-defer-import-eval" },
    .{ "import-bytes", "--js-import-bytes" },
    .{ "iterator-chunking", "--js-iterator-chunking" },
    .{ "await-dictionary", "--js-await-dictionary" },
};

// d8 prints an experimental-features warning on stderr when proposal
// flags are active. Its script exceptions are reported on stdout.
fn messageFor(r: Result) Str {
    if (std.mem.startsWith(u8, r.stderr, "V8 is running with experimental features enabled.") and r.stdout.len != 0)
        return std.mem.trim(u8, r.stdout, " \r\n\t");
    return r.diagnostic();
}

const Command = struct {
    a: Allocator,
    o: Options,
    io: Io,
    argv: std.ArrayList(Str) = .empty,

    fn add(c: *Command, str: Str) !void {
        try c.argv.append(c.a, str);
    }
    fn harness(c: *Command, name: Str) !void {
        if (!validInclude(name)) return error.InvalidInclude;
        try c.add(try std.fs.path.join(c.a, &.{ c.o.root, "harness", name }));
    }
    fn native(c: *Command, name: Str) !void {
        try c.add(try std.fs.path.join(c.a, &.{ c.o.adapter.?, name }));
    }
    fn includes(c: *Command, t: anytype) !void {
        if (contains(t.flags, "raw")) return;
        try c.harness("sta.js");
        try c.harness("assert.js");
        if (c.o.kind == .v8) {
            try c.native("harness-adapt.js");
            if (std.mem.startsWith(u8, t.file, "built-ins/Atomics/") or std.mem.find(u8, t.source, "$262.agent") != null) try c.native("harness-agent.js");
            if (contains(t.features, "IsHTMLDDA")) try c.native("harness-ishtmldda.js");
            if (c.o.proposals and contains(t.features, "source-phase-imports")) try c.native("harness-abstractmodulesource.js");
        }
        if (contains(t.flags, "async")) try c.harness("doneprintHandle.js");
        var paths = std.mem.tokenizeAny(u8, t.includes, ", \t\r\n");
        while (paths.next()) |item| {
            if (eq(item, "-")) continue;
            const name = std.mem.trim(u8, item, "'\"");
            if (c.o.kind == .v8 and eq(name, "detachArrayBuffer.js")) try c.native(name) else try c.harness(name);
        }
    }
    fn exec(c: *Command, source: ?Str) !Result {
        return try process.run(c.a, c.io, c.argv.items, source, c.o.seconds);
    }
    fn failure(c: *Command, r: Result, category: @FieldType(Failure, "category"), fallback: Str) !Failure {
        if (crashed(r)) return .{ .category = .crash, .detail = try std.fmt.allocPrint(c.a, "{f} {s}", .{ r.status, r.diagnostic() }) };
        return .{ .category = category, .detail = if (messageFor(r).len == 0) fallback else messageFor(r) };
    }

    fn check(c: *Command, t: anytype) !?Failure {
        const module = contains(t.flags, "module");
        const early = eq(t.phase, "parse") or eq(t.phase, "early");
        const negative = t.expected.len > 0;
        const may_block = !contains(t.flags, "CanBlockIsFalse");
        const path = try std.fs.path.join(c.a, &.{ c.o.root, "test", t.file });
        try c.add(c.o.exe);
        var input: ?Str = null;
        switch (c.o.kind) {
            .rust => {
                input = if (t.strict) try std.mem.concat(c.a, u8, &.{ "\"use strict\";\n", t.source }) else t.source;
                try c.add("--test262");
                if (negative and !early) {
                    const len = c.argv.items.len;
                    try c.add(if (module and eq(t.phase, "runtime")) "--link" else "--check");
                    try c.add("--filename");
                    try c.add(path);
                    if (module) try c.add("-m");
                    try c.add("-");
                    const r = try c.exec(input);
                    if (!r.status.success()) return try c.failure(r, .preflight, "failed before expected phase");
                    c.argv.shrinkRetainingCapacity(len);
                }
                if (early) try c.add("--check");
                if (may_block) try c.add("--can-block");
                if (eq(t.phase, "resolution")) try c.add("--link");
                if (!early) try c.includes(t);
                try c.add("--filename");
                try c.add(path);
                if (module) try c.add("-m");
                try c.add("-");
            },
            .v8 => {
                try c.add("--no-arguments");
                try c.add("--ignore-unhandled-promises");
                try c.add("--expose-gc-as=v8GC");
                if (t.strict) try c.add("--use-strict");
                if (!may_block) try c.add("--no-can-block");
                if (c.o.proposals) for (flags) |flag| {
                    if (contains(t.features, flag[0])) try c.add(flag[1]);
                };
                if (negative) {
                    const len = c.argv.items.len;
                    if (module) {
                        // d8 --parse-only still evaluates modules. Put a
                        // guaranteed missing dependency ahead of all imports.
                        // Seeing its resolution error proves parsing succeeded.
                        try c.add("--module");
                        try c.add("/proc/self/fd/0");
                        const src = try std.mem.concat(c.a, u8, &.{ first_import, t.source });
                        const r = try c.exec(src);
                        if (early) {
                            if (isException(.v8, r, t.expected)) return null;
                            return try c.failure(r, .parse, "expected parse error");
                        }
                        if (crashed(r) or r.status.success() or std.mem.find(u8, messageFor(r), "Error reading module from /proc/self/fd/" ++ sentinel) == null)
                            return try c.failure(r, .preflight, "module parse preflight failed");
                    } else {
                        try c.add("--parse-only");
                        try c.add(path);
                        const r = try c.exec(null);
                        if (crashed(r) or (early == r.status.success())) return try c.failure(r, if (early) .parse else .preflight, if (early) "expected parse error" else "parse failed");
                        // d8 --parse-only does not report the error class.
                        // Re-run to require a matching uncaught exception.
                    }
                    c.argv.shrinkRetainingCapacity(len);
                }
                if (!early) {
                    if (contains(t.includes, "detachArrayBuffer.js") or contains(t.features, "IsHTMLDDA") or
                        (c.o.proposals and contains(t.features, "source-phase-imports"))) try c.add("--allow-natives-syntax");
                    try c.includes(t);
                }
                if (module) try c.add("--module");
                try c.add(path);
            },
        }
        const result = try c.exec(input);
        if (negative) {
            if (isException(c.o.kind, result, t.expected) and std.mem.find(u8, result.stderr, "is not supported yet") == null) return null;
            return try c.failure(result, if (early) .parse else .runtime, "expected exception");
        }
        if (!result.status.success()) return try c.failure(result, .runtime, "nonzero exit");
        if (contains(t.flags, "async") and !completed(result.stdout))
            return try c.failure(result, .async, "missing or duplicate completion");
        return null;
    }
};

pub fn run(a: Allocator, io: Io, o: Options, t: anytype) !?Failure {
    var c = Command{ .a = a, .io = io, .o = o };
    return c.check(t) catch |e| switch (e) {
        error.Timeout => .{ .category = .timeout, .detail = "process deadline reached" },
        error.OutputTooLong => .{ .category = .output, .detail = "output limit exceeded" },
        else => return e,
    };
}

test "async completion is a single successful line" {
    try std.testing.expect(completed("other\nTest262:AsyncTestComplete\r\n"));
    try std.testing.expect(!completed("Test262:AsyncTestComplete twice"));
    try std.testing.expect(!completed("Test262:AsyncTestComplete\nTest262:AsyncTestComplete\n"));
    try std.testing.expect(!completed("Test262:AsyncTestComplete\nTest262:AsyncTestFailure: Error"));
}
test "negative tests require the expected error and clean error exit" {
    var r = Result{ .status = .{ .exited = 1 }, .elapsed = 0, .usage = .{}, .stdout = "/a.js:21: SyntaxError: illegal return statement\n", .stderr = "ReferenceError: missing" };
    try std.testing.expect(isException(.v8, r, "SyntaxError"));
    try std.testing.expect(isException(.rust, r, "ReferenceError"));
    try std.testing.expect(!isException(.v8, r, "ReferenceError"));
    r.status = .{ .exited = 101 };
    try std.testing.expect(!isException(.rust, r, "ReferenceError"));
}
