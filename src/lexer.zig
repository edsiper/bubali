const std = @import("std");
const unicode = @import("unicode.zig");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;
const Meter = @import("limits.zig").Meter;
pub const Error = error{ SyntaxError, OutOfMemory, ExecutionLimit };
/// Non-standard shell behavior must be explicitly requested by a host.
pub const Dialect = struct {
    d8: bool = false,
    native_syntax: bool = false,
    coverage: enum { off, precise, block } = .off,
    source_phase_imports: bool = false,
    linear_regexp: bool = false,
    linear_captures: bool = false,
    immutable_arraybuffer: bool = false,
    /// Emit the bytecode of nested functions when they first run.
    lazy: bool = true,

    /// Shell diagnostics inspect the code of functions that never ran.
    pub fn deferred(d: Dialect) bool {
        return d.lazy and !d.d8 and !d.native_syntax and d.coverage == .off;
    }
};
pub const Loc = struct { line: u32 = 1, column: u32 = 1, offset: u32 = 0 };
pub const Diagnostic = struct {
    loc: Loc = .{},
    message: []const u8 = "",
    source_url: []const u8 = "",

    exhausted: bool = false,
    /// Charged by the lexer and the compiler. Not part of the message.
    meter: ?Meter = null,

    pub fn exhaustedStack(self: *Diagnostic, loc: Loc) Error {
        self.* = .{ .loc = loc, .message = "Maximum call stack size exceeded", .exhausted = true, .meter = self.meter };
        return error.SyntaxError;
    }

    pub fn fail(self: *Diagnostic, loc: Loc, message: []const u8) Error {
        self.* = .{ .loc = loc, .message = message, .meter = self.meter };
        return error.SyntaxError;
    }
};
pub const Tag = enum { eof, id, number, bigint, string, template, template_head, punct };
pub const Token = struct {
    tag: Tag,
    value: []const u8,
    loc: Loc,
    newline: bool,
    escaped: bool = false,
    flags: packed struct { legacy: bool = false, invalid_escape: bool = false } = .{},

    pub inline fn is(self: Token, s: []const u8) bool {
        return self.value.len == s.len and (self.tag == .id or self.tag == .punct) and std.mem.eql(u8, self.value, s);
    }
};

pub const Lexer = struct {
    a: Allocator,
    src: []const u8,
    diag: *Diagnostic,
    dialect: Dialect = .{},
    i: usize = 0,
    line: u32 = 1,
    line_start: usize = 0,
    module: bool = false,
    unpaid: usize = 0,

    fn here(self: *const Lexer) Loc {
        return .{ .line = self.line, .column = @intCast(1 + self.i - self.line_start), .offset = @intCast(self.i) };
    }

    fn fail(self: *Lexer, msg: []const u8) Error {
        return self.diag.fail(self.here(), msg);
    }

    fn at(self: *const Lexer, n: usize) u8 {
        return if (self.i + n < self.src.len) self.src[self.i + n] else 0;
    }

    fn point(self: *const Lexer) u21 {
        const c = self.at(0);
        if (c < 128) return c;
        var i = self.i;
        return text.read(self.src, &i);
    }

    fn advance(self: *Lexer) u21 {
        const cp = text.read(self.src, &self.i);
        if (text.isLine(cp)) {
            if (cp == '\r' and self.at(0) == '\n') self.i += 1;
            self.line += 1;
            self.line_start = self.i;
        }
        return cp;
    }

    fn skip(self: *Lexer) !void {
        const first = self.i == 0;
        const previous = self.line;
        while (self.i < self.src.len) {
            // Most tokens are adjacent or separated by ASCII spaces.
            // Only comment prefixes and other whitespace need a closer look.
            switch (self.src[self.i]) {
                ' ', '\t', 11, 12 => {
                    self.i += 1;
                    while (self.src.len - self.i >= 16) {
                        const V16 = @Vector(16, u8);
                        const v: V16 = self.src[self.i..][0..16].*;
                        const sp: u16 = @bitCast(v == @as(V16, @splat(' ')));
                        const tb: u16 = @bitCast(v == @as(V16, @splat('\t')));
                        const other: u16 = ~(sp | tb);
                        if (other != 0) {
                            self.i += if (@import("builtin").cpu.arch.endian() == .little) @ctz(other) else @clz(other);
                            break;
                        }
                        self.i += 16;
                    }
                    continue;
                },
                '\r', '\n', '/', '<', '-', '#', 128...255 => {},
                else => break,
            }
            if (text.isSpace(self.point())) {
                _ = self.advance();
            } else if ((self.at(0) == '/' and self.at(1) == '/') or
                (self.i == 0 and self.at(0) == '#' and self.at(1) == '!') or
                (!self.module and (std.mem.startsWith(u8, self.src[self.i..], "<!--") or
                    ((first or previous != self.line) and std.mem.startsWith(u8, self.src[self.i..], "-->")))))
            {
                const start = self.i;
                while (self.src.len - self.i >= 16) {
                    const V16 = @Vector(16, u8);
                    const v: V16 = self.src[self.i..][0..16].*;
                    const mask: u16 = @as(u16, @bitCast(v == @as(V16, @splat('\r')))) |
                        @as(u16, @bitCast(v == @as(V16, @splat('\n')))) |
                        @as(u16, @bitCast(v >= @as(V16, @splat(128))));
                    if (mask != 0) {
                        self.i += if (@import("builtin").cpu.arch.endian() == .little) @ctz(mask) else @clz(mask);
                        break;
                    }
                    self.i += 16;
                }
                while (self.i < self.src.len and !text.isLine(self.point())) _ = self.advance();
                const comment = self.src[start..self.i];
                if (comment.len > 3 and self.src[start] == '/' and (comment[2] == '#' or comment[2] == '@') and std.ascii.isWhitespace(comment[3])) {
                    const body = std.mem.trim(u8, comment[3..], " \t");
                    const prefix = "sourceURL=";
                    if (std.mem.startsWith(u8, body, prefix)) {
                        const url = std.mem.trim(u8, body[prefix.len..], " \t");
                        if (std.mem.findAny(u8, url, " \t\"'") == null) self.diag.source_url = url;
                    }
                }
            } else if (self.at(0) == '/' and self.at(1) == '*') {
                self.i += 2;
                while (self.i < self.src.len and !(self.at(0) == '*' and self.at(1) == '/')) {
                    while (self.src.len - self.i >= 16) {
                        const V16 = @Vector(16, u8);
                        const v: V16 = self.src[self.i..][0..16].*;
                        const mask: u16 = @as(u16, @bitCast(v == @as(V16, @splat('*')))) |
                            @as(u16, @bitCast(v == @as(V16, @splat('\r')))) |
                            @as(u16, @bitCast(v == @as(V16, @splat('\n')))) |
                            @as(u16, @bitCast(v >= @as(V16, @splat(128))));
                        if (mask != 0) {
                            self.i += if (@import("builtin").cpu.arch.endian() == .little) @ctz(mask) else @clz(mask);
                            break;
                        }
                        self.i += 16;
                    }
                    if (self.i >= self.src.len or (self.at(0) == '*' and self.at(1) == '/')) break;
                    _ = self.advance();
                }
                if (self.i == self.src.len) return self.fail("Unterminated block comment");
                self.i += 2;
            } else break;
        }
    }

    fn hex(self: *Lexer, n: usize) !u21 {
        var cp: u21 = 0;
        for (0..n) |_| {
            const d = text.digit(self.at(0));
            if (d >= 16) return self.fail("Invalid hexadecimal escape");
            cp = cp * 16 + d;
            self.i += 1;
        }
        return cp;
    }

    fn unicodeEscape(self: *Lexer) !u21 {
        if (self.at(0) != '{') return self.hex(4);
        self.i += 1;
        const start = self.i;
        var cp: u21 = 0;
        while (text.digit(self.at(0)) < 16) {
            if (cp > 0x10fff) return self.fail("Unicode escape out of range");
            cp = cp * 16 + text.digit(self.at(0));
            self.i += 1;
        }
        if (self.at(0) != '}' or start == self.i) return self.fail("Invalid Unicode escape");
        self.i += 1;
        return cp;
    }

    pub fn idStart(c: u21) bool {
        return if (c > 127) unicode.has(c, .ID_Start) else c == '$' or c == '_' or std.ascii.isAlphabetic(@intCast(c));
    }

    pub fn idContinue(c: u21) bool {
        return if (c > 127) unicode.has(c, .ID_Continue) or c == 0x200c or c == 0x200d else idStart(c) or (c >= '0' and c <= '9');
    }

    fn identifier(self: *Lexer, t: *Token) !void {
        // Like punctuation, an unescaped ASCII name can refer to the
        // source kept by the compilation unit. An escape or non-ASCII
        // byte requires the normal validation and UTF-16 encoding path.
        const ascii = comptime blk: {
            var table: [256]bool = @splat(false);
            for (0..128) |i| table[i] = idContinue(i);
            break :blk table;
        };
        var end = self.i;
        while (end < self.src.len and ascii[self.src[end]]) : (end += 1) {}
        if (end < self.src.len and (self.src[end] >= 128 or self.src[end] == '\\'))
            return self.decodeIdentifier(t);
        t.tag = .id;
        t.value = self.src[self.i..end];
        self.i = end;
    }

    fn decodeIdentifier(self: *Lexer, t: *Token) !void {
        var s: text.Bytes = .empty;
        while (self.i < self.src.len) {
            const start = self.i;
            const cp = if (self.at(0) == '\\') blk: {
                t.escaped = true;
                if (self.at(1) != 'u') return self.fail("Invalid identifier escape");
                self.i += 2;
                const cp = try self.unicodeEscape();
                if (!(if (start == t.loc.offset) idStart(cp) else idContinue(cp))) return self.fail("Invalid identifier");
                break :blk cp;
            } else if (idContinue(self.point())) self.advance() else break;
            try text.append(&s, self.a, cp);
        }
        t.tag = .id;
        t.value = s.items;
    }

    fn digits(self: *Lexer, radix: u8, separators: bool) !bool {
        const start = self.i;
        while (text.digit(self.at(0)) < radix) {
            self.i += 1;
            if (self.at(0) == '_') {
                if (!separators or text.digit(self.at(1)) >= radix) return self.fail("Invalid numeric separator");
                self.i += 1;
            }
        }
        return self.i > start;
    }

    fn numeric(self: *Lexer, t: *Token) !void {
        const radix = text.radixOf(self.src[self.i..]);
        var integer = true;
        if (radix != 10) {
            self.i += 2;
            if (!try self.digits(radix, true)) return self.fail("Expected digit after numeric prefix");
        } else {
            const leading_zero = self.at(0) == '0';
            t.flags.legacy = leading_zero and std.ascii.isDigit(self.at(1));
            _ = try self.digits(10, !leading_zero);
            // A legacy octal integer ends at the last octal digit. A dot
            // can begin a member expression here. The non-octal forms
            // containing 8 or 9 may instead take a fraction or exponent.
            const octal = t.flags.legacy and std.mem.indexOfNone(u8, self.src[t.loc.offset..self.i], "01234567") == null;
            if (!octal and self.at(0) == '.') {
                integer = false;
                self.i += 1;
                _ = try self.digits(10, true);
            }
            if (!octal and (self.at(0) == 'e' or self.at(0) == 'E')) {
                integer = false;
                self.i += 1;
                if (self.at(0) == '+' or self.at(0) == '-') self.i += 1;
                if (!try self.digits(10, true)) return self.fail("Invalid exponent");
            }
        }
        const raw = self.src[t.loc.offset..self.i];
        if (self.at(0) == 'n' and integer and !t.flags.legacy) {
            t.tag = .bigint;
            self.i += 1;
        } else t.tag = .number;
        if (idContinue(self.point()) or self.at(0) == '\\') return self.fail("Invalid or unexpected token");
        t.value = raw;
        if (std.mem.indexOfScalar(u8, raw, '_') != null) {
            var s: text.Bytes = .empty;
            for (raw) |c| if (c != '_') {
                try s.append(self.a, c);
            };
            t.value = s.items;
        }
        if (t.flags.legacy and std.mem.indexOfNone(u8, raw, "01234567") == null)
            t.value = try std.mem.concat(self.a, u8, &.{ "0o", raw });
    }

    fn string(self: *Lexer, t: *Token, delimiter: u8) !void {
        const template = delimiter == '`';
        t.tag = if (template) .template else .string;
        // Plain ASCII is already in the internal encoding. As with an
        // identifier, borrow the source until an escape, a line break or
        // a non-ASCII character requires decoding into a separate buffer.
        const start = self.i;
        while (self.src.len - self.i >= 16) {
            const V16 = @Vector(16, u8);
            const v: V16 = self.src[self.i..][0..16].*;
            var mask: u16 = @as(u16, @bitCast(v == @as(V16, @splat(delimiter)))) |
                @as(u16, @bitCast(v == @as(V16, @splat('\\')))) |
                @as(u16, @bitCast(v == @as(V16, @splat('\r')))) |
                @as(u16, @bitCast(v == @as(V16, @splat('\n')))) |
                @as(u16, @bitCast(v >= @as(V16, @splat(128))));
            if (template) mask |= @as(u16, @bitCast(v == @as(V16, @splat('$'))));
            if (mask != 0) {
                self.i += if (@import("builtin").cpu.arch.endian() == .little) @ctz(mask) else @clz(mask);
                break;
            }
            self.i += 16;
        }
        while (self.i < self.src.len) : (self.i += 1) {
            const c = self.src[self.i];
            if (c == delimiter) {
                t.value = self.src[start..self.i];
                self.i += 1;
                return;
            }
            if (template and c == '$' and self.at(1) == '{') {
                t.tag = .template_head;
                t.value = self.src[start..self.i];
                self.i += 2;
                return;
            }
            if (c == '\\' or c == '\r' or c == '\n' or c >= 128) break;
        }
        var s: text.Bytes = .empty;
        try s.appendSlice(self.a, self.src[start..self.i]);
        while (self.i < self.src.len) {
            const c = self.advance();
            if (c == delimiter) {
                t.value = s.items;
                return;
            }
            if (template and c == '$' and self.at(0) == '{') {
                self.i += 1;
                t.tag = .template_head;
                t.value = s.items;
                return;
            }
            if (c != '\\') {
                if (!template and (c == '\r' or c == '\n')) return self.fail(if (self.dialect.d8) "Invalid or unexpected token" else "Line break in string literal");
                try text.append(&s, self.a, if (c == '\r') '\n' else c);
                continue;
            }
            t.escaped = true;
            if (self.i >= self.src.len) break;
            const escaped = self.advance();
            if (text.isLine(escaped)) continue;
            const cp: u21 = switch (escaped) {
                'n' => '\n',
                'r' => '\r',
                'f' => 12,
                'v' => 11,
                't' => '\t',
                'b' => 8,
                'x', 'u' => blk: {
                    const saved = self.diag.*;
                    break :blk (if (escaped == 'x') self.hex(2) else self.unicodeEscape()) catch |err| {
                        if (!template) return err;
                        self.diag.* = saved;
                        t.flags.invalid_escape = true;
                        continue;
                    };
                },
                '0'...'9' => blk: {
                    if (escaped == '0' and !std.ascii.isDigit(self.at(0))) break :blk 0;
                    if (template) {
                        t.flags.invalid_escape = true;
                        continue;
                    }
                    t.flags.legacy = true;
                    if (escaped > '7') break :blk escaped;
                    var val = escaped - '0';
                    for (0..2) |_| {
                        if (val >= 32 or text.digit(self.at(0)) >= 8) break;
                        val = val * 8 + text.digit(self.at(0));
                        self.i += 1;
                    }
                    break :blk val;
                },
                else => escaped,
            };
            try text.append(&s, self.a, cp);
        }
        return self.fail("Unterminated string literal");
    }

    pub fn resumeTemplate(self: *Lexer) Error!Token {
        var t: Token = .{ .tag = .template, .value = "", .loc = self.here(), .newline = false };
        try self.string(&t, '`');
        return t;
    }

    pub fn regexp(self: *Lexer, start: usize) Error!struct { pattern: []const u8, flags: []const u8 } {
        self.i = start + 1;
        var inside_class = false;
        while (self.i < self.src.len) {
            const c = self.advance();
            if (text.isLine(c)) break;
            if (c == '\\') {
                if (self.i == self.src.len or text.isLine(self.advance())) break;
            } else if (c == '[') {
                inside_class = true;
            } else if (c == ']') {
                inside_class = false;
            } else if (c == '/' and !inside_class) {
                const end = self.i;
                while (idContinue(self.point())) {
                    const f = self.at(0);
                    if (std.mem.indexOfScalar(u8, if (self.dialect.linear_regexp) "dgilmsuvy" else "dgimsuvy", f) == null or std.mem.indexOfScalar(u8, self.src[end..self.i], f) != null)
                        return self.fail("Invalid regular expression flags");
                    self.i += 1;
                }
                return .{ .pattern = try text.fromUtf8(self.a, self.src[start + 1 .. end - 1]), .flags = self.src[end..self.i] };
            }
        }
        return self.fail("Unterminated regular expression");
    }

    pub fn next(self: *Lexer) Error!Token {
        var t: Token = undefined;
        try self.nextInto(&t);
        return t;
    }

    /// Scan directly into parser storage. The token starts at loc.offset
    /// and the cursor names the first byte beyond it on success.
    pub fn nextInto(self: *Lexer, t: *Token) Error!void {
        // Source positions and token boundaries use the same byte offsets.
        if (self.src.len >= std.math.maxInt(u32)) return self.diag.fail(.{}, "Source too long");
        const start = self.i;
        try self.scan(t);
        if (self.diag.meter) |m| {
            // Tokens also stand for the syntax tree built from them.
            self.unpaid += 32 + (self.i - start);
            if (self.unpaid >= 4096) {
                try m.work(self.unpaid);
                self.unpaid = 0;
            }
        }
    }

    fn scan(self: *Lexer, t: *Token) Error!void {
        const line = self.line;
        try self.skip();
        t.* = .{ .tag = .eof, .value = "", .loc = self.here(), .newline = self.line != line };
        if (self.i == self.src.len) return;
        const c = self.at(0);
        if (idStart(self.point()) or c == '\\') {
            try self.identifier(t);
        } else if (std.ascii.isDigit(c) or (c == '.' and std.ascii.isDigit(self.at(1)))) {
            try self.numeric(t);
        } else if (c == '\'' or c == '"' or c == '`') {
            self.i += 1;
            try self.string(t, c);
        } else {
            t.tag = .punct;
            if (std.mem.indexOfScalar(u8, "(){}[];,:.?~!+-*/%&|^<>=#@", c) == null) return self.fail("Unexpected character");
            t.value = self.src[self.i .. self.i + 1];
            const operators = [_][]const u8{
                ">>>=", "===", "!==", "**=", "&&=", "||=", "??=", ">>>", "<<=", ">>=", "...",
                "=>",   "==",  "!=",  "<=",  ">=",  "++",  "--",  "**",  "&&",  "||",  "??",
                "?.",   "<<",  ">>",  "+=",  "-=",  "*=",  "/=",  "%=",  "&=",  "|=",  "^=",
            };
            match: {
                inline for (operators) |op| {
                    if (c == op[0] and std.mem.startsWith(u8, self.src[self.i..], op)) {
                        if (comptime text.eq(op, "?.")) {
                            if (std.ascii.isDigit(self.at(2))) break :match;
                        }
                        t.value = op;
                        break :match;
                    }
                }
            }
            self.i += t.value.len;
        }
    }
};

test "operators use the longest valid prefix even at the end of the source" {
    var d: Diagnostic = .{};
    for ([_][]const u8{
        ">>>=", "===", "!==", "**=", "&&=", "||=", "??=", ">>>", "<<=", ">>=", "...",
        "=>",   "==",  "!=",  "<=",  ">=",  "++",  "--",  "**",  "&&",  "||",  "??",
        "?.",   "<<",  ">>",  "+=",  "-=",  "*=",  "/=",  "%=",  "&=",  "|=",  "^=",
    }) |op| {
        var lexer = Lexer{ .src = op, .a = std.testing.allocator, .diag = &d };
        try std.testing.expect((try lexer.next()).is(op));
        try std.testing.expectEqual(.eof, (try lexer.next()).tag);
    }
    var lexer = Lexer{ .src = "a?.5:b?.c", .a = std.testing.allocator, .diag = &d };
    try std.testing.expect((try lexer.next()).is("a"));
    try std.testing.expect((try lexer.next()).is("?"));
    try std.testing.expectEqualStrings(".5", (try lexer.next()).value);
    try std.testing.expect((try lexer.next()).is(":"));
    try std.testing.expect((try lexer.next()).is("b"));
    try std.testing.expect((try lexer.next()).is("?."));
}

test "plain quoted strings and template fragments borrow source up to the first escape" {
    var d: Diagnostic = .{};
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const input = "'hello' `x$" ++ "{y}z`";
    var l = Lexer{ .src = input, .a = fail.allocator(), .diag = &d };
    const first = try l.next();
    try std.testing.expect(first.value.ptr == input.ptr + 1);
    try std.testing.expectEqualStrings("hello", first.value);
    const head = try l.next();
    try std.testing.expectEqual(.template_head, head.tag);
    try std.testing.expectEqualStrings("x", head.value);
    try std.testing.expect((try l.next()).is("y"));
    try std.testing.expect((try l.next()).is("}"));
    const tail = try l.resumeTemplate();
    try std.testing.expectEqualStrings("z", tail.value);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    l = .{ .src = "'abc\\tdef' `a\r\nb` 'prefixé'", .a = arena.allocator(), .diag = &d };
    try std.testing.expectEqualStrings("abc\tdef", (try l.next()).value);
    try std.testing.expectEqualStrings("a\nb", (try l.next()).value);
    const last = try l.next();
    try std.testing.expectEqual(2, last.loc.line);
    try std.testing.expectEqualStrings("prefixé", last.value);
}

test "line terminators, formats, escapes and maximal munch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{};
    var l = Lexer{ .src = "/*a\nb*/ \\u{61} >>>= 0xF_F + 1.2e-4 + 'a\\u{1F600}'", .a = arena.allocator(), .diag = &d };
    const name = try l.next();
    try std.testing.expect(name.newline);
    try std.testing.expect(name.is("a"));
    try std.testing.expect((try l.next()).is(">>>="));
    try std.testing.expectEqualStrings("0xFF", (try l.next()).value);
    _ = try l.next();
    try std.testing.expectEqualStrings("1.2e-4", (try l.next()).value);
    _ = try l.next();
    try std.testing.expectEqual(3, text.len((try l.next()).value));
}

test "ASCII identifiers borrow source while escapes and Unicode still use the decoder" {
    var fail = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var d: Diagnostic = .{};
    var l = Lexer{ .src = "a_$59 +\r\n  $obj.name", .a = fail.allocator(), .diag = &d };
    const first = try l.next();
    try std.testing.expect(first.is("a_$59") and first.value.ptr == l.src.ptr);
    try std.testing.expect((try l.next()).is("+"));
    const obj = try l.next();
    try std.testing.expect(obj.is("$obj") and obj.newline and obj.loc.line == 2 and obj.loc.column == 3);
    try std.testing.expect((try l.next()).is("."));
    const field = try l.next();
    try std.testing.expect(field.is("name") and l.i == l.src.len);
    try std.testing.expect((try l.next()).tag == .eof);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    l = .{ .src = "alpha\\u0062 cλ d\u{10400}\u{2028}end x\\u0020", .a = arena.allocator(), .diag = &d };
    const escaped = try l.next();
    try std.testing.expect(escaped.escaped and escaped.is("alphab"));
    try std.testing.expect((try l.next()).is("cλ"));
    try std.testing.expectEqual(3, text.len((try l.next()).value));
    const last = try l.next();
    try std.testing.expect(last.is("end") and last.newline and last.loc.column == 1);
    try std.testing.expectError(error.SyntaxError, l.next());
}

test "token offsets stay byte accurate across whitespace, comments and long lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var d: Diagnostic = .{};
    const prefix = "#!shell\r\n<!--hidden\n\t-->comment\r/*x*/\x0b\x0c\u{a0}";
    const padding: [65536]u8 = @splat(' ');
    const input = prefix ++ padding ++ "aπ\u{2028}=>\t'in'";
    var l = Lexer{ .src = input, .a = arena.allocator(), .diag = &d };
    const name = try l.next();
    try std.testing.expect(name.is("aπ") and name.newline);
    try std.testing.expectEqual(prefix.len + padding.len, name.loc.offset);
    const name_end = l.i;
    try std.testing.expectEqual(name.loc.offset + "aπ".len, name_end);
    try std.testing.expectEqual(4, name.loc.line);
    const arrow = try l.next();
    try std.testing.expect(arrow.is("=>") and arrow.newline);
    try std.testing.expectEqual(name_end + "\u{2028}".len, arrow.loc.offset);
    const arrow_end = l.i;
    try std.testing.expectEqual(5, arrow.loc.line);
    try std.testing.expectEqual(1, arrow.loc.column);
    const literal = try l.next();
    try std.testing.expect(literal.tag == .string and !literal.is("in"));
    try std.testing.expectEqual(arrow_end + 1, literal.loc.offset);
    try std.testing.expectEqual(input.len, l.i);
}
