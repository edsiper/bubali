//! Section decoding for binary modules. Sections retain slices of one
//! immutable copy, so a caller may modify or detach the source buffer.
const std = @import("std");
const w = @import("types.zig");
const Reader = @import("reader.zig");
const validation = @import("validate.zig");
const E = w.DecodeError;
const Module = w.Module;
const Type = w.Type;

fn imports(m: *Module, r: *Reader) E!void {
    const a = m.a();
    const list = try a.alloc(w.Import, try r.count());
    var functions: std.ArrayList(u32) = .empty;
    var tables: std.ArrayList(w.Table) = .empty;
    var memories: std.ArrayList(w.Limits) = .empty;
    var globals: std.ArrayList(w.Global) = .empty;
    var tags: std.ArrayList(u32) = .empty;
    for (list) |*it| {
        const offset = r.base + r.pos;
        const module_name = try r.name();
        const name = try r.name();
        const kind = try r.external();
        const index = &m.imported[@backingInt(kind)];
        it.* = .{ .module = module_name, .name = name, .kind = kind, .index = index.*, .offset = @intCast(offset) };
        index.* += 1;
        switch (kind) {
            .function => try functions.append(a, try r.signatureIndex(m)),
            .table => try tables.append(a, try r.table()),
            .memory => try memories.append(a, try r.limits(true)),
            .global => try globals.append(a, .{ .kind = .{ .ty = try r.value(), .mutable = try r.mut() } }),
            .tag => try tags.append(a, try r.tag(m)),
        }
    }
    m.imports = list;
    m.func_types = functions.items;
    m.tables = tables.items;
    m.memories = memories.items;
    m.globals = globals.items;
    m.tags = tags.items;
}
fn definitions(m: *Module, r: *Reader, comptime T: type, field: *[]const T) E![]T {
    const n = try r.count();
    const offset = field.len;
    const list = try m.a().alloc(T, offset + n);
    @memcpy(list[0..offset], field.*);
    field.* = list;
    return list[offset..];
}
fn exports(m: *Module, r: *Reader) E!void {
    var seen: std.StringHashMapUnmanaged(u32) = .empty;
    const list = try m.a().alloc(w.Export, try r.count());
    for (list, 0..) |*it, position| {
        const start = r.pos;
        const name = try r.name();
        const kind = try r.external();
        const i = try r.namedIndex(m.count(kind), @tagName(kind));
        const first = try seen.getOrPut(m.a(), name);
        if (first.found_existing) {
            const other = list[first.value_ptr.*];
            var end = @min(name.len, 60);
            while (end < name.len and name[end] & 0xc0 == 0x80) end -= 1;
            return r.badAt(start + 1, "Duplicate export name '{s}{s}' for {s} {d} and {s} {d}", .{ name[0..end], if (end < name.len) "..." else "", @tagName(other.kind), other.index, @tagName(kind), i });
        }
        first.value_ptr.* = @intCast(position);
        if (kind == .function) m.declared[i] = true;
        it.* = .{ .name = name, .kind = kind, .index = i };
    }
    m.exports = list;
}
fn elements(m: *Module, r: *Reader) E!void {
    const a = m.a();
    const list = try a.alloc(w.Element, try r.boundedCount(10_000_000));
    for (list, 0..) |*it, segment| {
        const flags = try r.uint();
        if (flags > 7) return r.bad("element segment flags");
        it.* = .{ .values = &.{} };
        if (flags & 1 == 0) {
            it.mode = .active;
            it.table = if (flags & 2 != 0) try r.uint() else 0;
            if (it.table >= m.tables.len) return r.bad("unknown table");
            it.offset = try validation.constant(m, r, m.tables[it.table].limits.address());
        } else if (flags & 2 != 0) it.mode = .declarative;
        if (flags & 3 != 0) {
            if (flags & 4 != 0) it.ty = try r.reference() else if (try r.byte() != 0) return r.bad("element kind");
        }
        if (flags & 4 == 0) it.ty = Type.funcref.required();
        if (it.mode == .active and !m.accepts(m.tables[it.table].ty, it.ty)) return r.badAt(r.pos, "Element segment #{d} is not a subtype of referenced table #{d}", .{ segment, it.table });
        const values = try a.alloc(w.Expr, try r.boundedCount(10_000_000));
        for (values) |*v| {
            if (flags & 4 != 0) {
                v.* = try validation.constant(m, r, it.ty);
            } else {
                const i = try r.index(m.func_types.len);
                m.declared[i] = true;
                const expr = try a.alloc(w.Inst, 1);
                expr[0] = .{ .op = 0xd2, .a = i };
                v.* = expr;
            }
        }
        it.values = values;
    }
    m.elements = list;
}
fn data(m: *Module, r: *Reader) E!void {
    const list = try m.a().alloc(w.Data, try r.boundedCount(100_000));
    for (list) |*it| {
        const flags = try r.uint();
        if (flags > 2) return r.bad("data segment flags");
        it.* = .{ .bytes = &.{} };
        if (flags != 1) {
            const i = if (flags == 2) try r.uint() else 0;
            if (i >= m.memories.len) return r.bad("unknown memory");
            it.memory = i;
            it.offset = try validation.constant(m, r, m.memories[i].address());
        }
        it.bytes = try r.take(try r.uint());
    }
    m.data = list;
}
fn code(m: *Module, r: *Reader) E!void {
    const n = try r.count();
    if (n != m.func_types.len - m.importsOf(.function)) return r.bad("function and code length mismatch");
    const list = try m.a().alloc(w.Function, n);
    for (list, 0..) |*f, i| {
        var body = try r.chunk();
        if (body.bytes.len > 7654321) return r.bad("function body exceeds the WebAssembly limit");
        const index: u32 = @intCast(m.importsOf(.function) + i);
        f.* = validation.function(m, &body, m.signature(index)) catch |err| {
            r.diagnostic.function = index;
            return err;
        };
        f.index = index;
        try body.done();
    }
    m.functions = list;
}

pub fn decode(allocator: std.mem.Allocator, bytes: w.Name, diagnostic: *w.Diagnostic) E!*Module {
    return decodeVersion(allocator, bytes, diagnostic, .v3);
}
pub fn decodeVersion(allocator: std.mem.Allocator, bytes: w.Name, diagnostic: *w.Diagnostic, version: w.Version) E!*Module {
    const m = try allocator.create(Module);
    m.* = .{ .arena = .init(allocator), .source = &.{}, .version = version };
    errdefer m.deinit();
    const a = m.a();
    if (bytes.len > 1024 * 1024 * 1024) {
        diagnostic.* = .{ .message = "module is too large" };
        return error.InvalidModule;
    }
    m.source = try a.dupe(u8, bytes);
    var exceptions: w.ExceptionMode = .unset;
    var reader = Reader{ .bytes = m.source, .diagnostic = diagnostic, .version = version, .exceptions = if (version == .v8) &exceptions else null };
    for ([_]w.Name{ "\x00asm", "\x01\x00\x00\x00" }, 0..) |word, i| {
        const pos = reader.pos;
        if (reader.bytes.len - pos < 4) return reader.bad("expected 4 bytes, fell off end");
        const got = try reader.take(4);
        if (!std.mem.eql(u8, got, word)) return reader.badAt(pos, "expected {s}, found {x:0>2} {x:0>2} {x:0>2} {x:0>2}", .{
            if (i == 0) "magic word 00 61 73 6d" else "version 01 00 00 00", got[0], got[1], got[2], got[3],
        });
    }
    var custom: std.ArrayList(w.Custom) = .empty;
    var last: u8 = 0;
    while (!reader.eof()) {
        const id = try reader.byte();
        if (id == 14 and version == .v8) return reader.bad("unexpected section <StringRef> (unsupported experimental string references)");
        if (id > 13 or (id == 13 and version == .v2)) return reader.bad("unknown section code");
        var r = try reader.chunk();
        r.type_count = m.types.len;
        if (id == 0) {
            const name = try r.name();
            try custom.append(a, .{ .name = name, .bytes = r.bytes[r.pos..] });
            continue;
        }
        const order = ([_]u8{ 0, 1, 2, 3, 4, 5, 7, 8, 9, 10, 12, 13, 11, 6 })[id];
        if (order <= last) {
            const sections = [_]w.Name{ "Custom", "Type", "Import", "Function", "Table", "Memory", "Global", "Export", "Start", "Element", "Code", "Data", "DataCount", "Tag" };
            return reader.badAt(reader.pos, "unexpected section <{s}>", .{sections[id]});
        }
        if (last <= 3 and order > 3) {
            m.declared = try a.alloc(bool, m.func_types.len);
            @memset(m.declared, false);
        }
        last = order;
        switch (id) {
            1 => try @import("signatures.zig").decode(m, &r),
            2 => try imports(m, &r),
            3 => for (try definitions(m, &r, u32, &m.func_types)) |*i| {
                i.* = try r.signatureIndex(m);
            },
            4 => for (try definitions(m, &r, w.Table, &m.tables)) |*t| {
                const init = try r.peek() == 0x40;
                if (init and version == .v2) return r.bad("unexpected table initializer");
                if (init) {
                    r.pos += 1;
                    if (try r.byte() != 0) return r.bad("invalid table initializer");
                }
                t.* = try r.table();
                if (init) t.init = try validation.constant(m, &r, t.ty) else if (!t.ty.nullable()) return r.bad("missing table initializer");
            },
            5 => for (try definitions(m, &r, w.Limits, &m.memories)) |*mem| {
                mem.* = try r.limits(true);
            },
            6 => {
                const globals = try definitions(m, &r, w.Global, &m.globals);
                const all = m.globals;
                for (globals, m.importsOf(.global)..) |*g, i| {
                    m.globals = all[0..i];
                    const ty = try r.value();
                    const mutable = try r.mut();
                    g.* = .{ .kind = .{ .ty = ty, .mutable = mutable }, .init = try validation.constant(m, &r, ty) };
                }
                m.globals = all;
            },
            7 => try exports(m, &r),
            8 => {
                const i = try r.namedIndex(m.func_types.len, "function");
                const sig = m.signature(i);
                if (sig.params.len != 0 or sig.results.len != 0) return r.bad("invalid start function");
                m.start = i;
            },
            9 => try elements(m, &r),
            10 => try code(m, &r),
            11 => try data(m, &r),
            12 => m.data_count = try r.uint(),
            13 => for (try definitions(m, &r, u32, &m.tags)) |*i| {
                i.* = try r.tag(m);
            },
            else => unreachable,
        }
        if (m.tables.len > 100_000 or m.memories.len > 100) return r.bad("too many tables or memories");
        if (version == .v2 and m.memories.len > 1) return r.bad("multiple memories");
        try r.done();
    }
    if (m.func_types.len != m.functions.len + m.importsOf(.function)) return reader.bad("missing code");
    if (m.data_count) |n| if (n != m.data.len) return reader.bad("incorrect data segment count");
    m.custom = custom.items;
    @import("names.zig").install(m);
    return m;
}
