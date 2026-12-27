//! Acceptance and rejection checks for tc39/test262-parser-tests. These
//! sources are parser inputs only. Never run the programs or link modules.
const std = @import("std");
const bubali = @import("bubali");
const Name = []const u8;

fn accepted(vm: *bubali.Engine, source: Name, path: Name) !bool {
    const module = std.mem.endsWith(u8, path, ".module.js");
    _ = (if (module) vm.compileModule(source, path) else vm.compile(source, path)) catch |err| {
        if (err == error.SyntaxError) return false;
        return err;
    };
    return true;
}

// Parentheses and source spans are intentionally different between the
// original and explicit programs. Compare structure, not pointer identity.
fn same(x: anytype, y: @TypeOf(x)) bool {
    const T = @TypeOf(x);
    if (T == Name) return std.mem.eql(u8, x, y);
    if (T == *bubali.syntax.ast.Node) return same(x.unwrap().data, y.unwrap().data);
    switch (@typeInfo(T)) {
        .void => return true,
        .pointer => |p| {
            if (p.size == .one) return same(x.*, y.*);
            if (x.len != y.len) return false;
            for (x, y) |a, b| if (!same(a, b)) return false;
            return true;
        },
        .optional => return if (x) |v| y != null and same(v, y.?) else y == null,
        .@"union" => {
            if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
            return switch (x) {
                inline else => |payload, tag| same(payload, @field(y, @tagName(tag))),
            };
        },
        .@"struct" => {
            inline for (@typeInfo(T).@"struct".field_names) |field| {
                // Source offsets of case clauses and class field initializers.
                if (comptime std.mem.endsWith(u8, field, "range") and @FieldType(T, field) == [2]u32) continue;
                // Where a function starts, and the context for parsing it again.
                if (comptime T == bubali.syntax.ast.Function and (std.mem.eql(u8, field, "start") or std.mem.eql(u8, field, "context"))) continue;
                if (comptime (T == bubali.syntax.ast.Function or T == bubali.syntax.ast.Class) and std.mem.eql(u8, field, "source")) continue;
                if (!same(@field(x, field), @field(y, field))) return false;
            }
            return true;
        },
        else => return x == y,
    }
}

fn equivalent(a: std.mem.Allocator, first: Name, second: Name, path: Name) !bool {
    var diagnostic = bubali.syntax.Diagnostic{};
    const goal: bubali.syntax.Goal = if (std.mem.endsWith(u8, path, ".module.js")) .module else .script;
    const left = try bubali.syntax.parse(a, first, goal, &diagnostic);
    const right = try bubali.syntax.parse(a, second, goal, &diagnostic);
    return same(left, right);
}

fn control(a: std.mem.Allocator, io: std.Io, d8: Name, file: Name) !bool {
    // d8's module loader can link and execute imports despite --parse-only.
    // Use the control exclusively for standalone, non-module scripts.
    if (std.mem.endsWith(u8, file, ".module.js")) return false;
    const result = try std.process.run(a, io, .{ .argv = &.{ d8, "--parse-only", file } });
    return result.term.success();
}

fn compareTrees(a: std.mem.Allocator, io: std.Io, d8: Name, acorn: Name, dir: Name, path: Name) !bool {
    const first = try std.fs.path.join(a, &.{ dir, "pass", path });
    const second = try std.fs.path.join(a, &.{ dir, "pass-explicit", path });
    const result = try std.process.run(a, io, .{ .argv = &.{ d8, acorn, "-e", @embedFile("compare_trees.js"), "--", first, second } });
    if (!result.term.success()) {
        std.debug.print("{s}\n{s}\n", .{ result.stdout, result.stderr });
        return error.ReferenceParser;
    }
    return std.mem.eql(u8, std.mem.trim(u8, result.stdout, " \r\n"), "different");
}

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2 or args.len > 4) {
        std.debug.print("Usage: zig build parser-tests -- PATH_TO_PARSER_TESTS [D8 [ACORN_JS]]\n", .{});
        return 2;
    }
    const root = try std.Io.Dir.cwd().openDir(io, args[1], .{});
    defer root.close(io);
    var total: usize = 0;
    var mismatches: usize = 0;
    var accepted_by_d8: usize = 0;
    var tree_count: usize = 0;
    var tree_failures: usize = 0;
    var different_in_acorn: usize = 0;
    const originals = try root.openDir(io, "pass", .{});
    defer originals.close(io);
    for ([_]Name{ "pass", "pass-explicit", "early", "fail" }, 0..) |group, index| {
        const want = index < 2;
        const dir = try root.openDir(io, group, .{ .iterate = true });
        defer dir.close(io);
        var files: std.ArrayList(Name) = .empty;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".js")) try files.append(a, try a.dupe(u8, entry.name));
        }
        if (files.items.len == 0) return error.NoTests;
        std.mem.sort(Name, files.items, {}, struct {
            fn less(_: void, x: Name, y: Name) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        // Reuse one initialized engine within a group. Compilation creates
        // no script bindings. All module names within a group are unique.
        var vm = try bubali.Engine.init(std.heap.smp_allocator, .{ .jit = .off });
        defer vm.deinit();
        var failed: usize = 0;
        for (files.items) |path| {
            const source = try dir.readFileAlloc(io, path, a, .limited(32 * 1024 * 1024));
            const ok = try accepted(&vm, source, path);
            if (ok != want) {
                const shared = ok and args.len >= 3 and try control(a, io, args[2], try std.fs.path.join(a, &.{ args[1], group, path }));
                std.debug.print("{s} {s}/{s} {s}\n", .{ if (shared) "D8_ALSO_ACCEPTS" else "FAIL", group, path, if (ok) "unexpected acceptance" else vm.diagnostic.message });
                failed += 1;
                if (shared) accepted_by_d8 += 1;
            } else if (index == 1) {
                const first = try originals.readFileAlloc(io, path, a, .limited(32 * 1024 * 1024));
                tree_count += 1;
                if (!try equivalent(a, first, source, path)) {
                    const changed = args.len == 4 and try compareTrees(a, io, args[2], args[3], args[1], path);
                    std.debug.print("{s} {s}\n", .{ if (changed) "ACORN_ALSO_DIFFERS" else "TREE", path });
                    tree_failures += 1;
                    if (changed) different_in_acorn += 1;
                }
            }
        }
        std.debug.print("{s} matched={d} total={d}\n", .{ group, files.items.len - failed, files.items.len });
        mismatches += failed;
        total += files.items.len;
    }
    std.debug.print("TC39 Parser Tests matched={d} total={d} differences={d}\n", .{ total - mismatches, total, mismatches });
    std.debug.print("AST matched={d} pairs={d} differences={d} acorn_also_differs={d} d8_also_accepts={d}\n", .{ tree_count - tree_failures, tree_count, tree_failures, different_in_acorn, accepted_by_d8 });
    return @intFromBool(mismatches != accepted_by_d8 or tree_failures != different_in_acorn);
}
