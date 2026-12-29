//! Recursive descent for statements and precedence climbing for expressions.
//! The parse tree and token strings live in a temporary compilation arena.
const std = @import("std");
const lex = @import("lexer.zig");
const ast = @import("ast.zig");
const mod = @import("module_record.zig");
pub fn parseModule(a: Allocator, src: Name, diag: *lex.Diagnostic, module: *mod.Module, dialect: lex.Dialect) Error!ast.Nodes {
    var lexer = lex.Lexer{ .dialect = dialect, .src = src, .a = a, .diag = diag, .module = true };
    const start = try lexer.next();
    var p = Parser{ .tree = .{ .a = a }, .scratch = .init(a), .lexer = lexer, .t = start, .a = a, .strict = true, .async_fn = true, .module = module };
    var body: List = .empty;
    while (p.t.tag != .eof) {
        if (p.t.is("import") and !(try p.peek()).is("(") and !(try p.peek()).is(".")) {
            try p.importDeclaration();
        } else {
            const n = if (p.t.is("export")) try p.exportDeclaration() else try p.statement();
            try body.append(a, n);
        }
    }
    return body.items;
}
const bc = @import("bytecode.zig");
const text = @import("text.zig");
const lazy = @import("lazy.zig");
const Tree = @import("syntax_tree.zig").Tree;
const Allocator = std.mem.Allocator;
const Token = lex.Token;
const Error = lex.Error;
const Name = ast.Name;
const Node = ast.Node;
const List = std.ArrayList(*Node);
const Loc = lex.Loc;
const eq = text.eq;

pub fn parse(a: Allocator, src: Name, diag: *lex.Diagnostic, strict: bool) Error!ast.Program {
    return parseEval(a, src, diag, strict, .normal, .{ .lazy = false });
}
pub const Goal = enum { normal, target, repl };
pub fn parseEval(a: Allocator, src: Name, diag: *lex.Diagnostic, strict: bool, goal: Goal, dialect: lex.Dialect) Error!ast.Program {
    var lexer = lex.Lexer{ .dialect = dialect, .src = src, .a = a, .diag = diag };
    const start = try lexer.next();
    var p = Parser{ .tree = .{ .a = a }, .scratch = .init(a), .lexer = lexer, .t = start, .a = a, .strict = strict, .allow_target = goal == .target, .repl = goal == .repl, .async_fn = goal == .repl };
    const body = try p.statements(true, false);
    return .{ .body = body, .strict = p.strict };
}

/// Parse CreateDynamicFunction as a single anonymous declaration. The end
/// of FormalParameters must be the delimiter supplied by the host, even
/// when the arguments contain comments, templates or nested functions.
pub fn parseDynamic(a: Allocator, src: Name, diag: *lex.Diagnostic, params_end: usize, dialect: lex.Dialect) Error!ast.Function {
    var lexer = lex.Lexer{ .dialect = dialect, .src = src, .a = a, .diag = diag };
    const first = try lexer.next();
    var p = Parser{ .tree = .{ .a = a }, .scratch = .init(a), .lexer = lexer, .t = first, .a = a, .strict = false, .params_end = params_end };
    const is_async = try p.take("async");
    try p.expect("function");
    const generator = try p.take("*");
    try p.expect("anonymous");
    const result = try p.function(0, "anonymous", .function, generator, is_async);
    if (p.t.tag != .eof or p.previous_end != src.len) return p.fail("Invalid function body");
    return result;
}

/// Parse one function again. Its first token and grammar parameters are the
/// original ones, so the tree is the same as when the program was compiled.
pub fn parseDeferred(a: Allocator, code: *const bc.Code, diag: *lex.Diagnostic, dialect: lex.Dialect) Error!ast.Function {
    const d = code.deferred().?;
    return parseFunction(a, d.text, code.module, .{
        .name = if (d.has_name) code.name else "",
        .kind = code.kind,
        .generator = code.generator,
        .async_fn = code.async_fn,
        .source = code.source,
        .start = d.start,
        .context = d.context,
        .params = &.{},
        .body = undefined,
        .strict = undefined,
    }, diag, dialect);
}

/// Parse a function whose body was released, this time keeping it.
pub fn parseFunction(a: Allocator, src: Name, module: ?*mod.Module, f: ast.Function, diag: *lex.Diagnostic, dialect: lex.Dialect) Error!ast.Function {
    var lexer = lex.Lexer{
        .dialect = dialect,
        .src = src,
        .a = a,
        .diag = diag,
        .module = module != null,
        .i = f.start.offset,
        .line = f.start.line,
        .line_start = f.start.offset + 1 - f.start.column,
    };
    const first = try lexer.next();
    const c = f.context;
    const start = @intFromPtr(f.source.ptr) - @intFromPtr(src.ptr);
    var p = Parser{
        .tree = .{ .a = a },
        .scratch = .init(a),
        .whole = start,
        .lexer = lexer,
        .t = first,
        .a = a,
        .module = module,
        .strict = c.strict,
        .in_function = c.in_function,
        .static_block = c.static_block,
        .parameters = c.parameters,
        .generator = c.generator,
        .async_fn = c.async_fn,
        .no_in = c.no_in,
        .allow_target = c.allow_target,
    };
    if (f.kind == .arrow) return (try p.expr(2)).data.function.*;
    return p.function(start, f.name, f.kind, f.generator, f.async_fn);
}

fn oneOf(s: Name, comptime choices: []const Name) bool {
    inline for (choices) |choice| if (s.len == choice.len and eq(s, choice)) return true;
    return false;
}

fn reserved(s: Name, strict: bool) bool {
    if (oneOf(s, &.{ "if", "else", "while", "do", "for", "in", "instanceof", "switch", "return", "break", "continue", "case", "default", "try", "throw", "catch", "finally", "const", "var", "function", "class", "extends", "new", "this", "super", "true", "false", "null", "delete", "void", "typeof", "with", "debugger", "enum", "import", "export" })) return true;
    return strict and oneOf(s, &.{ "let", "static", "implements", "interface", "package", "private", "protected", "public", "yield" });
}

const Parser = struct {
    a: Allocator,
    /// Nodes and their exact lists. Token text and everything else that can
    /// outlive a function body is allocated from the arena directly.
    tree: Tree,
    scratch: std.heap.ArenaAllocator,
    /// Source offset of the one function whose body the caller asked for.
    whole: usize = std.math.maxInt(usize),
    lexer: lex.Lexer,
    t: Token,
    previous_end: usize = 0,
    params_end: ?usize = null,
    strict: bool,
    module: ?*mod.Module = null,
    in_function: bool = false,
    allow_target: bool = false,
    repl: bool = false,
    static_block: bool = false,
    parameters: bool = false,
    generator: bool = false,
    async_fn: bool = false,
    no_in: bool = false,
    depth: u32 = 0,

    // Building a fresh growable list per call, declaration and block would
    // leave its spare capacity in the syntax arena. Nested lists borrow a
    // suffix of these stacks. Only the exact result escapes into the tree.
    pending: List = .empty,
    declarations: std.ArrayList(ast.Declarator) = .empty,
    members: std.ArrayList(ast.Property) = .empty,
    // Until the closing parenthesis we cannot tell an arrow parameter
    // list from an expression. Consume only calls in the finished scope.
    eval_ends: std.ArrayList(usize) = .empty,

    fn callNode(self: *Parser, loc: Loc, call: ast.Call) Error!*Node {
        if (call.directEval()) try self.eval_ends.append(self.a, self.previous_end);
        return self.node(loc, .{ .call = call });
    }

    fn fail(self: *Parser, msg: Name) Error {
        return self.lexer.diag.fail(self.t.loc, msg);
    }

    fn node(self: *Parser, loc: Loc, data: Node.Data) Error!*Node {
        const n = try self.tree.create(Node);
        n.* = .{ .loc = loc, .end_offset = @intCast(self.previous_end), .data = data };
        return n;
    }

    /// Most nodes carry an identifier, a literal or two operands. Store the
    /// much larger statement and function records separately so these rare
    /// variants do not determine the size of every expression in the file.
    fn compound(self: *Parser, loc: Loc, comptime tag: std.meta.Tag(Node.Data), value: std.meta.Child(@FieldType(Node.Data, @tagName(tag)))) Error!*Node {
        const record = try self.tree.create(@TypeOf(value));
        record.* = value;
        return self.node(loc, @unionInit(Node.Data, @tagName(tag), record));
    }

    fn advance(self: *Parser) Error!Token {
        const t = self.t;
        try self.consume();
        return t;
    }

    fn consume(self: *Parser) Error!void {
        // The parser can extend a slash token into a complete regexp.
        // Use the final cursor so function source includes the flags.
        self.previous_end = self.lexer.i;
        try self.lexer.nextInto(&self.t);
    }

    fn peek(self: *Parser) Error!Token {
        var lexer = self.lexer;
        return lexer.next();
    }

    fn take(self: *Parser, s: Name) Error!bool {
        if (!self.t.is(s)) return false;
        if (self.t.escaped) return self.fail("Escaped keyword");
        try self.consume();
        return true;
    }

    fn expect(self: *Parser, s: Name) Error!void {
        if (!try self.take(s)) return self.fail(try std.fmt.allocPrint(self.a, "Expected '{s}'", .{s}));
    }

    fn end(self: *Parser) Error!void {
        if (try self.take(";") or self.t.newline or self.t.tag == .eof or self.t.is("}")) return;
        return self.fail("Expected semicolon or line terminator");
    }

    fn name(self: *Parser) Error!Name {
        if (self.t.tag != .id) return self.fail("Expected identifier");
        return (try self.advance()).value;
    }

    fn bindingName(self: *Parser) Error!Name {
        if (self.t.tag != .id or reserved(self.t.value, self.strict) or
            (self.strict and oneOf(self.t.value, &.{ "arguments", "eval" })) or
            ((self.async_fn or self.module != null or self.static_block) and self.t.is("await")) or (self.generator and self.t.is("yield")))
            return self.fail("Invalid binding identifier");
        return self.name();
    }

    fn statements(self: *Parser, directives: bool, block: bool) Error!ast.Nodes {
        const start = self.pending.items.len;
        defer self.pending.shrinkRetainingCapacity(start);
        var prologue = directives;
        var legacy = false;
        while (self.t.tag != .eof and !(block and self.t.is("}"))) {
            const token = self.t;
            // Empty blocks in a statement list introduce neither bindings
            // nor a completion value. Avoid allocating nodes for long runs.
            if (token.is("{") and (try self.peek()).is("}")) {
                try self.consume();
                try self.consume();
                prologue = false;
                continue;
            }
            const n = try self.statement();
            try self.pending.append(self.a, n);
            if (prologue and token.tag == .string and n.data == .expression and n.data.expression.data == .string) {
                legacy = legacy or token.flags.legacy;
                if (!token.escaped and eq(token.value, "use strict")) {
                    if (legacy) return self.fail("Legacy escape in strict directive prologue");
                    self.strict = true;
                }
            } else prologue = false;
        }
        if (block) try self.expect("}");
        return self.tree.dupe(*Node, self.pending.items[start..]);
    }

    fn blockStatement(self: *Parser) Error!*Node {
        const loc = self.t.loc;
        try self.expect("{");
        const block = try self.node(loc, .{ .block = try self.statements(false, true) });
        block.end_offset = @intCast(self.previous_end);
        return block;
    }

    fn parenExpr(self: *Parser) Error!*Node {
        try self.expect("(");
        const n = try self.expr(1);
        try self.expect(")");
        return n;
    }

    fn moduleName(self: *Parser) Error!Name {
        if (self.t.tag != .string) return self.name();
        const t = try self.advance();
        if (t.flags.legacy) return self.fail("Invalid module name");
        var i: usize = 0;
        while (i < t.value.len) {
            const cp = text.codePoint(t.value, &i);
            if (cp >= 0xd800 and cp <= 0xdfff) return self.fail("Unpaired surrogate in export name");
        }
        return t.value;
    }

    fn request(self: *Parser, phase: mod.Phase) Error!void {
        if (self.t.tag != .string or self.t.flags.legacy) return self.fail("Expected a module specifier");
        var entry = mod.Request{ .path = (try self.advance()).value, .phase = phase };
        if (try self.take("with")) {
            try self.expect("{");
            var names: std.StringHashMapUnmanaged(void) = .empty;
            while (!try self.take("}")) {
                const key_name = if (self.t.tag == .string) (try self.advance()).value else try self.name();
                if ((try names.getOrPut(self.a, key_name)).found_existing) return self.fail("Duplicate import attribute");
                try self.expect(":");
                if (self.t.tag != .string or self.t.flags.legacy) return self.fail("Expected string import attribute");
                const value = (try self.advance()).value;
                if (eq(key_name, "type")) entry.type = value else entry.unsupported = true;
                if (!self.t.is("}")) try self.expect(",");
            }
        }
        try self.module.?.requests.append(self.a, entry);
        try self.end();
    }

    fn checkBinding(self: *Parser, token: Token) Error!void {
        if (token.tag != .id or reserved(token.value, true) or oneOf(token.value, &.{ "eval", "arguments", "await" })) return self.fail("Invalid import binding");
    }

    fn sourcePhase(self: *Parser) Error!bool {
        if (!self.t.is("source")) return false;
        var lookahead = self.lexer;
        const next = try lookahead.next();
        return next.tag == .id and (!next.is("from") or (try lookahead.next()).is("from"));
    }

    fn importDeclaration(self: *Parser) Error!void {
        try self.expect("import");
        const m = self.module.?;
        const index = m.requests.items.len;
        if (self.t.tag == .string) return self.request(.evaluation);
        var phase: mod.Phase = .evaluation;
        if (self.t.is("defer") and (try self.peek()).is("*")) {
            try self.expect("defer");
            phase = .deferred;
        } else if (try self.sourcePhase()) {
            try self.expect("source");
            phase = .source;
        }
        var named = true;
        if (self.t.tag == .id) {
            try m.imports.append(self.a, .{ .request = index, .local = try self.bindingName(), .imported = "default" });
            named = phase != .source and try self.take(",");
        }
        if (named) {
            if (try self.take("*")) {
                try self.expect("as");
                try m.imports.append(self.a, .{ .request = index, .local = try self.bindingName(), .imported = null });
            } else {
                try self.expect("{");
                while (!try self.take("}")) {
                    const token = self.t;
                    const imported = try self.moduleName();
                    const local = if (try self.take("as")) try self.bindingName() else blk: {
                        try self.checkBinding(token);
                        break :blk imported;
                    };
                    try m.imports.append(self.a, .{ .request = index, .local = local, .imported = imported });
                    if (!self.t.is("}")) try self.expect(",");
                }
            }
        }
        try self.expect("from");
        return self.request(phase);
    }

    fn addExport(self: *Parser, item: mod.Export) Error!void {
        const m = self.module.?;
        if (item.name) |key_name| {
            for (m.exports.items) |prev| if (prev.name != null and eq(prev.name.?, key_name)) return self.fail("Duplicate export");
        }
        try m.exports.append(self.a, item);
    }

    fn exportBindings(self: *Parser, target: *Node) Error!void {
        switch (target.data) {
            .id => |name_| try self.addExport(.{ .name = name_, .local = name_ }),
            .array => |nodes| for (nodes) |n| try self.exportBindings(n),
            .object => |entries| for (entries) |e| try self.exportBindings(e.value),
            .spread => |n| try self.exportBindings(n.operand),
            .assign => |pair| try self.exportBindings(pair.left),
            .hole => {},
            else => return self.fail("Invalid export binding"),
        }
    }

    fn exportDeclaration(self: *Parser) Error!*Node {
        const m = self.module.?;
        const loc = self.t.loc;
        try self.expect("export");
        if (try self.take("*")) {
            const name_ = if (try self.take("as")) try self.moduleName() else null;
            try self.addExport(.{ .name = name_, .local = null, .request = m.requests.items.len });
            try self.expect("from");
            try self.request(.evaluation);
            return self.node(loc, .empty);
        }
        if (try self.take("{")) {
            const first = m.exports.items.len;
            var invalid = false;
            while (!try self.take("}")) {
                const token = self.t;
                if (token.tag != .id or reserved(token.value, true) or token.is("await")) invalid = true;
                const local = try self.moduleName();
                const name_ = if (try self.take("as")) try self.moduleName() else local;
                try self.addExport(.{ .name = name_, .local = local });
                if (!self.t.is("}")) try self.expect(",");
            }
            if (try self.take("from")) {
                for (m.exports.items[first..]) |*entry| entry.request = m.requests.items.len;
                try self.request(.evaluation);
            } else {
                if (invalid) return self.fail("Invalid local export name");
                try self.end();
            }
            return self.node(loc, .empty);
        }
        const default = try self.take("default");
        if (self.t.is("function") or try self.asyncFunction()) {
            const start = self.t.loc.offset;
            const is_async = try self.take("async");
            try self.expect("function");
            const generator = try self.take("*");
            const local = if (default and self.t.is("(")) "default" else try self.bindingName();
            try self.addExport(.{ .name = if (default) "default" else local, .local = local });
            return self.compound(loc, .fn_decl, try self.function(start, local, .function, generator, is_async));
        }
        if (self.t.is("class") or self.t.is("@")) {
            var cls = try self.class(!default);
            if (cls.name.len == 0) cls.name = "default";
            try self.addExport(.{ .name = if (default) "default" else cls.name, .local = cls.name });
            return self.compound(loc, .class_decl, cls);
        }
        if (default) {
            const decls = try self.a.alloc(ast.Declarator, 1);
            decls[0] = .{ .target = try self.node(loc, .{ .id = "default" }), .init = try self.expr(2) };
            try self.addExport(.{ .name = "default", .local = "default" });
            try self.end();
            return self.node(loc, .{ .declaration = .{ .kind = .constant, .vars = decls } });
        }
        if (!try self.isDeclaration()) return self.fail("Expected export declaration");
        const decl = try self.declaration(false);
        for (decl.data.declaration.vars) |v| try self.exportBindings(v.target);
        return decl;
    }

    fn importExpression(self: *Parser, calls: bool) Error!*Node {
        const loc = self.t.loc;
        try self.expect("import");
        var phase: mod.Phase = .evaluation;
        if (try self.take(".")) {
            if (try self.take("meta")) {
                if (self.module == null) return self.fail("import.meta outside a module");
                return self.node(loc, .import_meta);
            }
            if (try self.take("defer")) phase = .deferred else if (try self.take("source")) phase = .source else return self.fail("Expected import.meta or import call");
        }
        if (!calls) return self.fail("Cannot construct an import call");
        try self.expect("(");
        const old = self.no_in;
        self.no_in = false;
        defer self.no_in = old;
        const specifier = try self.expr(2);
        var options: ?*Node = null;
        if (try self.take(",") and !self.t.is(")")) {
            options = try self.expr(2);
            _ = try self.take(",");
        }
        try self.expect(")");
        return self.node(loc, .{ .dynamic_import = .{ .specifier = specifier, .options = options, .phase = phase } });
    }

    fn resourceDecl(self: *Parser, in_for: bool) Error!ast.Disposal {
        const async_hint = self.async_fn and self.t.is("await");
        if (!async_hint and !self.t.is("using")) return .none;
        var lexer = self.lexer;
        if (async_hint) {
            const token = try lexer.next();
            if (!token.is("using") or token.newline) return .none;
        }
        const binding_token = try lexer.next();
        if (binding_token.newline or binding_token.tag != .id or binding_token.is("in") or binding_token.is("instanceof")) return .none;
        if (!async_hint and in_for and binding_token.is("of") and !(try lexer.next()).is("=")) return .none;
        return if (async_hint) .asynchronous else .sync;
    }

    fn isDeclaration(self: *Parser) Error!bool {
        if (self.t.is("var") or self.t.is("const")) return true;
        if (self.t.escaped or !self.t.is("let")) return false;
        const next = try self.peek();
        return (next.tag == .id and !next.is("in") and !next.is("instanceof")) or next.is("[") or next.is("{");
    }

    fn declaration(self: *Parser, in_for: bool) Error!*Node {
        const disposal = try self.resourceDecl(in_for);
        if (disposal == .asynchronous) try self.expect("await");
        const t = try self.advance();
        const script_root = !in_for and self.depth == 1 and !self.in_function and self.module == null;
        if (disposal != .none and (t.escaped or (script_root and !self.repl))) return self.fail("Invalid using declaration");
        const kind: bc.Binding = if (t.is("let")) .lexical else if (t.is("const") or disposal != .none) .constant else .variable;
        const mark = self.declarations.items.len;
        defer self.declarations.shrinkRetainingCapacity(mark);
        while (true) {
            if (kind != .variable and self.t.is("let")) return self.fail("Invalid lexical binding");
            if (disposal != .none and self.t.tag != .id) return self.fail("Using declarations require a binding identifier");
            const target = try self.binding();
            const init = if (try self.take("=")) try self.expr(2) else null;
            if (init == null and (kind == .constant or target.data != .id) and !(in_for and (self.t.is("of") or self.t.is("in"))))
                return self.fail("Missing initializer in declaration");
            try self.declarations.append(self.a, .{ .target = target, .init = init });
            if (!try self.take(",")) break;
        }
        if (!in_for) try self.end();
        return self.node(t.loc, .{ .declaration = .{ .kind = kind, .vars = try self.tree.dupe(ast.Declarator, self.declarations.items[mark..]), .disposal = if (script_root and self.repl) .none else disposal } });
    }

    fn binding(self: *Parser) Error!*Node {
        const loc = self.t.loc;
        if (self.t.is("[") or self.t.is("{")) return self.primary();
        return self.node(loc, .{ .id = try self.bindingName() });
    }

    fn statement(self: *Parser) Error!*Node {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 256) return self.lexer.diag.exhaustedStack(self.t.loc);
        const loc = self.t.loc;
        if (try self.take(";")) return self.node(loc, .empty);
        if (try self.take("debugger")) {
            try self.end();
            return self.node(loc, .empty);
        }
        if (self.t.is("{")) return self.blockStatement();
        if (try self.isDeclaration() or try self.resourceDecl(false) != .none) return self.declaration(false);
        if (self.t.is("function") or try self.asyncFunction()) {
            const start = self.t.loc.offset;
            const is_async = try self.take("async");
            try self.expect("function");
            const generator = try self.take("*");
            const id = try self.bindingName();
            return self.compound(loc, .fn_decl, try self.function(start, id, .function, generator, is_async));
        }
        if (self.t.is("class") or self.t.is("@")) return self.compound(loc, .class_decl, try self.class(true));
        if (try self.take("if")) {
            const condition = try self.parenExpr();
            const yes = try self.singleForm(.branch);
            const alternative = self.t.loc.offset;
            const no = if (try self.take("else")) try self.singleForm(.branch) else null;
            return self.node(loc, .{ .branch = .{ .alternative = alternative, .condition = condition, .yes = yes, .no = no } });
        }
        if (try self.take("with")) {
            if (self.strict) return self.fail("with is not allowed in strict mode");
            const obj = try self.parenExpr();
            const body = try self.single();
            var nested = body;
            while (nested.data == .label) nested = nested.data.label.body;
            if (nested.data == .fn_decl) return self.fail("Invalid function declaration in with");
            return self.node(loc, .{ .with = .{ .obj = obj, .body = body } });
        }
        if (try self.take("while")) {
            const condition = try self.parenExpr();
            return self.compound(loc, .loop, .{ .condition = condition, .body = try self.single() });
        }
        if (try self.take("do")) {
            const body = try self.single();
            try self.expect("while");
            const condition = try self.parenExpr();
            _ = try self.take(";");
            return self.compound(loc, .loop, .{ .condition = condition, .body = body, .post = true });
        }
        if (try self.take("for")) return self.forStatement(loc);
        if (try self.take("switch")) {
            const value = try self.parenExpr();
            try self.expect("{");
            var cases: std.ArrayList(ast.Case) = .empty;
            var has_default = false;
            while (!try self.take("}")) {
                const case_start = self.t.loc.offset;
                var condition: ?*Node = null;
                if (try self.take("case")) {
                    condition = try self.expr(1);
                } else {
                    if (has_default) return self.fail("Multiple default clauses");
                    try self.expect("default");
                    has_default = true;
                }
                try self.expect(":");
                var body: List = .empty;
                while (!self.t.is("case") and !self.t.is("default") and !self.t.is("}")) {
                    if (try self.resourceDecl(false) != .none) return self.fail("Using in a switch case requires a block");
                    try body.append(self.a, try self.statement());
                }
                try cases.append(self.a, .{ .range = .{ case_start, @intCast(self.previous_end) }, .condition = condition, .body = body.items });
            }
            return self.node(loc, .{ .selection = .{ .value = value, .cases = cases.items } });
        }
        if (try self.take("try")) {
            const body = try self.blockStatement();
            var binding_node: ?*Node = null;
            var binding_start: u32 = 0;
            var handler: ?*Node = null;
            const catch_start = self.t.loc.offset;
            if (try self.take("catch")) {
                binding_start = self.t.loc.offset;
                if (try self.take("(")) {
                    binding_node = try self.binding();
                    try self.expect(")");
                }
                handler = try self.blockStatement();
            }
            const finally_start = self.t.loc.offset;
            const finalizer = if (try self.take("finally")) try self.blockStatement() else null;
            if (handler == null and finalizer == null) return self.fail("Expected catch or finally");
            return self.compound(loc, .attempt, .{ .catch_start = catch_start, .finally_start = finally_start, .body = body, .binding = binding_node, .binding_start = binding_start, .handler = handler, .finalizer = finalizer });
        }
        if (try self.take("return")) {
            if (!self.in_function) return self.fail("Illegal return statement");
            const ret = if (self.t.newline or self.t.is(";") or self.t.is("}") or self.t.tag == .eof) null else try self.expr(1);
            try self.end();
            return self.node(loc, .{ .ret = ret });
        }
        if (try self.take("throw")) {
            if (self.t.newline) return self.fail("Line terminator after throw");
            const value = try self.expr(1);
            try self.end();
            return self.node(loc, .{ .throw = value });
        }
        if (self.t.is("break") or self.t.is("continue")) {
            const cont = (try self.advance()).is("continue");
            const label = if (self.t.tag == .id and !self.t.newline) try self.name() else "";
            try self.end();
            return self.node(loc, .{ .jump = .{ .is_continue = cont, .label = label } });
        }
        if (self.t.tag == .id and (try self.peek()).is(":")) {
            if (reserved(self.t.value, self.strict) or ((self.static_block or self.module != null or self.async_fn) and self.t.is("await")) or (self.generator and self.t.is("yield"))) return self.fail("Invalid label");
            const label = try self.name();
            try self.expect(":");
            return self.node(loc, .{ .label = .{ .name = label, .body = try self.singleForm(.label) } });
        }
        const value = try self.expr(1);
        try self.end();
        return self.node(loc, .{ .expression = value });
    }

    fn single(self: *Parser) Error!*Node {
        return self.singleForm(.other);
    }

    fn singleForm(self: *Parser, position: enum { branch, label, other }) Error!*Node {
        if (self.t.is("let") and !self.strict and (try self.peek()).newline and !(try self.peek()).is("[")) {
            const t = try self.advance();
            return self.node(t.loc, .{ .expression = try self.node(t.loc, .{ .id = t.value }) });
        }
        if (try self.resourceDecl(false) != .none or (try self.isDeclaration() and !self.t.is("var")) or self.t.is("class") or (self.strict and self.t.is("function")))
            return self.fail("Declaration requires a block");
        const n = try self.statement();
        var body = n;
        while (body.data == .label) body = body.data.label.body;
        if (body.data == .fn_decl and (position == .other or (position == .branch and body != n) or self.strict or body.data.fn_decl.generator or body.data.fn_decl.async_fn))
            return self.fail("Function declaration requires a block");
        if (position == .branch and n.data == .fn_decl) {
            const body_nodes = try self.a.alloc(*Node, 1);
            body_nodes[0] = n;
            return self.node(n.loc, .{ .block = body_nodes });
        }
        return n;
    }

    fn forStatement(self: *Parser, loc: Loc) Error!*Node {
        const async_iter = self.async_fn and try self.take("await");
        try self.expect("(");
        self.no_in = true;
        const init_start = self.t;
        const init = if (self.t.is(";")) null else if (try self.isDeclaration() or try self.resourceDecl(true) != .none) try self.declaration(true) else try self.expr(1);
        self.no_in = false;
        if (self.t.is("in") or self.t.is("of")) {
            if (self.t.escaped) return self.fail("Escaped iteration keyword");
            const keys = (try self.advance()).is("in");
            if (keys and async_iter) return self.fail("Expected of in for await loop");
            const target = init orelse return self.fail("Missing iteration binding");
            if (target.data == .declaration) {
                if (keys and target.data.declaration.disposal != .none) return self.fail("Using declaration in for-in");
                const vars = target.data.declaration.vars;
                if (vars.len != 1 or (vars[0].init != null and (!keys or self.strict or target.data.declaration.kind != .variable or vars[0].target.data != .id)))
                    return self.fail("Invalid iteration binding");
            } else {
                if (target.unwrap().data == .assign) return self.fail("Invalid iteration target");
                if (!keys and !init_start.escaped and init_start.is("let")) return self.fail("Invalid let for-of target");
            }
            if (!keys and !async_iter and !init_start.escaped and target.data == .id and eq(target.data.id, "async")) return self.fail("Invalid async for-of target");
            const src = try self.expr(if (keys) 1 else 2);
            try self.expect(")");
            return self.node(loc, .{ .for_each = .{ .target = target, .source = src, .keys = keys, .async_iter = async_iter, .body = try self.single() } });
        }
        if (async_iter) return self.fail("Expected of in for await loop");
        try self.expect(";");
        const condition = if (self.t.is(";")) null else try self.expr(1);
        try self.expect(";");
        const update = if (self.t.is(")")) null else try self.expr(1);
        try self.expect(")");
        return self.compound(loc, .loop, .{ .init = init, .condition = condition, .update = update, .body = try self.single() });
    }

    fn asyncFunction(self: *Parser) Error!bool {
        if (self.t.escaped or !self.t.is("async")) return false;
        const t = try self.peek();
        return !t.newline and t.is("function");
    }

    fn context(self: *const Parser) ast.Context {
        var c: ast.Context = .{};
        inline for (@typeInfo(ast.Context).@"struct".field_names) |field| @field(c, field) = @field(self, field);
        return c;
    }

    fn function(self: *Parser, start: usize, id: Name, kind: bc.Kind, generator: bool, is_async: bool) Error!ast.Function {
        const params_start = self.t.loc.offset;
        const params_loc = self.t.loc;
        try self.expect("(");
        const old_async = self.async_fn;
        const old_generator = self.generator;
        const old_params = self.parameters;
        const old_static = self.static_block;
        const old_target = self.allow_target;
        self.static_block = false;
        self.allow_target = true;
        self.parameters = true;
        self.async_fn = is_async;
        self.generator = generator;
        const params = try self.list(")", false);
        if (start == 0 and self.params_end != null and self.previous_end != self.params_end.?) return self.fail(if (self.lexer.dialect.d8 and self.previous_end < self.params_end.?) "Arg string terminates parameters early" else "Invalid function parameters");
        self.parameters = old_params;
        self.static_block = old_static;
        self.allow_target = old_target;
        self.async_fn = old_async;
        self.generator = old_generator;
        var result = try self.functionBody(start, params_start, id, kind, params, generator, is_async);
        result.start = params_loc;
        result.params_offset = @intCast(params_start - start);
        // A d8 function stores a 16-bit offset from the function token to
        // the parameter list, reserving 0xffff for unrepresentable spans.
        if (self.lexer.dialect.d8 and kind == .function and params_start >= start + 0xffff) {
            var units: usize = 0;
            for (self.lexer.src[start..params_start]) |byte| {
                units += @intFromBool(byte & 0xc0 != 0x80);
                units += @intFromBool(byte >= 0xf0);
            }
            result.opaque_source = units >= 0xffff;
        }
        return result;
    }

    fn functionBody(self: *Parser, start: usize, params_start: usize, id: Name, kind: bc.Kind, params: ast.Nodes, generator: bool, is_async: bool) Error!ast.Function {
        const prev = self.*;
        const outer = self.context();
        const mark = self.tree.mark();
        self.in_function = true;
        self.parameters = false;
        self.static_block = false;
        self.generator = generator;
        self.async_fn = is_async;
        // A concise arrow body inherits the parameterized [In] grammar.
        if (kind != .arrow or self.t.is("{")) self.no_in = false;
        defer {
            self.strict = prev.strict;
            self.in_function = prev.in_function;
            self.static_block = prev.static_block;
            self.parameters = prev.parameters;
            self.generator = prev.generator;
            self.async_fn = prev.async_fn;
            self.no_in = prev.no_in;
        }
        const loc = self.t.loc;
        const body = if (kind == .arrow and !self.t.is("{")) try self.expr(2) else blk: {
            try self.expect("{");
            const block = try self.node(loc, .{ .block = try self.statements(true, true) });
            block.end_offset = @intCast(self.previous_end);
            break :blk block;
        };
        if (kind == .function and id.len > 0 and !eq(id, "default") and self.strict and (reserved(id, true) or oneOf(id, &.{ "arguments", "eval" })))
            return self.fail("Invalid function name in strict mode");
        var strict_directive = false;
        if (body.data == .block) {
            for (body.data.block) |stmt| {
                if (stmt.data != .expression or stmt.data.expression.data != .string) break;
                if (eq(stmt.data.expression.data.string, "use strict")) strict_directive = true;
            }
        }
        for (params, 0..) |param, i| {
            if (param.data == .spread and (param.data.spread.trailing_comma or i + 1 != params.len or param.data.spread.operand.data == .assign)) return self.fail("Invalid rest parameter");
            if (param.data == .id) {
                const arg = param.data.id;
                if (reserved(arg, self.strict) or (self.strict and oneOf(arg, &.{ "arguments", "eval" })) or
                    ((is_async or self.module != null) and eq(arg, "await")) or (generator and eq(arg, "yield")))
                    return self.fail("Invalid parameter name");
            } else if (strict_directive) return self.fail("Illegal strict directive in function with non-simple parameters");
        }
        // Method keys execute in the enclosing context, including
        // computed keys whose source precedes the parameter list.
        var direct_eval = false;
        while (self.eval_ends.getLastOrNull()) |call_end| {
            if (call_end <= params_start) break;
            _ = self.eval_ends.pop();
            direct_eval = true;
        }
        var result = ast.Function{
            .name = id,
            .direct_eval = direct_eval,
            .params = params,
            .body = body,
            .kind = kind,
            .strict = self.strict,
            .generator = generator,
            .async_fn = is_async,
            .source = self.lexer.src[start..self.previous_end],
            .context = outer,
        };
        if (start != self.whole and lazy.eligible(&result, self.lexer.dialect)) try self.release(&result, mark);
        return result;
    }

    /// Most functions of a library are only compiled if they run. Replace the
    /// body by the facts needed until then, and reuse its memory at once.
    fn release(self: *Parser, f: *ast.Function, mark: Tree.Mark) Error!void {
        defer _ = self.scratch.reset(.retain_capacity);
        const summary = try lazy.summarize(self.scratch.allocator(), f, self.lexer.dialect) orelse return;
        const loc = f.body.loc;
        const end_offset = f.body.end_offset;
        self.tree.rewind(mark);
        const body = try self.tree.create(Node);
        body.* = .{ .loc = loc, .end_offset = end_offset, .data = .empty };
        const kept = try self.tree.create(ast.Summary);
        kept.* = .{ .free = try self.tree.dupe(Name, summary.free), .templates = summary.templates };
        f.body = body;
        f.summary = kept;
    }

    fn invalidArrowParam(n: *Node, is_async: bool) bool {
        switch (n.data) {
            .id => |id| return is_async and eq(id, "await"),
            .unary => |u| return oneOf(u.op, &.{ "await", "yield", "yield*" }) or invalidArrowParam(u.operand, is_async),
            .group => |child| return invalidArrowParam(child, is_async),
            .spread => |rest| return invalidArrowParam(rest.operand, is_async),
            .binary, .assign => |pair| return invalidArrowParam(pair.left, is_async) or invalidArrowParam(pair.right, is_async),
            .conditional => {
                var item = n;
                while (item.data == .conditional) {
                    const branch = item.data.conditional;
                    if (invalidArrowParam(branch.condition, is_async) or invalidArrowParam(branch.yes, is_async)) return true;
                    item = branch.no.?;
                }
                return invalidArrowParam(item, is_async);
            },
            .member => |m| return invalidArrowParam(m.base, is_async) or invalidArrowParam(m.key, is_async),
            .call => |c| {
                if (invalidArrowParam(c.callee, is_async)) return true;
                for (c.args) |arg| if (invalidArrowParam(arg, is_async)) return true;
            },
            .array => |items| for (items) |item| {
                if (invalidArrowParam(item, is_async)) return true;
            },
            .object => |props| for (props) |p| {
                if ((p.computed and invalidArrowParam(p.key, is_async)) or invalidArrowParam(p.value, is_async)) return true;
            },
            .function => |fun| if (fun.kind == .arrow) {
                for (fun.params) |param| if (invalidArrowParam(param, is_async)) return true;
            },
            .template => |t| for (t.parts) |part| {
                if (invalidArrowParam(part, is_async)) return true;
            },
            else => {},
        }
        return false;
    }

    fn arrow(self: *Parser, t: Token, params: ast.Nodes, is_async: bool) Error!*Node {
        if (self.t.newline) return self.fail("Line terminator before arrow");
        for (params) |param| if (invalidArrowParam(param, is_async)) return self.fail("Invalid arrow parameter initializer");
        try self.expect("=>");
        var result = try self.functionBody(t.loc.offset, t.loc.offset, "", .arrow, params, false, is_async);
        result.start = t.loc;
        return self.compound(t.loc, .function, result);
    }

    fn decoratorList(self: *Parser) Error!ast.Nodes {
        var entries: List = .empty;
        while (try self.take("@")) {
            const loc = self.t.loc;
            if (try self.take("(")) {
                const e = try self.expr(1);
                try self.expect(")");
                try entries.append(self.a, e);
                continue;
            }
            if (reserved(self.t.value, self.strict) or (self.generator and self.t.is("yield")) or
                ((self.module != null or self.async_fn) and self.t.is("await"))) return self.fail("Invalid decorator expression");
            var e = try self.node(loc, .{ .id = try self.name() });
            while (try self.take(".")) {
                const prop = if (self.t.is("#")) try self.key() else try self.node(self.t.loc, .{ .string = try self.name() });
                e = try self.node(loc, .{ .member = .{ .base = e, .key = prop, .optional = false } });
            }
            if (try self.take("(")) e = try self.callNode(loc, .{ .callee = e, .args = try self.list(")", false) });
            try entries.append(self.a, e);
        }
        return entries.items;
    }

    fn class(self: *Parser, declaration_required: bool) Error!ast.Class {
        const start = self.t.loc.offset;
        const decorators = try self.decoratorList();
        try self.expect("class");
        const old = self.strict;
        self.strict = true;
        defer self.strict = old;
        const id = if (declaration_required or (self.t.tag == .id and !self.t.is("extends"))) try self.bindingName() else "";
        const base = if (try self.take("extends")) blk: {
            const heritage = try self.expr(16);
            // ClassHeritage requires a LeftHandSideExpression. The
            // precedence parser also accepts an ungrouped unary prefix
            // or postfix update at this precedence.
            if (heritage.data == .unary) return self.fail("Invalid class heritage");
            break :blk heritage;
        } else null;
        try self.expect("{");
        var field_range = [2]u32{ 0, 0 };
        var static_range = [2]u32{ 0, 0 };
        const members = try self.properties(&field_range, &static_range, base != null);
        return .{ .static_range = static_range, .field_range = field_range, .name = id, .base = base, .members = members, .decorators = decorators, .source = self.lexer.src[start..self.previous_end] };
    }

    fn key(self: *Parser) Error!*Node {
        const t = self.t;
        if (try self.take("[")) {
            const old = self.no_in;
            self.no_in = false;
            defer self.no_in = old;
            const result = try self.expr(2);
            try self.expect("]");
            return result;
        }
        if (try self.take("#")) {
            if (self.t.loc.offset != self.previous_end) return self.fail("Space after private name prefix");
            const private = try self.name();
            return self.node(t.loc, .{ .private_name = try std.mem.concat(self.a, u8, &.{ "#", private }) });
        }
        if (t.tag == .number or t.tag == .bigint or t.tag == .string) return self.primary();
        if (t.tag != .id) return self.fail("Expected property name");
        try self.consume();
        return self.node(t.loc, .{ .string = t.value });
    }

    fn propertyModifier(self: *Parser, keyword: Name) Error!bool {
        if (self.t.escaped or !self.t.is(keyword)) return false;
        const t = try self.peek();
        if (t.is("*") and !eq(keyword, "static") and !eq(keyword, "async")) return false;
        return t.tag == .id or t.tag == .number or t.tag == .string or t.tag == .bigint or t.is("[") or t.is("#") or t.is("*");
    }

    fn properties(self: *Parser, field_range: ?*[2]u32, static_range: ?*[2]u32, derived: bool) Error![]const ast.Property {
        const in_class = field_range != null;
        const no_in = self.no_in;
        self.no_in = false;
        defer self.no_in = no_in;
        const mark = self.members.items.len;
        defer self.members.shrinkRetainingCapacity(mark);
        var has_constructor = false;
        var private_names: std.StringHashMapUnmanaged(u8) = .empty;
        while (!try self.take("}")) {
            if (in_class and try self.take(";")) continue;
            const decorators: ast.Nodes = if (in_class) try self.decoratorList() else &.{};
            const start = self.t;
            if (in_class and !self.t.escaped and self.t.is("static") and (try self.peek()).is("{")) {
                try self.consume();
                if (decorators.len != 0) return self.fail("Cannot decorate static block");
                const previous = self.*;
                self.in_function = false;
                self.static_block = true;
                self.generator = false;
                self.async_fn = false;
                const block = try self.blockStatement();
                self.in_function = previous.in_function;
                self.static_block = previous.static_block;
                self.generator = previous.generator;
                self.async_fn = previous.async_fn;
                if (self.lexer.dialect.native_syntax) {
                    if (static_range.?[1] == 0) static_range.?[0] = @intCast(start.loc.offset);
                    static_range.?[1] = @intCast(self.previous_end);
                }
                try self.members.append(self.a, .{ .key = block, .value = block, .static_block = true, .is_static = true });
                continue;
            }
            if (!in_class and try self.take("...")) {
                const value = try self.expr(2);
                try self.members.append(self.a, .{ .key = value, .value = value, .spread = .present });
            } else {
                const is_static = in_class and try self.propertyModifier("static");
                if (is_static) try self.consume();
                const auto_accessor = in_class and try self.propertyModifier("accessor") and !(try self.peek()).newline;
                if (auto_accessor) try self.consume();
                const method_start = self.t.loc.offset;
                const getter = try self.propertyModifier("get");
                const setter = try self.propertyModifier("set");
                const is_async = try self.propertyModifier("async") and !(try self.peek()).newline;
                if (getter or setter or is_async) try self.consume();
                const generator = try self.take("*");
                const computed = self.t.is("[");
                const identifier = self.t.tag == .id;
                const property = try self.key();
                const id = if (!computed and property.data == .string) property.data.string else if (property.data == .private_name) property.data.private_name else "";
                if (property.data == .private_name) {
                    if (!in_class or eq(id, "#constructor")) return self.fail("Invalid private name");
                    const mask: u8 = @as(u8, if (is_static) 4 else 0) | @as(u8, if (getter) 1 else if (setter) 2 else 3);
                    const slot = try private_names.getOrPut(self.a, id);
                    if (slot.found_existing) {
                        if ((slot.value_ptr.* ^ mask) != 3) return self.fail("Duplicate private name");
                        slot.value_ptr.* |= mask;
                    } else slot.value_ptr.* = mask;
                }
                var prop = ast.Property{ .auto_accessor = auto_accessor, .decorators = decorators, .key = property, .value = undefined, .computed = computed, .is_static = is_static };
                if (self.t.is("(")) {
                    if (auto_accessor) return self.fail("Invalid accessor field");
                    const ctor = in_class and !is_static and eq(id, "constructor");
                    if (ctor) {
                        if (has_constructor or generator or is_async or getter or setter or decorators.len != 0) return self.fail("Invalid class constructor");
                        has_constructor = true;
                    }
                    if (is_static and eq(id, "prototype")) return self.fail("Static member named prototype");
                    const kind: bc.Kind = if (ctor) (if (derived) .derived else .constructor) else .method;
                    const f = try self.function(method_start, id, kind, generator, is_async);
                    if (getter and f.params.len != 0) return self.fail("Getter cannot have parameters");
                    if (setter and (f.params.len != 1 or f.params[0].data == .spread)) return self.fail("Setter requires one parameter");
                    prop.value = try self.compound(start.loc, .function, f);
                    prop.kind = if (getter) .getter else if (setter) .setter else .method;
                } else if (getter or setter or is_async or generator) {
                    return self.fail("Expected method parameters");
                } else if (in_class) {
                    if (eq(id, "constructor") or (is_static and eq(id, "prototype"))) return self.fail("Invalid class field name");
                    prop.field = true;
                    const outer_async = self.async_fn;
                    const outer_gen = self.generator;
                    const outer_target = self.allow_target;
                    self.async_fn = false;
                    self.generator = false;
                    self.allow_target = true;
                    prop.value = if (try self.take("=")) try self.expr(2) else try self.node(start.loc, .empty);
                    if (self.lexer.dialect.native_syntax) {
                        const range = if (is_static) static_range.? else field_range.?;
                        if (range[1] == 0) range[0] = @intCast(start.loc.offset);
                        range[1] = @intCast(self.previous_end);
                    }
                    self.allow_target = outer_target;
                    self.generator = outer_gen;
                    self.async_fn = outer_async;
                    try self.end();
                } else if (try self.take(":")) {
                    prop.value = try self.expr(2);
                } else {
                    if (!identifier or reserved(id, self.strict) or (self.generator and eq(id, "yield")) or ((self.module != null or self.async_fn or self.static_block) and eq(id, "await"))) return self.fail("Invalid shorthand property");
                    prop.shorthand = true;
                    prop.value = try self.node(start.loc, .{ .id = id });
                    if (try self.take("=")) prop.value = try self.node(start.loc, .{ .assign = .{
                        .op = "=",
                        .left = prop.value,
                        .right = try self.expr(2),
                    } });
                }
                try self.members.append(self.a, prop);
            }
            if (!in_class and !self.t.is("}")) {
                try self.expect(",");
                const last = &self.members.items[self.members.items.len - 1];
                if (self.t.is("}") and last.spread == .present) last.spread = .trailing_comma;
            }
        }
        return self.tree.dupe(ast.Property, self.members.items[mark..]);
    }

    fn list(self: *Parser, terminator: Name, holes: bool) Error!ast.Nodes {
        const mark = self.pending.items.len;
        defer self.pending.shrinkRetainingCapacity(mark);
        const old = self.no_in;
        self.no_in = false;
        defer self.no_in = old;
        while (!try self.take(terminator)) {
            const loc = self.t.loc;
            const n = if (holes and self.t.is(",")) try self.node(loc, .hole) else if (try self.take("..."))
                try self.node(loc, .{ .spread = .{ .operand = try self.expr(2) } })
            else
                try self.expr(2);
            try self.pending.append(self.a, n);
            if (!self.t.is(terminator)) {
                try self.expect(",");
                if (n.data == .spread and self.t.is(terminator)) n.data.spread.trailing_comma = true;
            }
        }
        return self.tree.dupe(*Node, self.pending.items[mark..]);
    }

    fn template(self: *Parser, tag: ?*Node) Error!*Node {
        const loc = self.t.loc;
        var parts: List = .empty;
        var raw: List = .empty;
        while (true) {
            const t = self.t;
            if (t.flags.invalid_escape and tag == null) return self.fail("Invalid escape in template literal");
            try parts.append(self.a, try self.node(t.loc, if (t.flags.invalid_escape) .empty else .{ .string = t.value }));
            const suffix: usize = if (t.tag == .template) 1 else 2;
            // The first token starts on the opening backtick. Resumed
            // fragments already start after the closing brace.
            const begin = t.loc.offset + @as(usize, @intFromBool(raw.items.len == 0));
            var source = self.lexer.src[begin .. self.lexer.i - suffix];
            if (std.mem.findScalar(u8, source, '\r') != null) {
                const normalized = try std.mem.replaceOwned(u8, self.a, source, "\r\n", "\n");
                std.mem.replaceScalar(u8, normalized, '\r', '\n');
                source = normalized;
            }
            try raw.append(self.a, try self.node(t.loc, .{ .string = try text.fromUtf8(self.a, source) }));
            try self.consume();
            if (t.tag == .template) break;
            try parts.append(self.a, try self.expr(1));
            if (!self.t.is("}")) return self.fail("Unterminated template substitution");
            self.t = try self.lexer.resumeTemplate();
        }
        return self.compound(loc, .template, .{ .parts = parts.items, .raw = raw.items, .tag = tag });
    }

    fn primary(self: *Parser) Error!*Node {
        const t = self.t;
        if (self.strict and t.flags.legacy) return self.fail(if (t.tag == .number) "Decimals with leading zeros are not allowed in strict mode." else "Legacy octal syntax in strict mode");
        switch (t.tag) {
            .number, .string, .bigint => {
                try self.consume();
                return self.node(t.loc, switch (t.tag) {
                    .number => .{ .number = text.parseNumber(t.value) },
                    .bigint => .{ .bigint = t.value },
                    else => .{ .string = t.value },
                });
            },
            .template, .template_head => return self.template(null),
            .eof => return self.fail("Unexpected end of input"),
            else => {},
        }
        if (self.lexer.dialect.native_syntax and try self.take("%")) {
            if (self.t.tag != .id or self.t.escaped) return self.fail("Expected intrinsic name");
            const kind = std.meta.stringToEnum(bc.ShellIntrinsic, self.t.value) orelse return self.fail("Unsupported intrinsic");
            try self.consume();
            try self.expect("(");
            const args = try self.list(")", false);
            const timeout_option = kind == .SetAllocationTimeout and args.len == 3;
            const extra_args = (kind == .Call and args.len >= kind.arity()) or
                (kind == .ArrayBufferDetach and args.len == 2);
            if (args.len != kind.arity() and !timeout_option and !extra_args) return self.fail("Invalid intrinsic argument count");
            for (args) |arg| if (arg.data == .spread) return self.fail("Spread in intrinsic call");
            return self.node(t.loc, .{ .intrinsic = .{ .kind = kind, .args = args } });
        }
        if (try self.take("true")) return self.node(t.loc, .{ .boolean = true });
        if (try self.take("false")) return self.node(t.loc, .{ .boolean = false });
        if (try self.take("null")) return self.node(t.loc, .nil);
        if (self.t.is("#")) {
            const key_node = try self.key();
            if (!self.t.is("in")) return self.fail("Unexpected private name");
            return key_node;
        }
        if (try self.take("this")) return self.node(t.loc, .{ .id = "this" });
        if (try self.take("super")) return self.node(t.loc, .super);
        if (self.t.is("class") or self.t.is("@")) return self.compound(t.loc, .class, try self.class(false));
        if (self.t.is("function") or try self.asyncFunction()) {
            const is_async = try self.take("async");
            try self.expect("function");
            const generator = try self.take("*");
            const id = if (self.t.tag == .id) blk: {
                if (reserved(self.t.value, self.strict) or (self.module != null and self.t.is("await"))) return self.fail("Invalid function expression name");
                break :blk try self.name();
            } else "";
            if ((is_async and eq(id, "await")) or (generator and eq(id, "yield"))) return self.fail("Invalid function name");
            return self.compound(t.loc, .function, try self.function(t.loc.offset, id, .function, generator, is_async));
        }
        if (try self.take("[")) return self.node(t.loc, .{ .array = try self.list("]", true) });
        if (try self.take("{")) return self.node(t.loc, .{ .object = try self.properties(null, null, false) });
        if (try self.take("(")) {
            const nodes = try self.list(")", false);
            if (self.t.is("=>")) return self.arrow(t, nodes, false);
            if (nodes.len == 0 or nodes[0].data == .spread) return self.fail("Invalid parenthesized expression");
            var result = nodes[0];
            for (nodes[1..]) |n| {
                if (n.data == .spread) return self.fail("Invalid spread");
                result = try self.node(t.loc, .{ .binary = .{ .op = ",", .left = result, .right = n } });
            }
            return self.node(t.loc, .{ .group = result });
        }
        if (self.t.is("/") or self.t.is("/=")) {
            const re = try self.lexer.regexp(t.loc.offset);
            try self.consume();
            return self.node(t.loc, .{ .regexp = .{ .pattern = re.pattern, .flags = re.flags } });
        }
        if (t.tag == .id and !reserved(t.value, self.strict) and !((self.module != null or self.static_block) and t.is("await"))) {
            try self.consume();
            var id = try self.node(t.loc, .{ .id = t.value });
            const async_arrow = !t.escaped and t.is("async") and self.t.tag == .id and !self.t.newline and (try self.peek()).is("=>");
            if (async_arrow) id = try self.node(self.t.loc, .{ .id = try self.bindingName() });
            if (self.t.is("=>") and !self.t.newline) {
                const params = try self.a.alloc(*Node, 1);
                params[0] = id;
                return self.arrow(t, params, async_arrow);
            }
            return id;
        }
        return self.fail("Expected expression");
    }

    fn memberExpr(self: *Parser, calls: bool) Error!*Node {
        const start = self.t;
        var result = if (try self.take("new")) blk: {
            if (try self.take(".")) {
                if (!self.in_function and !self.allow_target and !self.static_block) return self.fail("new.target outside a function");
                try self.expect("target");
                break :blk try self.node(start.loc, .new_target);
            }
            self.depth += 1;
            defer self.depth -= 1;
            if (self.depth > 256) return self.lexer.diag.exhaustedStack(self.t.loc);
            const callee = try self.memberExpr(false);
            if (callee.data == .super) return self.fail("Invalid constructor after new");
            const args = if (try self.take("(")) try self.list(")", false) else &.{};
            break :blk try self.node(start.loc, .{ .call = .{ .callee = callee, .args = args, .construct = true } });
        } else if (self.t.is("import")) try self.importExpression(calls) else try self.primary();
        if (result.data == .function and result.data.function.kind == .arrow) {
            if (!calls) return self.fail("Invalid arrow function after new");
            return result;
        }
        while (true) {
            const loc = self.t.loc;
            const optional = try self.take("?.");
            if (optional and result.data == .super) return self.fail("Optional chain after super");
            if (optional and !calls) return self.fail("Optional chain after new");
            if (calls and self.t.is("(")) {
                const same_line = !self.t.newline;
                const paren = (try self.advance()).loc;
                const args = try self.list(")", false);
                if (self.t.is("=>") and !start.escaped and same_line and result.data == .id and eq(result.data.id, "async") and !optional)
                    return self.arrow(start, args, true);
                result = try self.callNode(paren, .{ .callee = result, .args = args, .optional = optional });
            } else if (try self.take("[")) {
                const old = self.no_in;
                self.no_in = false;
                const property = try self.expr(1);
                self.no_in = old;
                try self.expect("]");
                result = try self.node(loc, .{ .member = .{ .base = result, .key = property, .optional = optional, .computed = true } });
            } else if (optional or try self.take(".")) {
                const property = if (self.t.is("#")) try self.key() else try self.node(self.t.loc, .{ .string = try self.name() });
                result = try self.node(loc, .{ .member = .{ .base = result, .key = property, .optional = optional } });
            } else if (self.t.tag == .template or self.t.tag == .template_head) {
                result = try self.template(result);
            } else break;
        }
        return result;
    }

    fn prefix(self: *Parser) Error!*Node {
        const t = self.t;
        if (self.parameters and ((self.generator and t.is("yield")) or (self.async_fn and t.is("await")))) return self.fail("Invalid parameter initializer");
        if ((t.tag == .id and oneOf(t.value, &.{ "void", "typeof", "delete" })) or
            (t.tag == .punct and oneOf(t.value, &.{ "+", "-", "!", "~", "++", "--" })) or
            (self.async_fn and t.is("await")))
        {
            try self.consume();
            if (t.escaped) return self.fail("Escaped unary operator");
            const operand = try self.expr(16);
            if (t.is("delete") and self.strict and operand.unwrap().data == .id and !eq(operand.unwrap().data.id, "this"))
                return self.fail("Cannot delete an identifier in strict mode");
            return self.node(t.loc, .{ .unary = .{ .op = t.value, .operand = operand } });
        }
        if (self.generator and try self.take("yield")) {
            const delegate = !self.t.newline and try self.take("*");
            const operand = if (!delegate and (self.t.newline or self.t.is("]") or self.t.is(":") or self.t.is("}") or self.t.is(";") or self.t.is(")") or self.t.is(",")))
                try self.node(t.loc, .empty)
            else
                try self.expr(2);
            return self.node(t.loc, .{ .unary = .{ .op = if (delegate) "yield*" else "yield", .operand = operand } });
        }
        const lhs = try self.memberExpr(true);
        if (!self.t.newline and (self.t.is("++") or self.t.is("--")))
            return self.node(t.loc, .{ .unary = .{ .op = (try self.advance()).value, .operand = lhs, .post = true } });
        return lhs;
    }

    fn precedence(self: *Parser) u8 {
        const op = self.t.value;
        if (self.t.tag == .id) return if (self.t.is("instanceof") or (!self.no_in and self.t.is("in"))) 11 else 0;
        if (self.t.tag != .punct) return 0;
        if (eq(op, ",")) return 1;
        if (oneOf(op, &.{ "=", "+=", "-=", "*=", "**=", "/=", "%=", "&=", "|=", "^=", "<<=", ">>=", ">>>=", "&&=", "||=", "??=" })) return 2;
        if (eq(op, "?")) return 3;
        if (oneOf(op, &.{ "||", "??" })) return 4;
        if (eq(op, "&&")) return 5;
        if (eq(op, "|")) return 6;
        if (eq(op, "^")) return 7;
        if (eq(op, "&")) return 8;
        if (oneOf(op, &.{ "==", "!=", "===", "!==" })) return 9;
        if (oneOf(op, &.{ "<", ">", "<=", ">=" })) return 11;
        if (oneOf(op, &.{ "<<", ">>", ">>>" })) return 12;
        if (oneOf(op, &.{ "+", "-" })) return 13;
        if (oneOf(op, &.{ "*", "/", "%" })) return 14;
        if (eq(op, "**")) return 15;
        return 0;
    }

    fn invalidMix(n: *Node, op: Name) bool {
        if (n.data != .binary) return false;
        const other = n.data.binary.op;
        return (eq(op, "??") and oneOf(other, &.{ "&&", "||" })) or
            (eq(other, "??") and oneOf(op, &.{ "&&", "||" }));
    }

    fn initialOperand(self: *Parser, min: u8) Error!*Node {
        if (self.generator and self.t.is("yield") and min > 2) return self.fail("Invalid yield expression");
        const lhs = try self.prefix();
        if (lhs.data == .private_name and (min > 11 or self.no_in)) return self.fail("Invalid private name in expression");
        if (lhs.data == .function and lhs.data.function.kind == .arrow and min > 2) return self.fail("Parenthesize arrow function");
        if (lhs.data == .unary and oneOf(lhs.data.unary.op, &.{ "yield", "yield*" }) and self.precedence() > 1) return self.fail("Invalid yield continuation");
        return lhs;
    }

    fn expr(self: *Parser, min: u8) Error!*Node {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 256) return self.lexer.diag.exhaustedStack(self.t.loc);
        var lhs = try self.initialOperand(min);
        // A conditional's alternative is another AssignmentExpression.
        // Link its right spine as we go, without a parser frame per arm.
        var chain: ?*Node = null;
        var tail: *Node = undefined;
        var limit = min;
        while (true) {
            const prec = self.precedence();
            if (prec < limit or (prec > 1 and lhs.data == .function and lhs.data.function.kind == .arrow)) {
                if (chain) |first| {
                    tail.data.conditional.no = lhs;
                    if (self.lexer.dialect.coverage == .block) {
                        var arm = first;
                        while (arm.data == .conditional) : (arm = arm.data.conditional.no.?) arm.end_offset = @intCast(self.previous_end);
                    }
                    lhs = first;
                    chain = null;
                    limit = min;
                    continue;
                }
                break;
            }
            const token = try self.advance();
            const op = token.value;
            if (prec == 3) {
                const old = self.no_in;
                self.no_in = false;
                const yes = try self.expr(2);
                self.no_in = old;
                const alternative = self.t.loc.offset;
                try self.expect(":");
                const arm = try self.node(token.loc, .{ .conditional = .{ .alternative = alternative, .condition = lhs, .yes = yes, .no = null } });
                if (chain == null) chain = arm else tail.data.conditional.no = arm;
                tail = arm;
                limit = 2;
                lhs = try self.initialOperand(limit);
                continue;
            }
            if (prec == 15 and lhs.data == .unary and !oneOf(lhs.data.unary.op, &.{ "++", "--" }))
                return self.fail("Parenthesize the unary operand of exponentiation");
            const rhs = try self.expr(if (prec == 2 or prec == 15) prec else prec + 1);
            if (invalidMix(lhs, op) or invalidMix(rhs, op)) return self.fail("Cannot mix ?? with && or || without parentheses");
            const binary = ast.Binary{ .op = op, .left = lhs, .right = rhs };
            lhs = try self.node(token.loc, if (prec == 2) .{ .assign = binary } else .{ .binary = binary });
        }
        return lhs;
    }
};

test "nested templates, methods, arrows, ASI and precedence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: lex.Diagnostic = .{};
    const src =
        \\const f = (x, y = 2) => x + y ** 3 ** 2;
        \\class Child extends Parent { constructor() { super(); } get x() { return 2; } }
        \\const msg = `hi ${`world ${f(1)}`}`;
        \\function g() { return
        \\ 42 }
        \\for (const {key, value} of list) console.log(key, value)
    ;
    const p = try parse(arena.allocator(), src, &diag, false);
    try std.testing.expectEqual(5, p.body.len);
    const f = p.body[0].data.declaration.vars[0].init.?.data.function;
    try std.testing.expectEqualStrings("**", f.body.data.binary.right.data.binary.right.data.binary.op);
    try std.testing.expectEqual(2, p.body[3].data.fn_decl.body.data.block.len);
}

test "early syntax errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: lex.Diagnostic = .{};
    for ([_]Name{ "const a;", "x ?? y || z;", "throw\n5", "3.0n", "function f(a) {", "-2**3", "return 1" }) |src|
        try std.testing.expectError(error.SyntaxError, parse(arena.allocator(), src, &diag, false));
}

test "direct eval sites belong to the innermost parameter list or function body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: lex.Diagnostic = .{};
    const src =
        \\function text(){ /* eval('x') */ let evaluate="eval";return "\u1234" }
        \\function nested(){function inner(){ return eval("x") } return x=>eval("y") }
        \\function indirect(){eval?.("a");(0,eval)("b"); obj.eval("c");new eval("d")}
        \\function escaped(){ (e\u0076al)("x") }
        \\function method(){return {[eval("x")](){return "eval"}}}
        \\function param(x=eval("y")){return x}
        \\const arrow=(a=eval("x"))=>a;
        \\const plain=(x)=>{return (a=eval("z"))=>a+x};
    ;
    const p = try parse(arena.allocator(), src, &diag, false);
    for ([_]bool{ false, false, false, true, true, true }, 0..) |want, i| {
        try std.testing.expectEqual(want, p.body[i].data.fn_decl.direct_eval);
    }
    try std.testing.expect(p.body[1].data.fn_decl.body.data.block[0].data.fn_decl.direct_eval);
    try std.testing.expect(p.body[6].data.declaration.vars[0].init.?.data.function.direct_eval);
    try std.testing.expect(!p.body[7].data.declaration.vars[0].init.?.data.function.direct_eval);
}
