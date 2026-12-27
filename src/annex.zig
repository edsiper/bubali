//! Web-compatible block function declarations (Annex B). A declaration
//! can also introduce a var binding if replacing it with a var would not
//! collide with any enclosing lexical scope. The compiler checks the
//! remaining function, global and eval environment constraints.
const std = @import("std");
const ast = @import("ast.zig");
const eq = @import("text.zig").eq;
const Node = ast.Node;
const Name = ast.Name;

pub fn unlabel(n: *Node) *Node {
    var stmt = n;
    while (stmt.data == .label) stmt = stmt.data.label.body;
    return stmt;
}

fn declares(stmt: *Node, name: Name, d8: bool) bool {
    const n = unlabel(stmt);
    return switch (n.data) {
        .declaration, .class_decl => binds(n, name),
        .fn_decl => !d8 and binds(n, name),
        else => false,
    };
}

fn binds(n: *Node, name: Name) bool {
    switch (n.data) {
        .id => |id| return eq(id, name),
        .array => |items| for (items) |item| {
            if (binds(item, name)) return true;
        },
        .object => |props| for (props) |p| {
            if (binds(p.value, name)) return true;
        },
        .spread => |item| return binds(item.operand, name),
        .assign => |pair| return binds(pair.left, name),
        .declaration => |d| if (d.kind != .variable) {
            for (d.vars) |v| if (binds(v.target, name)) return true;
        },
        .class_decl => |c| return eq(c.name, name),
        .fn_decl => |f| return eq(f.name, name),
        else => {},
    }
    return false;
}

const Scope = struct {
    outer: ?*const Scope,
    node: *Node,

    fn blocks(s: ?*const Scope, name: Name, d8: bool) bool {
        var current = s;
        while (current) |p| : (current = p.outer) switch (p.node.data) {
            .block => |items| for (items) |item| {
                if (declares(item, name, d8)) return true;
            },
            .selection => |sel| for (sel.cases) |case| {
                for (case.body) |item| if (declares(item, name, d8)) return true;
            },
            else => if (binds(p.node, name)) return true,
        };
        return false;
    }
};

const Pass = struct {
    a: std.mem.Allocator,
    candidates: std.ArrayList(*Node) = .empty,
    d8: bool,

    fn list(self: *Pass, scope: *const Scope, items: ast.Nodes) error{OutOfMemory}!void {
        for (items) |stmt| {
            const n = unlabel(stmt);
            if (n.data == .fn_decl) {
                const f = n.data.fn_decl;
                if (!f.generator and !f.async_fn and !Scope.blocks(scope.outer, f.name, self.d8))
                    try self.candidates.append(self.a, n);
            } else try self.visit(scope, n);
        }
    }

    fn visit(self: *Pass, outer: ?*const Scope, n: *Node) error{OutOfMemory}!void {
        switch (n.data) {
            .block => |items| try self.list(&.{ .outer = outer, .node = n }, items),
            .selection => |s| for (s.cases) |case| try self.list(&.{ .outer = outer, .node = n }, case.body),
            .loop => |l| try self.visit(if (l.init) |init| &.{ .outer = outer, .node = init } else outer, l.body),
            .for_each => |l| try self.visit(&.{ .outer = outer, .node = l.target }, l.body),
            .with => |w| try self.visit(outer, w.body),
            .label => |l| try self.visit(outer, l.body),
            .branch => |b| {
                try self.visit(outer, b.yes);
                if (b.no) |no| try self.visit(outer, no);
            },
            .attempt => |t| {
                try self.visit(outer, t.body);
                if (t.handler) |h| {
                    // A simple catch identifier allows var redeclaration.
                    if (t.binding != null and t.binding.?.data != .id)
                        try self.visit(&.{ .outer = outer, .node = t.binding.? }, h)
                    else
                        try self.visit(outer, h);
                }
                if (t.finalizer) |f| try self.visit(outer, f);
            },
            else => {},
        }
    }
};

pub fn candidates(a: std.mem.Allocator, nodes: ast.Nodes, d8: bool) !ast.Nodes {
    var pass = Pass{ .a = a, .d8 = d8 };
    for (nodes) |n| try pass.visit(null, n);
    return pass.candidates.items;
}
