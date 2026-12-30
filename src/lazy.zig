//! Scope analysis for functions whose bytecode is emitted on first entry.
//! Most functions in a large library never run. Emission is deferred when
//! one walk of the syntax tree can prove two things: the compiler would find
//! no early error, and which bindings of the enclosing functions it would
//! capture. Everything uncertain is Unsupported and compiled immediately, so
//! this file never has to report an error or decide an unusual scoping rule.
const std = @import("std");
const ast = @import("ast.zig");
const bc = @import("bytecode.zig");
const lex = @import("lexer.zig");
const annex = @import("annex.zig");
const Node = ast.Node;
const Name = []const u8;
const eq = @import("text.zig").eq;

/// Shorter functions cost about as much to analyze as to compile.
pub const min_source = 60;
/// A larger function is compiled at once. It is usually a module wrapper that
/// is about to run, and compiling it later means parsing it twice. The
/// functions inside it are still deferred.
pub const max_source = 64 * 1024;

/// Enough of the parser and compiler state to repeat the same compilation.
pub const Deferred = struct {
    /// First token to parse: an arrow function's start, or the opening
    /// parenthesis of any other function's parameters.
    start: lex.Loc,
    context: ast.Context,
    owner: bc.Kind,
    has_name: bool,
    named: bool,
    forbid_arguments: bool,
    text: Name,
    outer: []const Outer,
};

/// A captured binding, in the same order as the function's capture list.
pub const Outer = struct {
    ptr: [*]const u8,
    len: u32,
    lexical: bool,
    immutable: bool,
    immutable_module: bool,
    named_fn: bool,

    pub fn name(item: Outer) Name {
        return item.ptr[0..item.len];
    }
};

/// (function(){...})(...), or the same through call and apply.
pub fn immediate(c: *const ast.Call) bool {
    var n = c.callee.unwrap();
    if (n.data == .member) n = n.data.member.base.unwrap();
    return n.data == .function;
}

pub const Error = error{ Unsupported, OutOfMemory };

pub fn eligible(f: *const ast.Function, dialect: lex.Dialect) bool {
    if (!dialect.deferred() or f.source.len < min_source or f.source.len > max_source or f.direct_eval or f.field_init) return false;
    return switch (f.kind) {
        .function, .arrow, .method => true,
        else => false,
    };
}

/// Analyze a function as soon as it has been parsed. The enclosing functions
/// are not known yet, so an arrow function that depends on their kind keeps
/// its tree. The result uses the memory of the analysis.
pub fn summarize(a: std.mem.Allocator, f: *const ast.Function, dialect: lex.Dialect) error{OutOfMemory}!?ast.Summary {
    var analyzer = Analyzer{ .a = a, .dialect = dialect, .owner = .script, .forbid_arguments = false };
    analyzer.analyze(f, false) catch |err| switch (err) {
        error.Unsupported => return null,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .free = analyzer.free.keys(), .templates = analyzer.templates };
}

const Kind = enum { parameter, variable, function, lexical, catch_binding, self, arguments };
const none = std.math.maxInt(u32);
const Binding = struct { name: Name, previous: u32, depth: u32, kind: Kind };
const Flow = struct { parent: ?*const Flow, label: Name = "", loop: bool = false, selection: bool = false };

pub const Analyzer = struct {
    a: std.mem.Allocator,
    dialect: lex.Dialect,
    owner: bc.Kind,
    forbid_arguments: bool,
    strict: bool = false,
    templates: bool = false,
    /// Names not declared by the function, in the order of their first use.
    free: std.StringArrayHashMapUnmanaged(void) = .empty,
    bindings: std.ArrayList(Binding) = .empty,
    names: std.StringHashMapUnmanaged(u32) = .empty,
    /// The first binding and the depth of the innermost function.
    base: u32 = 0,
    root: u32 = 0,
    depth: u32 = 0,
    nesting: u32 = 0,
    nodes: u32 = 0,
    flow: ?*const Flow = null,

    pub fn analyze(self: *Analyzer, f: *const ast.Function, named: bool) Error!void {
        return self.function(f, named);
    }

    fn enter(self: *Analyzer) u32 {
        self.depth += 1;
        return @intCast(self.bindings.items.len);
    }

    fn leave(self: *Analyzer, mark: u32) void {
        self.depth -= 1;
        while (self.bindings.items.len > mark) {
            const b = self.bindings.pop().?;
            self.names.getPtr(b.name).?.* = b.previous;
        }
    }

    fn lookup(self: *const Analyzer, name: Name) ?Binding {
        const i = self.names.get(name) orelse return null;
        return if (i == none) null else self.bindings.items[i];
    }

    fn declare(self: *Analyzer, name: Name, kind: Kind) Error!void {
        if (eq(name, "this") or (self.strict and (eq(name, "eval") or eq(name, "arguments")) and kind != .arguments)) return error.Unsupported;
        const entry = try self.names.getOrPut(self.a, name);
        if (!entry.found_existing) entry.value_ptr.* = none;
        if (entry.value_ptr.* != none and entry.value_ptr.* >= self.base) {
            const old = self.bindings.items[entry.value_ptr.*];
            // A catch parameter conflicts with declarations of its block.
            if (old.kind == .catch_binding and old.depth + 1 >= self.depth) return error.Unsupported;
            if (old.depth == self.depth and old.kind != .self and old.kind != .arguments) {
                const hoisted = kind == .variable or kind == .function;
                if (!hoisted or (old.kind != .variable and old.kind != .function and old.kind != .parameter)) return error.Unsupported;
                return;
            }
        }
        try self.bindings.append(self.a, .{ .name = name, .previous = entry.value_ptr.*, .depth = self.depth, .kind = kind });
        entry.value_ptr.* = @intCast(self.bindings.items.len - 1);
    }

    fn declarePattern(self: *Analyzer, n: *Node, kind: Kind) Error!void {
        switch (n.data) {
            .id => |id| try self.declare(id, kind),
            .object => |props| for (props) |p| try self.declarePattern(p.value, kind),
            .array => |items| for (items) |item| try self.declarePattern(item, kind),
            .spread => |item| try self.declarePattern(item.operand, kind),
            .assign => |pair| {
                if (!eq(pair.op, "=")) return error.Unsupported;
                try self.declarePattern(pair.left, kind);
            },
            .hole => {},
            else => return error.Unsupported,
        }
    }

    fn resolve(self: *Analyzer, name: Name) Error!void {
        if (eq(name, "this")) return;
        if (self.forbid_arguments and eq(name, "arguments")) return error.Unsupported;
        if (self.lookup(name) == null) try self.free.put(self.a, name, {});
    }

    /// Whether an assignment target or tag belongs to an optional chain.
    fn optional(node: *Node) bool {
        var n = node.unwrap();
        while (true) switch (n.data) {
            .member => |m| {
                if (m.optional) return true;
                n = m.base.unwrap();
            },
            .call => |c| {
                if (c.optional) return true;
                n = c.callee.unwrap();
            },
            else => return false,
        };
    }

    fn target(self: *Analyzer, node: *Node) Error!void {
        const n = node.unwrap();
        switch (n.data) {
            .id => |id| {
                if (eq(id, "this") or (self.strict and (eq(id, "eval") or eq(id, "arguments")))) return error.Unsupported;
                try self.resolve(id);
            },
            .member => {
                if (optional(n)) return error.Unsupported;
                try self.expression(n);
            },
            else => return error.Unsupported,
        }
    }

    /// Declared names are already in scope, so initialization and assignment
    /// visit the same nested expressions.
    fn pattern(self: *Analyzer, n: *Node) Error!void {
        switch (n.data) {
            .assign => |pair| {
                if (!eq(pair.op, "=")) return error.Unsupported;
                try self.pattern(pair.left);
                try self.expression(pair.right);
            },
            .object => |props| for (props, 0..) |p, i| {
                if (p.spread != .none) {
                    if (i + 1 != props.len or p.spread == .trailing_comma or p.value.data == .assign) return error.Unsupported;
                } else {
                    if (p.kind != .normal or p.key.data == .private_name) return error.Unsupported;
                    try self.expression(p.key);
                }
                try self.pattern(p.value);
            },
            .array => |items| for (items, 0..) |item, i| switch (item.data) {
                .hole => {},
                .spread => |rest| {
                    if (i + 1 != items.len or rest.trailing_comma or rest.operand.data == .assign) return error.Unsupported;
                    try self.pattern(rest.operand);
                },
                else => try self.pattern(item),
            },
            else => try self.target(n),
        }
    }

    fn function(self: *Analyzer, f: *const ast.Function, named: bool) Error!void {
        if (f.direct_eval) return error.Unsupported;
        if (f.summary) |s| {
            self.templates = self.templates or s.templates;
            for (s.free) |name| if (!named or !eq(name, f.name)) try self.resolve(name);
            return;
        }
        const saved = .{ self.owner, self.forbid_arguments, self.strict, self.base, self.root, self.flow };
        defer self.owner, self.forbid_arguments, self.strict, self.base, self.root, self.flow = saved;
        const arrow = f.kind == .arrow;
        if (!arrow) self.owner = f.kind;
        self.forbid_arguments = f.field_init or (arrow and self.forbid_arguments);
        self.strict = f.strict;
        self.flow = null;
        const mark = self.enter();
        defer self.leave(mark);
        self.base = mark;
        self.root = self.depth;
        if (named and f.name.len != 0) try self.declare(f.name, .self);
        for (f.params) |param| try self.declarePattern(param, .parameter);
        if (!arrow) {
            var shadowed = false;
            for (self.bindings.items[mark..]) |b| shadowed = shadowed or eq(b.name, "arguments");
            if (!shadowed) try self.declare("arguments", .arguments);
        }
        // Default values cannot see the variables of the body.
        for (f.params) |param| try self.pattern(if (param.data == .spread) param.data.spread.operand else param);
        if (f.body.data == .block) try self.statements(f.body.data.block, true) else try self.expression(f.body);
    }

    fn hoist(self: *Analyzer, n: *Node) Error!void {
        switch (n.data) {
            .declaration => |d| if (d.kind == .variable) {
                for (d.vars) |v| try self.declarePattern(v.target, .variable);
            },
            .block => |items| for (items) |item| try self.hoist(item),
            .loop => |l| {
                if (l.init) |init| try self.hoist(init);
                try self.hoist(l.body);
            },
            .for_each => |l| {
                try self.hoist(l.target);
                try self.hoist(l.body);
            },
            .label => |label| try self.hoist(label.body),
            .branch => |b| {
                try self.hoist(b.yes);
                if (b.no) |other| try self.hoist(other);
            },
            .selection => |s| for (s.cases) |case| {
                for (case.body) |item| try self.hoist(item);
            },
            .attempt => |t| {
                try self.hoist(t.body);
                if (t.handler) |h| try self.hoist(h);
                if (t.finalizer) |f| try self.hoist(f);
            },
            else => {},
        }
    }

    fn predeclare(self: *Analyzer, stmt: *Node) Error!void {
        const n = annex.unlabel(stmt);
        switch (n.data) {
            .declaration => |d| {
                if (d.disposal != .none) return error.Unsupported;
                if (d.kind != .variable) for (d.vars) |v| try self.declarePattern(v.target, .lexical);
            },
            .fn_decl => |f| {
                const block = self.depth != self.root;
                // Legacy block functions can also create a variable.
                if (n != stmt or (block and !self.strict)) return error.Unsupported;
                try self.declare(f.name, if (block) .lexical else .function);
            },
            .class_decl => |c| try self.declare(c.name, .lexical),
            else => {},
        }
    }

    fn statements(self: *Analyzer, nodes: ast.Nodes, root: bool) Error!void {
        const mark: u32 = if (root) 0 else self.enter();
        defer if (!root) self.leave(mark);
        if (root) for (nodes) |n| try self.hoist(n);
        for (nodes) |n| try self.predeclare(n);
        for (nodes) |n| try self.statement(n);
    }

    /// A var may not cross a lexical binding of an enclosing block.
    fn checkVar(self: *Analyzer, n: *Node) Error!void {
        switch (n.data) {
            .id => |id| {
                var i = self.names.get(id) orelse none;
                while (i != none and i >= self.base) {
                    const b = self.bindings.items[i];
                    if (b.kind == .lexical or b.kind == .catch_binding) return error.Unsupported;
                    i = b.previous;
                }
            },
            .array => |items| for (items) |item| try self.checkVar(item),
            .object => |props| for (props) |p| try self.checkVar(p.value),
            .spread => |rest| try self.checkVar(rest.operand),
            .assign => |pair| try self.checkVar(pair.left),
            else => {},
        }
    }

    fn descend(self: *Analyzer) Error!void {
        self.nesting += 1;
        self.nodes += 1;
        // The compiler limits nesting and registers. Stay far below both.
        if (self.nesting > 200 or self.nodes > 100_000) return error.Unsupported;
    }

    fn statement(self: *Analyzer, n: *Node) Error!void {
        const outer_nodes = self.nodes;
        self.nodes = 0;
        defer self.nodes = outer_nodes;
        try self.descend();
        defer self.nesting -= 1;
        switch (n.data) {
            .empty => {},
            .block => |nodes| try self.statements(nodes, false),
            .expression => |expr| try self.expression(expr),
            .declaration => |d| {
                if (d.disposal != .none) return error.Unsupported;
                for (d.vars) |v| {
                    if (d.kind == .variable) try self.checkVar(v.target);
                    if (d.kind == .variable and v.init == null) continue;
                    try self.pattern(v.target);
                    if (v.init) |init| try self.expression(init);
                }
            },
            .fn_decl => |f| try self.function(f, false),
            .class_decl => |c| try self.class(c),
            .branch => |b| {
                try self.expression(b.condition);
                try self.statement(b.yes);
                if (b.no) |other| try self.statement(other);
            },
            .loop => |l| {
                const mark = self.enter();
                defer self.leave(mark);
                const flow = Flow{ .parent = self.flow, .loop = true };
                self.flow = &flow;
                defer self.flow = flow.parent;
                if (l.init) |init| {
                    if (init.data == .declaration) {
                        try self.predeclare(init);
                        try self.statement(init);
                    } else try self.expression(init);
                }
                if (l.condition) |condition| try self.expression(condition);
                if (l.update) |update| try self.expression(update);
                try self.statement(l.body);
            },
            .for_each => |l| {
                const mark = self.enter();
                defer self.leave(mark);
                const flow = Flow{ .parent = self.flow, .loop = true };
                self.flow = &flow;
                defer self.flow = flow.parent;
                if (l.target.data == .declaration) {
                    const d = l.target.data.declaration;
                    try self.predeclare(l.target);
                    if (d.kind == .variable) try self.checkVar(d.vars[0].target);
                    if (d.vars[0].init) |init| try self.expression(init);
                    try self.pattern(d.vars[0].target);
                } else try self.pattern(l.target);
                try self.expression(l.source);
                try self.statement(l.body);
            },
            .selection => |s| {
                try self.expression(s.value);
                const mark = self.enter();
                defer self.leave(mark);
                const flow = Flow{ .parent = self.flow, .selection = true };
                self.flow = &flow;
                defer self.flow = flow.parent;
                for (s.cases) |case| for (case.body) |item| try self.predeclare(item);
                for (s.cases) |case| {
                    if (case.condition) |condition| try self.expression(condition);
                    for (case.body) |item| try self.statement(item);
                }
            },
            .label => |l| {
                var cursor = self.flow;
                while (cursor) |item| : (cursor = item.parent) if (eq(item.label, l.name)) return error.Unsupported;
                const body = annex.unlabel(l.body);
                const flow = Flow{ .parent = self.flow, .label = l.name, .loop = body.data == .loop or body.data == .for_each };
                self.flow = &flow;
                defer self.flow = flow.parent;
                try self.statement(l.body);
            },
            .jump => |j| {
                var cursor = self.flow;
                while (cursor) |item| : (cursor = item.parent) {
                    if (j.is_continue and !item.loop) continue;
                    if (eq(item.label, j.label) and (j.label.len != 0 or item.loop or item.selection)) return;
                }
                return error.Unsupported;
            },
            .attempt => |t| {
                try self.statement(t.body);
                if (t.handler) |handler| {
                    const mark = self.enter();
                    defer self.leave(mark);
                    if (t.binding) |binding| {
                        try self.declarePattern(binding, .catch_binding);
                        try self.pattern(binding);
                    }
                    try self.statement(handler);
                }
                if (t.finalizer) |finalizer| try self.statement(finalizer);
            },
            .throw => |expr| try self.expression(expr),
            .ret => |expr| if (expr) |value| try self.expression(value),
            else => return error.Unsupported,
        }
    }

    fn property(self: *Analyzer, p: ast.Property) Error!void {
        switch (p.value.data) {
            .function => |f| try self.function(f, f.kind == .function),
            else => try self.expression(p.value),
        }
    }

    fn class(self: *Analyzer, c: *const ast.Class) Error!void {
        if (c.decorators.len != 0) return error.Unsupported;
        const strict = self.strict;
        self.strict = true;
        defer self.strict = strict;
        const mark = self.enter();
        defer self.leave(mark);
        if (c.name.len != 0) try self.declare(c.name, .lexical);
        if (c.base) |base| try self.expression(base);
        for (c.members) |p| {
            if (p.auto_accessor or p.decorators.len != 0) return error.Unsupported;
            if (p.key.data != .private_name) continue;
            const name = p.key.data.private_name;
            for (self.bindings.items[mark..]) |b| {
                if (eq(b.name, name)) break;
            } else try self.declare(name, .lexical);
        }
        for (c.members) |p| {
            if (!p.static_block and p.key.data != .private_name) try self.expression(p.key);
            if (p.field or p.static_block) {
                // The compiler wraps each initializer in its own method.
                try self.function(&.{ .name = "", .kind = .method, .params = &.{}, .body = p.value, .strict = true, .field_init = true }, false);
            } else try self.property(p);
        }
    }

    fn all(self: *Analyzer, nodes: ast.Nodes) Error!void {
        for (nodes) |n| switch (n.data) {
            .spread => |s| try self.expression(s.operand),
            else => try self.expression(n),
        };
    }

    fn expression(self: *Analyzer, node: *Node) Error!void {
        try self.descend();
        const outer = self.nesting - 1;
        defer self.nesting = outer;
        // Follow the last operand of long chains without recursion.
        var n = node;
        while (true) : (try self.descend()) switch (n.data) {
            .empty, .hole, .nil, .boolean, .number, .string, .bigint, .import_meta => return,
            .id => |id| return self.resolve(id),
            .private_name => |name| return self.resolve(name),
            .regexp => |re| {
                _ = @import("pattern.zig").compileWith(self.a, re.pattern, re.flags, self.dialect) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.Unsupported,
                };
                return;
            },
            .new_target => return if (self.owner == .script or self.owner == .module) error.Unsupported else {},
            .dynamic_import => |d| {
                try self.expression(d.specifier);
                n = d.options orelse return;
            },
            .group => |inner| n = inner,
            .array => |items| return self.all(items),
            .object => |props| {
                var proto = false;
                for (props) |p| {
                    if (p.spread != .none) {
                        try self.expression(p.value);
                        continue;
                    }
                    if (p.key.data == .private_name or (p.shorthand and p.value.data == .assign)) return error.Unsupported;
                    if (!p.computed and !p.shorthand and p.kind == .normal and p.key.data == .string and eq(p.key.data.string, "__proto__")) {
                        if (proto) return error.Unsupported;
                        proto = true;
                    }
                    try self.expression(p.key);
                    try self.property(p);
                }
                return;
            },
            .template => |t| {
                if (t.tag) |tag| {
                    if (optional(tag)) return error.Unsupported;
                    self.templates = true;
                    try self.expression(tag);
                }
                return self.all(t.parts);
            },
            .function => |f| return self.function(f, f.kind == .function),
            .class => |c| return self.class(c),
            .member => |m| {
                if (m.base.data == .super) {
                    switch (self.owner) {
                        .script, .module, .function => return error.Unsupported,
                        else => {},
                    }
                    if (m.key.data == .private_name) return error.Unsupported;
                } else try self.expression(m.base);
                if (m.key.data == .string) return;
                n = m.key;
            },
            .call => |c| {
                if (c.directEval()) return error.Unsupported;
                if (c.callee.data == .super) {
                    if (self.owner != .derived) return error.Unsupported;
                } else try self.expression(c.callee);
                return self.all(c.args);
            },
            .unary => |u| {
                const operand = u.operand.unwrap();
                if (eq(u.op, "++") or eq(u.op, "--")) return self.target(operand);
                if (eq(u.op, "delete")) switch (operand.data) {
                    .member => |m| if (m.key.data == .private_name) return error.Unsupported,
                    .id => |id| if (self.strict and !eq(id, "this")) return error.Unsupported,
                    else => {},
                };
                n = u.operand;
            },
            .binary => |b| {
                var first = b.left;
                try self.expression(b.right);
                while (first.data == .binary) : (first = first.data.binary.left) try self.expression(first.data.binary.right);
                n = first;
            },
            .assign => |pair| {
                if (eq(pair.op, "=") and (pair.left.data == .array or pair.left.data == .object)) {
                    try self.pattern(pair.left);
                } else try self.target(pair.left);
                n = pair.right;
            },
            .conditional => |b| {
                try self.expression(b.condition);
                try self.expression(b.yes);
                n = b.no.?;
            },
            else => return error.Unsupported,
        };
    }
};
