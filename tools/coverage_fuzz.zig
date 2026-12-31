//! Targets for Zig's coverage-guided fuzzer. Each also runs a few inputs as
//! an ordinary test. See docs/testing.md.
const std = @import("std");
const bubali = @import("bubali");
const Smith = std.testing.Smith;

// Whole tokens get past the lexer far more often than single bytes do.
const tokens = [_][]const u8{
    "a",                      "b",          "c",                 "f",               "o",               "x",       "0",         "1",          "-1",            "0.5",          "1e21",     "2147483648",
    "7n",                     "'s'",        "`t${",              "}`",              "/a*(b)?/g",       "null",    "undefined", "NaN",        "true",          "this",         "super",    "new ",
    "=",                      "==",         "===",               "+",               "-",               "*",       "/",         "%",          "**",            "++",           "--",       "+=",
    "&&",                     "||",         "??",                "??=",             "?.",              "?",       ":",         ",",          ";",             ".",            "...",      "=>",
    "<",                      ">",          ">>>",               "&",               "|",               "^",       "~",         "!",          "(",             ")",            "[",        "]",
    "{",                      "}",          "\n",                "let ",            "const ",          "var ",    "function ", "function*",  "async ",        "await ",       "yield ",   "return ",
    "if(",                    "else ",      "for(",              "while(",          "do ",             " of ",    " in ",      "break ",     "continue ",     "l:",           "try{",     "}catch(e){",
    "}finally{",              "throw ",     "switch(",           "case ",           "default:",        "class ",  " extends ", "static ",    "get ",          "set ",         "#p",       "constructor",
    "typeof ",                "delete ",    "void ",             " instanceof ",    "arguments",       "eval",    ".length",   ".push(",     ".map(",         ".slice(",      ".sort(",   ".splice(",
    ".next()",                ".then(",     "[Symbol.iterator]", "Object.",         "defineProperty(", "freeze(", "keys(",     "create(",    "Array(",        "Array.from(",  "Map(",     "Set(",
    "Proxy(",                 "Reflect.",   "JSON.parse(",       "JSON.stringify(", "String(",         "Number(", "Math.max(", "Int8Array(", "Float64Array(", "ArrayBuffer(", "RegExp(",  "Promise.",
    "for(let i=0;i<40;i++){", ".__proto__", ".prototype",        ".call(",          ".apply(",         ".bind(",  ".replace(", ".split(",    "BigInt(",       "Symbol()",     "WeakRef(", "print(",
};

fn source(smith: *Smith, buf: []u8) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    while (!smith.eosWeightedSimple(60, 1)) {
        if (smith.boolWeighted(40, 1)) {
            var raw: [8]u8 = undefined;
            w.writeAll(raw[0..smith.slice(&raw)]) catch break;
        } else w.writeAll(tokens[smith.index(tokens.len)]) catch break;
    }
    return w.buffered();
}

/// The text of the result, or of the exception. Null if a limit was reached.
fn run(a: std.mem.Allocator, options: bubali.Options, text: []const u8) !?[]const u8 {
    var vm = try bubali.Engine.init(a, options);
    defer vm.deinit();
    const value = vm.eval(text, "fuzz.js") catch |err| return switch (err) {
        error.Exception, error.SyntaxError => try a.dupe(u8, "exception"),
        else => null,
    };
    return vm.valueText(a, value) catch null;
}

fn engine(_: void, smith: *Smith) !void {
    var buf: [2048]u8 = undefined;
    const text = source(smith, &buf);
    // The checking allocator records a stack trace for every block.
    const a = if (@import("builtin").fuzz) std.heap.smp_allocator else std.testing.allocator;
    var options = bubali.Options.untrusted;
    options.permissions.eval = true;
    options.max_heap_bytes = 8 << 20;
    options.fuel = 20_000;
    const expected = try run(a, options, text);
    defer if (expected) |s| a.free(s);
    if (!bubali.jit_supported) return;
    options.jit = .optimized;
    options.fuel = 200_000;
    const actual = try run(a, options, text);
    defer if (actual) |s| a.free(s);
    if (expected != null and actual != null) try std.testing.expectEqualStrings(expected.?, actual.?);
}

test "scripts made of tokens" {
    try std.testing.fuzz({}, engine, .{});
}
