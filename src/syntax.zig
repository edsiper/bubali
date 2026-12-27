//! Parse a source text into an arena-owned syntax tree without creating an
//! engine, resolving imports or running code. Compilation applies additional
//! static semantics such as declaration conflicts and invalid jump targets.
//! Keep the input bytes alive with the arena for the lifetime of the tree.
const std = @import("std");
const parser = @import("parser.zig");
const lex = @import("lexer.zig");
const record = @import("module_record.zig");
pub const ast = @import("ast.zig");
pub const Diagnostic = lex.Diagnostic;
pub const Goal = enum { script, strict_script, module };

pub const Request = struct {
    path: ast.Name,
    phase: record.Phase,
    type: ?ast.Name,
    unsupported: bool,
};
pub const Tree = struct {
    program: ast.Program,
    requests: []const Request = &.{},
    imports: []const record.Import = &.{},
    exports: []const record.Export = &.{},
};

pub fn parse(a: std.mem.Allocator, source: ast.Name, goal: Goal, diagnostic: *Diagnostic) lex.Error!Tree {
    diagnostic.* = .{};
    if (goal != .module) return .{ .program = try parser.parse(a, source, diagnostic, goal == .strict_script) };
    var data = record.Module{ .filename = "" };
    const body = try parser.parseModule(a, source, diagnostic, &data, .{ .lazy = false });
    const requests = try a.alloc(Request, data.requests.items.len);
    for (requests, data.requests.items) |*request, in| {
        request.* = .{ .path = in.path, .phase = in.phase, .type = in.type, .unsupported = in.unsupported };
    }
    return .{ .program = .{ .body = body, .strict = true }, .requests = requests, .imports = data.imports.items, .exports = data.exports.items };
}

test "a module syntax tree exposes phase and re-export information before linking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diagnostic = Diagnostic{};
    const tree = try parse(arena.allocator(),
        \\import source mod from "./demo.wasm";
        \\export {x as value} from "pkg";
        \\export function f(a){return a*3+1}
    , .module, &diagnostic);
    try std.testing.expectEqual(2, tree.requests.len);
    try std.testing.expectEqual(.source, tree.requests[0].phase);
    try std.testing.expectEqualStrings("mod", tree.imports[0].local);
    try std.testing.expectEqualStrings("value", tree.exports[0].name.?);
    try std.testing.expect(tree.program.strict);
}
