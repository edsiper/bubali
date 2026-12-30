//! Resolve lexical names, lift captured slots into shared cells and lower the
//! syntax tree to register bytecode. Both execution tiers use these exact
//! register numbers and exception targets.
const std = @import("std");
const ast = @import("ast.zig");
const annex = @import("annex.zig");
const lex = @import("lexer.zig");
const lazy = @import("lazy.zig");
const parser = @import("parser.zig");
const SyntaxArena = @import("syntax_arena.zig");
const bc = @import("bytecode.zig");
const arithmetic = @import("arithmetic.zig");
const text = @import("text.zig");
const eq = text.eq;
const Error = lex.Error;
const Allocator = std.mem.Allocator;
const Node = ast.Node;
const Name = ast.Name;
const Reg = bc.Index;
const none = bc.none;
const V = bc.Value;
const Inst = bc.Inst;
const Op = bc.Op;
const Patches = std.ArrayList(Reg);
const coverage = @import("coverage.zig");
const GeneratorLayout = @import("generator_scopes.zig").Layout;

pub fn compile(a: Allocator, source: Name, filename: Name, diag: *lex.Diagnostic, strict: bool) Error!*bc.Code {
    return compileIn(a, a, source, filename, diag, strict, .{ .lazy = false });
}

pub fn compileIn(a: Allocator, out: Allocator, source: Name, filename: Name, diag: *lex.Diagnostic, strict: bool, dialect: lex.Dialect) Error!*bc.Code {
    return compileScript(a, out, source, filename, diag, strict, dialect, false, .v3);
}

pub fn compileScript(a: Allocator, out: Allocator, source: Name, filename: Name, diag: *lex.Diagnostic, strict: bool, dialect: lex.Dialect, repl: bool, layout: bc.Code.Layout) Error!*bc.Code {
    const program = try parser.parseEval(a, source, diag, strict, if (repl) .repl else .normal, dialect);
    var c = Compiler{ .dialect = dialect, .layout = layout, .track_smi = dialect.native_syntax and std.mem.find(u8, source, "IsSmi") != null, .a = a, .out = out, .source_text = source, .diag = diag, .filename = filename, .kind = .script, .strict = program.strict };
    try c.coverageEntry(source.len);
    try c.statements(program.body, true);
    try c.emit(.{ .op = .ret, .a = 0 });
    const code = try c.finish("<script>", source);
    code.repl = repl;
    code.async_fn = repl;
    return code;
}

pub fn compileDynamic(a: Allocator, out: Allocator, source: Name, params_end: usize, diag: *lex.Diagnostic, options: lex.Dialect, layout: bc.Code.Layout) Error!*bc.Code {
    // The caller asked for this function and will most likely run it.
    var dialect = options;
    dialect.lazy = false;
    const f = try parser.parseDynamic(a, source, diag, params_end, dialect);
    var c = Compiler{ .dialect = dialect, .layout = layout, .track_smi = dialect.native_syntax and std.mem.find(u8, source, "IsSmi") != null, .a = a, .out = out, .source_text = source, .diag = diag, .filename = "<Function>", .kind = .script, .strict = false };
    // "anonymous" is the visible name, never a lexically bound identifier.
    try c.coverageEntry(source.len);
    const reg = try c.closure(f, false, "");
    try c.emit(.{ .op = .ret, .a = reg });
    return c.finish("<script>", source);
}

/// Emit a function that was deferred. Nothing in the code object changes
/// unless this succeeds, so a failed allocation can be retried.
pub fn materialize(a: Allocator, out: Allocator, code: *bc.Code, diag: *lex.Diagnostic, dialect: lex.Dialect) Error!void {
    const site = code.deferred().?;
    const f = try parser.parseDeferred(a, code, diag, dialect);
    var c = Compiler{
        .layout = code.register_layout,
        .dialect = dialect,
        .track_smi = false,
        .a = a,
        .out = out,
        .source_text = site.text,
        .diag = diag,
        .filename = code.filename,
        .kind = f.kind,
        .forbid_arguments = f.kind == .arrow and site.forbid_arguments,
        .strict = f.strict,
        .module = code.module,
        .loc = f.body.loc,
        .async_generator = f.async_fn and f.generator,
        .outer = site,
    };
    try c.captures.appendSlice(a, code.captures);
    const fresh = try c.functionCode(f, site.named, if (site.has_name) "" else code.name);
    std.debug.assert(fresh.length == code.length and fresh.captures.len == code.captures.len and
        fresh.strict == code.strict and fresh.has_templates == code.has_templates);
    // Constructors and dialects that require debug metadata are eager.
    // A deferred function acquires its optional tables with its body.
    std.debug.assert(code.extra_tables == null);
    inline for (.{
        "regs",           "insts",         "positions",  "extra_tables", "constants",
        "keys",           "children",      "forward_pc", "forward_slot", "boxed",
        "has_tail_calls", "has_templates",
    }) |field| @field(code, field) = @field(fresh, field);
}

const Module = @import("module_record.zig").Module;

pub fn compileModule(a: Allocator, out: Allocator, source: Name, m: *Module, diag: *lex.Diagnostic, dialect: lex.Dialect, layout: bc.Code.Layout) Error!*bc.Code {
    const nodes = try parser.parseModule(a, source, diag, m, dialect);
    var c = Compiler{ .dialect = dialect, .layout = layout, .track_smi = dialect.native_syntax and std.mem.find(u8, source, "IsSmi") != null, .a = a, .out = out, .source_text = source, .diag = diag, .filename = m.filename, .kind = .module, .strict = true, .module = m };
    try c.coverageEntry(source.len);
    for (m.imports.items) |item| try c.declare(item.local, .constant);
    try c.statements(nodes, true);
    for (m.exports.items) |entry| if (entry.request == null and m.binding(entry.local.?) == null) return c.fail("Export refers to an undeclared name");
    try c.emit(.{ .op = .ret, .a = try c.literal(V.undef) });
    const code = try c.finish("<module>", source);
    for (code.insts) |ins| if (ins.op == .await_value) {
        code.async_fn = true;
        break;
    };
    try c.persistModule(m);
    m.code = code;
    return code;
}

pub fn compileEval(a: Allocator, out: Allocator, source: Name, filename: Name, diag: *lex.Diagnostic, strict: bool, site: *bc.EvalScope, options: lex.Dialect, layout: bc.Code.Layout) Error!*bc.Code {
    var dialect = options;
    dialect.lazy = false;
    const parsed = try parser.parseEval(a, source, diag, strict, if (site.owner != .script and site.owner != .module) .target else .normal, dialect);
    var c = Compiler{ .dialect = dialect, .layout = layout, .track_smi = dialect.native_syntax and std.mem.find(u8, source, "IsSmi") != null, .a = a, .out = out, .source_text = source, .diag = diag, .filename = filename, .kind = .script, .strict = parsed.strict, .eval_scope = site, .forbid_arguments = site.forbid_arguments };
    try c.coverageEntry(source.len);
    if (!parsed.strict) c.env_name = site.env;
    const base = c.next_reg;
    for (site.bindings, 0..) |binding, i| {
        const reg = try c.temp();
        std.debug.assert(reg == base + i);
        try c.addVar(.{ .name = binding.name, .kind = binding.kind, .depth = 0, .index = reg, .global = false, .eval_policy = binding.policy });
        while (c.boxed.items.len <= reg) try c.boxed.append(a, false);
        c.boxed.items[reg] = true;
        // The old snapshot format validates one instruction per binding.
        if (layout == .v2) {
            try c.emit(.{ .op = .eval_binding, .a = reg, .b = @intCast(i) });
        } else if ((i + 1) % 64 == 0) {
            // Still charge for walking the scope when the loads are batched.
            if (diag.meter) |meter| try meter.work(64 * 64);
        }
    }
    if (layout != .v2 and site.bindings.len != 0)
        try c.emit(.{ .op = .eval_binding, .a = base, .c = @intCast(site.bindings.len - 1) });
    c.depth = 1;
    try c.statements(parsed.body, true);
    try c.emit(.{ .op = .ret, .a = 0 });
    const code = try c.finish("<eval>", source);
    code.eval_mode = true;
    return code;
}

const Var = struct {
    name: Name,
    kind: bc.Binding,
    index: Reg,
    depth: u32,
    global: bool,
    previous: Reg = none,
    used: bool = false,
    catch_binding: bool = false,
    debug_index: Reg = none,
    allow_var: bool = false,
    implicit_args: bool = false,
    block_function: bool = false,
    eval_new: bool = false,
    eval_policy: @FieldType(bc.EvalBinding, "policy") = .outer,
};
const Reference = struct {
    kind: enum { local, up, global, property },
    index: Reg,
    key: Reg = none,
    convert_key: bool = false,
    // One-based constant index for a literal named property.
    literal_key: Reg = 0,
    binding_name: Name = "",
    resolved: Reg = 0,
    receiver: Reg = none,
    immutable: bool = false,
    immutable_module: bool = false,
    named_fn: bool = false,
    dynamic: Reg = none,
    dynamic_key: Reg = none,
};
const Flow = struct {
    parent: ?*Flow,
    label: Name,
    can_continue: bool,
    labeled_only: bool = false,
    loop_alias: bool = false,
    breaks: Patches = .empty,
    continues: Patches = .empty,
    finalizer: ?*Finally,
};
const Finally = struct {
    parent: ?*Finally,
    body: ?*Node = null,
    stack: Reg = none,
    iterator: Reg = none,
    asynchronous: bool = false,
    start: Reg = none,
    binding_count: usize,
    depth: u32,
    handler: Reg,
    flow: ?*Flow,
};

/// One reusable arena per active function depth. Nested compilers can
/// extend an ancestor's variable and capture tables, so those tables must
/// always be allocated by their owner. All levels are backed by the outer
/// syntax arena. A syntax error keeps its diagnostic storage until reset.
const Workspace = struct {
    arena: SyntaxArena,
    next: ?*Workspace = null,

    const retained = 256 * 1024;
};

const Compiler = struct {
    dialect: lex.Dialect,
    layout: bc.Code.Layout,
    // Only sources using the representation diagnostic need the shadow
    // register bank. This keeps tier-control tests on regular bytecode.
    track_smi: bool,
    a: Allocator,
    workspace: ?*Workspace = null,
    first_workspace: ?*Workspace = null,

    out: Allocator,
    source_text: Name,
    diag: *lex.Diagnostic,
    filename: Name,
    kind: bc.Kind,
    strict: bool,
    parent: ?*Compiler = null,
    module: ?*Module = null,
    eval_scope: ?*bc.EvalScope = null,
    env_name: Name = "",
    parameters: bool = false,
    separate_vars: bool = false,
    forbid_arguments: bool = false,
    async_generator: bool = false,
    debug_generator: bool = false,
    debug_body_depth: u32 = 0,
    debug_function: ?*const ast.Function = null,
    debug_range: [2]u32 = .{ 0, 0 },
    debug_locals: std.ArrayList(GeneratorLayout.Local) = .empty,
    counters: std.ArrayList(coverage.Span) = .empty,
    region_end: u32 = 0,
    loc: lex.Loc = .{},
    insts: std.ArrayList(Inst) = .empty,
    argument_reads: std.ArrayList(struct { load: Reg, get: Reg }) = .empty,
    positions: @import("positions.zig").Builder = .{},
    constants: std.ArrayList(V) = .empty,
    strings: std.StringHashMapUnmanaged(V) = .empty,
    class_plans: std.ArrayList([]const bc.ClassElement) = .empty,
    patterns: std.ArrayList(*const @import("pattern.zig").Program) = .empty,
    keys: std.ArrayList(Name) = .empty,
    literals: std.ArrayList(bc.Literal) = .empty,
    key_ids: std.StringHashMapUnmanaged(Reg) = .empty,
    children: std.ArrayList(*bc.Code) = .empty,
    vars: std.ArrayList(Var) = .empty,
    names: std.StringHashMapUnmanaged(Reg) = .empty,
    environments: std.ArrayList(Reg) = .empty,
    dynamic: bool = false,
    legacy_copies: std.AutoHashMapUnmanaged(*Node, void) = .empty,
    root_len: usize = 0,
    captures: std.ArrayList(bc.Capture) = .empty,
    boxed: std.ArrayList(bool) = .empty,
    next_reg: Reg = 3,
    max_reg: Reg = 3,
    depth: u32 = 0,
    expr_depth: u32 = 0,
    flow: ?*Flow = null,
    finalizer: ?*Finally = null,
    handler: Reg = none,
    /// Set instead of a parent while compiling a deferred function.
    outer: ?*const lazy.Deferred = null,
    // Deferred siblings never execute or collect feedback on this
    // instruction. Materialization replaces the whole slice before use.
    placeholder: ?[]Inst = null,
    /// A function expression that is called where it appears, and the
    /// arguments of that call. Deferring these would only parse them twice.
    immediate: ?*const ast.Call = null,

    fn nestedWorkspace(self: *Compiler) Error!*Workspace {
        const slot = if (self.workspace) |local| &local.next else &self.first_workspace;
        if (slot.*) |existing| {
            existing.arena.reset(Workspace.retained);
            return existing;
        }
        const base = if (self.workspace) |local| local.arena.arena.child_allocator else self.a;
        const nested = try base.create(Workspace);
        nested.* = .{ .arena = .init(base) };
        slot.* = nested;
        return nested;
    }

    fn fail(self: *Compiler, msg: Name) Error {
        return self.diag.fail(self.loc, msg);
    }

    // Retain source slices in place. Decoded names and cooked strings can
    // originate in parser scratch memory and must be copied before reset.
    fn keep(self: *const Compiler, name: Name) Error!Name {
        if (name.len == 0) return "";
        const offset = @intFromPtr(name.ptr) -% @intFromPtr(self.source_text.ptr);
        if (offset <= self.source_text.len and name.len <= self.source_text.len - offset) return name;
        return self.out.dupe(u8, name);
    }

    fn persistModule(self: *const Compiler, m: *Module) Error!void {
        inline for (.{ "requests", "imports", "exports", "bindings" }) |field| {
            const list = &@field(m, field);
            const items = try self.out.dupe(std.meta.Elem(@TypeOf(list.items)), list.items);
            list.* = .fromOwnedSlice(items);
            for (items) |*item| {
                const info = @typeInfo(@TypeOf(item.*)).@"struct";
                inline for (info.field_names, info.field_types) |key, T| {
                    if (T == Name) {
                        @field(item, key) = try self.keep(@field(item, key));
                    } else if (T == ?Name) {
                        if (@field(item, key)) |name| @field(item, key) = try self.keep(name);
                    }
                }
            }
        }
    }

    fn coverageEntry(self: *Compiler, end: usize) Error!void {
        if (self.dialect.coverage == .off) return;
        self.region_end = @intCast(end);
        try self.emit(.{ .op = .coverage, .a = 0 });
    }

    fn countRegion(self: *Compiler, start: u32, end: u32) Error!void {
        if (self.dialect.coverage != .block or start >= end) return;
        try self.counters.append(self.a, .{ .start = start, .end = end });
        try self.emit(.{ .op = .coverage, .a = @intCast(self.counters.items.len) });
    }

    fn finish(self: *Compiler, id: Name, source: Name) Error!*bc.Code {
        const a = self.out;
        // During materialization the original Code and capture list stay
        // live. Only this temporary copy may use the parser workspace.
        const record = if (self.outer == null) a else self.a;
        const code = try record.create(bc.Code);
        const insts = try a.dupe(Inst, self.insts.items);
        const keys = try a.alloc(Name, self.keys.items.len);
        for (keys, self.keys.items) |*key, name| key.* = try self.keep(name);
        const plans = try a.alloc([]const bc.ClassElement, self.class_plans.items.len);
        for (plans, self.class_plans.items) |*dest, plan| dest.* = try a.dupe(bc.ClassElement, plan);
        code.* = .{
            .register_layout = self.layout,
            .kind = self.kind,
            .module = self.module,
            .strict = self.strict,
            .name = try self.keep(id),
            .filename = self.filename,
            .source = try self.keep(source),
            .regs = if (self.track_smi) self.max_reg * 2 else self.max_reg,
            .insts = insts,
            .positions = .{ .compiled = try self.positions.finish(a) },
            .constants = try a.dupe(V, self.constants.items),
            .keys = keys,
            .children = try a.dupe(*bc.Code, self.children.items),
            .captures = try record.dupe(bc.Capture, self.captures.items),
            .boxed = try a.dupe(bool, self.boxed.items),
        };
        if (plans.len != 0 or self.patterns.items.len != 0 or self.literals.items.len != 0) {
            const data = try code.ensureTables(a);
            data.class_plans = plans;
            data.patterns = try a.dupe(*const @import("pattern.zig").Program, self.patterns.items);
            data.literals = try a.dupe(bc.Literal, self.literals.items);
        }
        if (self.dialect.native_syntax) {
            const info = try a.create(coverage.Function);
            const offset = @intFromPtr(source.ptr) -% @intFromPtr(self.source_text.ptr);
            const start: u32 = if (offset <= self.source_text.len) @intCast(offset) else 0;
            info.* = .{ .span = .{ .start = start, .end = start + @as(u32, @intCast(source.len)) }, .blocks = try a.dupe(coverage.Span, self.counters.items), .instrumented = self.dialect.coverage != .off, .block_counters = self.dialect.coverage == .block };
            code.coverage = info;
        }
        for (insts) |ins| if (ins.op == .template_object) {
            code.has_templates = true;
            break;
        };
        for (code.children) |child| if (child.has_templates) {
            code.has_templates = true;
            break;
        };
        return code;
    }

    fn reserve(self: *Compiler, count: usize) Error!Reg {
        if (count > 1_000_000 - self.next_reg) return self.fail("Too many registers");
        const first = self.next_reg;
        self.next_reg += @intCast(count);
        self.max_reg = @max(self.next_reg, self.max_reg);
        return first;
    }

    fn temp(self: *Compiler) Error!Reg {
        return self.reserve(1);
    }

    fn pc(self: *Compiler) Reg {
        return @intCast(self.insts.items.len);
    }

    fn emit(self: *Compiler, instruction: Inst) Error!void {
        if (self.diag.meter) |m| if (self.insts.items.len % 64 == 0) try m.work(64 * 64);
        // Diagnostic builds keep separate per-register representation
        // information. The actual JS value remains an IEEE double throughout.
        if (self.track_smi and @import("intrinsics.zig").tracks(instruction.op)) {
            try self.positions.emit(self.a, self.pc(), self.loc);
            try self.insts.append(self.a, .{ .op = .number_hint, .a = instruction.a, .b = instruction.b, .c = instruction.c, .d = @backingInt(instruction.op) });
        }
        var ins = instruction;
        if ((ins.op == .yield or ins.op == .await_value) and ins.suspensionPrefix() == 0) {
            // Iterator, resource and finally lowering may need several
            // registers on resumption. Everything above this mark is dead.
            ins.e |= self.next_reg << 1;
        }
        try self.positions.emit(self.a, self.pc(), self.loc);
        ins.flags.strict = self.strict;
        ins.handler = self.handler;
        try self.insts.append(self.a, ins);
        // A failed assignment must leave the old representation untouched.
        if (self.track_smi and (ins.op == .init_global or ins.op == .write_global)) {
            try self.positions.emit(self.a, self.pc(), self.loc);
            try self.insts.append(self.a, .{ .op = .number_hint, .a = ins.a, .b = ins.b, .d = @backingInt(ins.op) });
        }
    }

    fn jump(self: *Compiler, op: Op, cond: Reg) Error!Reg {
        const at = self.pc();
        try self.emit(.{ .op = op, .a = if (op == .jump) none else cond, .b = none });
        return at;
    }

    // Version 2 held these registers to the end of the enclosing
    // statement or function. Keep its numbering for restored frames.
    fn releaseTemps(self: *Compiler, mark: Reg) void {
        if (self.layout != .v2) self.next_reg = mark;
    }

    // The condition's temporary is dead on both outgoing edges. Do
    // not mark short-circuit expressions, whose value can still escape.
    fn testJump(self: *Compiler, op: Op, cond: Reg, start: ?Reg, mark: Reg) Error!Reg {
        const at = try self.jump(op, cond);
        const branch = &self.insts.items[at];
        branch.c = 1;
        if (start) |pc_start| {
            branch.d = pc_start + 1;
            branch.e = mark;
            self.next_reg = mark;
        }
        return at;
    }

    // A branch has no use for the value of the complete logical expression.
    // Link jumps through their unpatched target fields, sharing a destination
    // for all operands that can decide the result. Keep value-producing
    // expressions (including ??) on the usual expression path.
    fn testCondition(self: *Compiler, node: *Node, op: Op, exits: Reg) Error!Reg {
        const n = node.unwrap();
        const prev = self.loc;
        self.loc = n.loc;
        defer self.loc = prev;

        if (n.data == .unary and eq(n.data.unary.op, "!")) {
            self.expr_depth += 1;
            defer self.expr_depth -= 1;
            if (self.expr_depth > 512) return self.diag.exhaustedStack(self.loc);
            return self.testCondition(n.data.unary.operand, if (op == .if_false) .if_true else .if_false, exits);
        }
        if (n.data == .binary) {
            const op_name = n.data.binary.op;
            if (eq(op_name, "&&") or eq(op_name, "||")) {
                self.expr_depth += 1;
                defer self.expr_depth -= 1;
                if (self.expr_depth > 512) return self.diag.exhaustedStack(self.loc);
                const early = shortCircuit(op_name).?;
                // Walk the left spine iteratively, as in binary(). An
                // arbitrarily long run of one operator consumes one level.
                var first = n;
                var count: usize = 0;
                while (first.data == .binary and eq(first.data.binary.op, op_name)) {
                    count += 1;
                    first = first.data.binary.left;
                }
                var local: [8]*Node = undefined;
                const right = if (count <= local.len) local[0..count] else try self.a.alloc(*Node, count);
                var cursor = n;
                while (count > 0) : (cursor = cursor.data.binary.left) {
                    count -= 1;
                    right[count] = cursor.data.binary.right;
                }
                var jumps = try self.testCondition(first, early, if (op == early) exits else none);
                for (right[0 .. right.len - 1]) |operand| jumps = try self.testCondition(operand, early, jumps);
                const last = try self.testCondition(right[right.len - 1], op, if (op == early) jumps else exits);
                if (op != early) self.patchCondition(jumps);
                return last;
            }
        }
        const mark = self.next_reg;
        const start = self.pc();
        const at = try self.testJump(op, try self.expression(n), start, mark);
        self.insts.items[at].b = exits;
        return at;
    }

    fn patchCondition(self: *Compiler, head: Reg) void {
        var at = head;
        while (at != none) {
            const next = self.insts.items[at].b;
            self.patch(at);
            at = next;
        }
    }

    fn patch(self: *Compiler, at: Reg) void {
        const ins = &self.insts.items[at];
        if (ins.op == .jump) ins.a = self.pc() else ins.b = self.pc();
    }

    fn patchAll(self: *Compiler, patches: Patches) void {
        for (patches.items) |at| self.patch(at);
    }

    fn keyId(self: *Compiler, name: Name) Error!Reg {
        const slot = try self.key_ids.getOrPut(self.a, name);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(self.keys.items.len);
            try self.keys.append(self.a, name);
        }
        return slot.value_ptr.*;
    }

    fn load(self: *Compiler, dst: Reg, value: V) Error!void {
        const idx: Reg = @intCast(self.constants.items.len);
        try self.constants.append(self.a, value);
        try self.emit(.{ .op = .constant, .a = dst, .b = idx });
    }

    fn literal(self: *Compiler, value: V) Error!Reg {
        const reg = try self.temp();
        try self.load(reg, value);
        return reg;
    }

    /// Literal strings are immutable. All children of a source unit share
    /// the same lifetime, including their inline-cache keys. Index only small
    /// strings in substantial files and discard the map with the parse tree.
    fn literalString(self: *Compiler, s: Name) Error!V {
        if (self.source_text.len < 1024 or s.len > 128) return V.literal(self.out, try self.keep(s));
        var root = self;
        while (root.parent) |parent| root = parent;
        const slot = try root.strings.getOrPut(root.a, s);
        if (!slot.found_existing) {
            const saved = try self.keep(s);
            slot.value_ptr.* = try V.literal(self.out, saved);
            // Each deferred body builds a fresh table under the same program
            // owner. Only the initial table is unique for that owner.
            slot.value_ptr.ptr(@import("value.zig").String).header.storage = if (root.outer == null) .interned else .normal;
            // The original key may have been cooked in reusable workspace.
            slot.key_ptr.* = saved;
        }
        return slot.value_ptr.*;
    }

    fn string(self: *Compiler, s: Name) Error!Reg {
        return self.literal(try self.literalString(s));
    }

    fn move(self: *Compiler, dst: Reg, src: Reg) Error!void {
        if (dst != src) try self.emit(.{ .op = .move, .a = dst, .b = src });
    }

    /// Short scopes use a linear reverse walk. Once an index is useful,
    /// link shadowed bindings by slot, independent of variable storage moves.
    /// Keep empty head entries to restore the index without allocating when
    /// a scope exits, including an abrupt completion through a finally block.
    const Matches = struct {
        scope: *const Compiler,
        name: Name,
        cursor: Reg,
        fn next(it: *Matches) ?Reg {
            const vars = it.scope.vars.items;
            if (it.scope.names.count() != 0) {
                if (it.cursor == none) return null;
                const i = it.cursor;
                it.cursor = vars[i].previous;
                return i;
            }
            while (it.cursor > 0) {
                it.cursor -= 1;
                if (eq(vars[it.cursor].name, it.name)) return it.cursor;
            }
            return null;
        }
    };

    fn matches(self: *const Compiler, name: Name) Matches {
        return .{ .scope = self, .name = name, .cursor = if (self.names.count() == 0)
            @intCast(self.vars.items.len)
        else
            self.names.get(name) orelse none };
    }

    fn indexVar(self: *Compiler, i: Reg) Error!void {
        const v = &self.vars.items[i];
        const slot = try self.names.getOrPut(self.a, v.name);
        v.previous = if (slot.found_existing) slot.value_ptr.* else none;
        slot.value_ptr.* = i;
    }

    fn addVar(self: *Compiler, binding: Var) Error!void {
        const i: Reg = @intCast(self.vars.items.len);
        if (std.mem.startsWith(u8, binding.name, "\x00with")) {
            try self.environments.append(self.a, i);
            self.dynamic = true;
        }
        try self.vars.append(self.a, binding);
        if (self.debug_generator and debugName(binding)) {
            self.vars.items[i].debug_index = @intCast(self.debug_locals.items.len);
            try self.debug_locals.append(self.a, .{
                .name = try self.keep(binding.name),
                .slot = binding.index,
                .depth = binding.depth + self.debug_body_depth,
                .declaration = if (binding.kind == .parameter) 0 else self.loc.offset +| 1,
                .first = self.pc(),
                .range = self.debug_range,
            });
        }
        if (self.names.count() != 0) {
            try self.indexVar(i);
        } else if (i >= 31) {
            try self.names.ensureTotalCapacity(self.a, i + 1);
            for (0..i + 1) |j| try self.indexVar(@intCast(j));
        }
    }

    fn debugName(v: Var) bool {
        return !v.global and !v.eval_new and v.kind != .self and v.index != none and v.name.len != 0 and v.name[0] != 0 and v.name[0] != '#';
    }

    fn closeDebugScope(self: *Compiler, mark: usize) void {
        for (self.vars.items[mark..]) |v| {
            if (v.debug_index == none) continue;
            const item = &self.debug_locals.items[v.debug_index];
            item.limit = self.pc();
            item.caught = v.catch_binding;
            item.context = v.index < self.boxed.items.len and self.boxed.items[v.index];
            if (v.implicit_args) item.declaration = 0;
            if (!v.used and (v.kind == .variable or v.kind == .function)) item.slot = none;
        }
    }

    // Follow the actual capture chain. Ancestor locals which the closure
    // did not retain have no readable slot in the debugger.
    fn captureSlot(self: *Compiler, ancestor: *Compiler, index: Reg) Reg {
        for (self.captures.items, 0..) |entry, i| {
            var cap = entry;
            var parent = self.parent.?;
            while (parent != ancestor and !cap.local) {
                cap = parent.captures.items[cap.index];
                parent = parent.parent orelse break;
            }
            if (parent == ancestor and cap.local and cap.index == index) return @intCast(i);
        }
        return none;
    }

    fn finishGeneratorLayout(self: *Compiler) Error!*GeneratorLayout {
        self.closeDebugScope(0);
        // Hoisted vars are allocated first. The debugger instead lists
        // source order, retaining the order within each declaration.
        std.mem.sort(GeneratorLayout.Local, self.debug_locals.items, {}, GeneratorLayout.Local.earlier);
        var outer: std.ArrayList(GeneratorLayout.Outer) = .empty;
        var ancestor = self.parent;
        while (ancestor) |scope| : (ancestor = scope.parent) {
            var last = scope.vars.items.len;
            while (last > 0) {
                const depth = scope.vars.items[last - 1].depth;
                var first = last - 1;
                while (first > 0 and scope.vars.items[first - 1].depth == depth) first -= 1;
                defer last = first;
                var fields: std.ArrayList(GeneratorLayout.Field) = .empty;
                var captured = false;
                for (scope.vars.items[first..last]) |v| {
                    if (!debugName(v)) continue;
                    const slot = self.captureSlot(scope, v.index);
                    if (slot == none and (v.implicit_args or v.kind == .variable or v.kind == .function)) continue;
                    captured = captured or slot != none;
                    try fields.append(self.a, .{ .name = try self.keep(v.name), .slot = slot });
                }
                if (!captured) continue;
                const function = scope.debug_function;
                var range = scope.debug_range;
                if (depth == 0) if (function) |f| {
                    const pos = @intFromPtr(f.source.ptr) -% @intFromPtr(self.source_text.ptr);
                    if (pos <= self.source_text.len and f.source.len <= self.source_text.len - pos)
                        range = .{ @intCast(pos + f.params_offset), @intCast(pos + f.source.len) };
                };
                try outer.append(self.a, .{
                    .kind = if (depth != 0) .block else if (scope.kind == .module) .module else .closure,
                    .name = if (function) |f| try self.keep(f.name) else "",
                    .range = range,
                    .fields = try self.out.dupe(GeneratorLayout.Field, fields.items),
                });
            }
        }
        const layout = try self.out.create(GeneratorLayout);
        layout.* = .{
            .locals = try self.out.dupe(GeneratorLayout.Local, self.debug_locals.items),
            .outer = try self.out.dupe(GeneratorLayout.Outer, outer.items),
        };
        return layout;
    }

    fn leaveScope(self: *Compiler, mark: usize) void {
        if (self.debug_generator) self.closeDebugScope(mark);
        if (self.names.count() != 0) {
            var i = self.vars.items.len;
            while (i > mark) {
                i -= 1;
                const v = self.vars.items[i];
                const head = self.names.getPtr(v.name) orelse continue;
                if (head.* == i) head.* = v.previous;
            }
        }
        while (self.environments.getLastOrNull()) |i| {
            if (i < mark) break;
            _ = self.environments.pop();
        }
        self.vars.shrinkRetainingCapacity(mark);
    }

    fn declare(self: *Compiler, name: Name, kind: bc.Binding) Error!void {
        var copy_from: Reg = none;
        var existing = self.matches(name);
        while (existing.next()) |i| {
            const old = self.vars.items[i];
            if (old.depth != self.depth) {
                if (old.catch_binding and old.depth + 1 == self.depth) {
                    return self.fail(try std.fmt.allocPrint(self.a, "Identifier '{s}' has already been declared", .{name}));
                }
                break;
            }
            if (self.separate_vars and (old.kind == .parameter or old.implicit_args) and (kind == .variable or kind == .function)) {
                // Closures in parameter defaults retain the parameter scope.
                // Initialize a distinct body slot with the old binding value.
                self.vars.items[i].used = true;
                copy_from = old.index;
                break;
            }
            if ((self.kind != .module or self.depth > 0 or (kind == .variable and old.kind == .variable)) and (kind == .variable or kind == .function) and
                (old.kind == .variable or old.kind == .function or old.kind == .parameter)) return;
            if (old.kind == .self or old.implicit_args) break;
            if (old.kind == .parameter and kind == .parameter) return self.fail("Duplicate parameter name not allowed in this context");
            return self.fail(try std.fmt.allocPrint(self.a, "Identifier '{s}' has already been declared", .{name}));
        }
        const eval_var = self.eval_scope != null and self.depth == 1 and !self.strict and (kind == .variable or kind == .function);
        if (eval_var) {
            var policy: @FieldType(bc.EvalBinding, "policy") = .outer;
            for (self.eval_scope.?.bindings) |binding| if (eq(binding.name, name)) {
                policy = binding.policy;
            };
            if (policy == .forbid) return self.fail(try std.fmt.allocPrint(self.a, "Identifier '{s}' has already been declared", .{name}));
            if (policy == .reuse or self.env_name.len != 0) {
                if (policy != .reuse) {
                    const entry = try self.resolveStatic(self.env_name);
                    try self.emit(.{ .op = .eval_declare, .a = entry.index, .b = try self.keyId(name) });
                }
                try self.addVar(.{ .name = name, .kind = kind, .depth = self.depth, .index = none, .global = false, .eval_new = true });
                return;
            }
        }
        const global = self.kind == .script and (self.depth == 0 or eval_var);
        const index = if (global) try self.keyId(name) else try self.temp();
        try self.addVar(.{ .name = name, .kind = kind, .global = global, .depth = self.depth, .index = index });
        if (global) {
            try self.emit(.{ .op = .declare_global, .a = index, .b = @backingInt(kind) });
        } else if (self.kind == .module and self.depth == 0) {
            const m = self.module.?;
            while (self.boxed.items.len <= index) try self.boxed.append(self.a, false);
            self.boxed.items[index] = true;
            try self.emit(.{ .op = .module_binding, .a = index, .b = @intCast(m.bindings.items.len) });
            try m.bindings.append(self.a, .{ .name = name, .variable = kind == .variable });
        } else {
            try self.emit(.{ .op = .declare_local, .a = index, .b = @intFromBool(kind == .variable) });
            if (copy_from != none) {
                const initial = try self.temp();
                try self.emit(.{ .op = .read_local, .a = initial, .b = copy_from });
                try self.emit(.{ .op = .init_local, .a = index, .b = initial });
            }
        }
    }

    fn checkVar(self: *Compiler, n: *Node) Error!void {
        switch (n.data) {
            .id => |id| {
                var same = self.matches(id);
                while (same.next()) |i| {
                    const v = self.vars.items[i];
                    if (self.eval_scope != null and v.depth == 0) continue;
                    if (!v.allow_var and (v.kind == .lexical or v.kind == .constant))
                        return self.fail(try std.fmt.allocPrint(self.a, "Identifier '{s}' has already been declared", .{id}));
                }
            },
            .array => |nodes| for (nodes) |item| try self.checkVar(item),
            .object => |props| for (props) |p| try self.checkVar(p.value),
            .spread => |child| try self.checkVar(child.operand),
            .assign => |pair| try self.checkVar(pair.left),
            else => {},
        }
    }

    fn declarePattern(self: *Compiler, n: *Node, kind: bc.Binding) Error!void {
        switch (n.data) {
            .id => |id| {
                if (eq(id, "this") or (self.strict and (eq(id, "eval") or eq(id, "arguments"))))
                    return self.fail("Invalid binding identifier");
                try self.declare(id, kind);
            },
            .object => |props| for (props) |p| try self.declarePattern(p.value, kind),
            .array => |items| for (items) |item| try self.declarePattern(item, kind),
            .spread => |item| try self.declarePattern(item.operand, kind),
            .assign => |pair| {
                if (!eq(pair.op, "=")) return self.fail("Invalid default binding");
                try self.declarePattern(pair.left, kind);
            },
            .hole => {},
            else => return self.fail("Invalid destructuring assignment target"),
        }
    }

    /// Object environment records participate only between the point of
    /// use and the nearest lexical declaration. Resolve before the right
    /// hand side of an assignment and reuse that receiver for read/write.
    fn resolve(self: *Compiler, name: Name) Error!Reference {
        if (self.forbid_arguments and eq(name, "arguments")) return self.fail("Invalid arguments reference in class initializer");
        var ref = try self.resolveStatic(name);
        if (!self.dynamic or name.len == 0 or name[0] == '#' or name[0] == 0) return ref;
        var owner: ?*Compiler = self;
        while (owner) |scope| : (owner = scope.parent) {
            var bindings = scope.matches(name);
            const end: Reg = blk: {
                while (bindings.next()) |i| if (!scope.vars.items[i].eval_new) break :blk i + 1;
                break :blk 0;
            };
            var i = scope.environments.items.len;
            while (i > 0) {
                i -= 1;
                const index = scope.environments.items[i];
                if (index < end) break;
                const v = scope.vars.items[index];
                if (ref.dynamic == none) {
                    ref.dynamic = try self.literal(V.undef);
                    ref.dynamic_key = try self.string(name);
                }
                const env = try self.read(try self.resolveStatic(v.name));
                try self.emit(.{ .op = .with_lookup, .a = ref.dynamic, .b = env, .c = ref.dynamic_key });
            }
            if (end != 0) return ref;
        }
        return ref;
    }

    // In the d8 dialect a store to an immutable module slot fails
    // without first loading the cell. Its exporter may still be in TDZ.
    fn immutableModuleSlot(self: *Compiler, name: Name) bool {
        if (!self.dialect.d8 or self.kind != .module) return false;
        const m = self.module.?;
        if (m.getImport(name) != null) return true;
        for (m.exports.items) |item| {
            if (item.request == null and item.local != null and eq(item.local.?, name)) return true;
        }
        return false;
    }

    fn resolveStatic(self: *Compiler, name: Name) Error!Reference {
        return try self.findBinding(name) orelse .{ .kind = .global, .index = try self.keyId(name) };
    }

    fn markBoxed(self: *Compiler, index: Reg) Error!void {
        while (self.boxed.items.len <= index) try self.boxed.append(self.a, false);
        self.boxed.items[index] = true;
    }

    /// Null for a name that no enclosing scope declares. Only the function
    /// which uses such a name needs a key for it.
    fn findBinding(self: *Compiler, name: Name) Error!?Reference {
        var candidates = self.matches(name);
        while (candidates.next()) |i| {
            const v = &self.vars.items[i];
            if (v.eval_new) continue;
            v.used = true;
            return .{
                .kind = if (v.global) .global else .local,
                .index = v.index,
                .binding_name = if (v.global or v.kind == .variable) "" else name,
                .immutable = v.kind == .constant or v.kind == .self,
                .immutable_module = v.kind == .constant and v.depth == 0 and self.immutableModuleSlot(name),
                .named_fn = v.kind == .self,
            };
        }
        if (self.diag.meter) |m| if (self.outer) |site| try m.work(2 * site.outer.len);
        if (self.outer) |site| for (site.outer, 0..) |item, i| if (eq(item.name(), name)) return .{
            .kind = .up,
            .index = @intCast(i),
            .binding_name = if (item.lexical) item.name() else "",
            .immutable = item.immutable,
            .immutable_module = item.immutable_module,
            .named_fn = item.named_fn,
        };
        if (self.parent) |parent| {
            const outer = try parent.findBinding(name) orelse return null;
            if (outer.kind == .global) return null;
            const local = outer.kind == .local;
            if (local) try parent.markBoxed(outer.index);
            var index: Reg = @intCast(self.captures.items.len);
            if (self.diag.meter) |m| try m.work(self.captures.items.len);
            for (self.captures.items, 0..) |cap, j| {
                if (cap.local == local and cap.index == outer.index) {
                    index = @intCast(j);
                    break;
                }
            } else try self.captures.append(self.a, .{ .local = local, .index = outer.index });
            return .{ .kind = .up, .index = index, .binding_name = outer.binding_name, .immutable = outer.immutable, .immutable_module = outer.immutable_module, .named_fn = outer.named_fn };
        }
        return null;
    }

    fn reference(self: *Compiler, node: *Node) Error!Reference {
        const n = node.unwrap();
        if (n.data == .id) {
            const id = n.data.id;
            if (eq(id, "this") or (self.strict and (eq(id, "eval") or eq(id, "arguments")))) return self.fail("Invalid assignment target");
            var ref = try self.resolve(id);
            if (self.strict and ref.kind == .global and ref.dynamic == none) {
                ref.resolved = try self.temp();
                try self.emit(.{ .op = .resolve_global, .a = ref.resolved, .b = ref.index });
            }
            return ref;
        }
        if (n.data == .member and !n.data.member.optional) {
            var chain: Patches = .empty;
            const ref = try self.member(n.data.member, &chain, n);
            if (chain.items.len != 0) return self.fail("Optional chain is not an assignment target");
            return ref;
        }
        if (!self.strict and n.data == .call and !n.data.call.construct and !n.data.call.optional) {
            var chain: Patches = .empty;
            const value = try self.chainExpr(n, &chain);
            if (chain.items.len != 0) return self.fail("Optional chain is not an assignment target");
            try self.emit(.{ .op = .reference_error });
            return .{ .kind = .local, .index = value };
        }
        return self.fail("Invalid left-hand side in assignment");
    }

    // Evaluating a reference captures the key expression, but coercion is
    // part of GetValue or PutValue. In particular, a simple assignment
    // evaluates its RHS before converting a computed property key.
    fn keyForAccess(self: *Compiler, ref: Reference) Error!Reg {
        if (!ref.convert_key) return ref.key;
        const key = try self.temp();
        try self.emit(.{ .op = .index_key, .a = key, .b = ref.key, .c = ref.index });
        return key;
    }

    fn preparedAccess(self: *Compiler, ref: Reference) Error!Reference {
        // d8 separately coerces the computed key on a read and a later
        // write. Keep the expression result so it is still evaluated once.
        if (self.dialect.d8) return ref;
        var prepared = ref;
        prepared.key = try self.keyForAccess(ref);
        prepared.convert_key = false;
        return prepared;
    }

    fn read(self: *Compiler, ref: Reference) Error!Reg {
        return self.readBinding(ref, false);
    }

    // Local and captured accesses have no inline cache. Reuse the same
    // storage for the diagnostic spelling without allocating global cache
    // slots. Decoded identifiers may outlive the parser's scratch arena.
    fn emitAccess(self: *Compiler, instruction: Inst, name: Name) Error!void {
        var ins = instruction;
        if (name.len != 0 and name[0] != 0 and name.len <= std.math.maxInt(Reg)) {
            std.debug.assert(ins.op == .read_local or ins.op == .write_local or ins.op == .read_up or ins.op == .write_up);
            ins.record(.binding, (try self.keep(name)).ptr);
            ins.e = @intCast(name.len);
        }
        try self.emit(ins);
    }

    fn readBinding(self: *Compiler, ref: Reference, type_only: bool) Error!Reg {
        const dst = try self.temp();
        const op: Op = switch (ref.kind) {
            .local => .read_local,
            .up => .read_up,
            .global => .read_global,
            .property => .get,
        };
        const dynamic = if (ref.dynamic != none) try self.jump(.if_defined, ref.dynamic) else none;
        try self.emitAccess(.{ .op = if (type_only) .typeof_global else op, .a = dst, .b = ref.index, .c = try self.keyForAccess(ref), .d = ref.receiver, .e = ref.literal_key }, ref.binding_name);
        if (dynamic != none) {
            const skip = try self.jump(.jump, 0);
            self.patch(dynamic);
            try self.emit(.{ .op = .with_get, .a = dst, .b = ref.dynamic, .c = ref.dynamic_key, .d = none });
            self.patch(skip);
        }
        return dst;
    }

    fn write(self: *Compiler, ref: Reference, src: Reg, init: bool) Error!void {
        if (ref.dynamic != none) {
            const dynamic = try self.jump(.if_defined, ref.dynamic);
            var fallback = ref;
            fallback.dynamic = none;
            try self.write(fallback, src, init);
            const skip = try self.jump(.jump, 0);
            self.patch(dynamic);
            try self.emit(.{ .op = .with_set, .a = ref.dynamic, .b = ref.dynamic_key, .c = src, .d = none });
            self.patch(skip);
            return;
        }
        if (ref.immutable and !init) {
            if (!ref.immutable_module) _ = try self.read(ref);
            if (!ref.named_fn or self.strict) try self.emit(.{ .op = .const_error });
            return;
        }
        if (ref.kind == .property) {
            // In d8 the store uses the home object's current prototype,
            // even if a right-hand side changed it after the lookup.
            if (self.dialect.d8 and ref.receiver != none) try self.emit(.{ .op = .get_super, .a = ref.index });
            try self.emit(.{ .op = .set, .a = ref.index, .b = try self.keyForAccess(ref), .c = src, .d = ref.receiver, .e = ref.literal_key });
            return;
        }
        const op: Op = switch (ref.kind) {
            .local => if (init) .init_local else .write_local,
            .up => .write_up,
            .global => if (init) .init_global else .write_global,
            else => unreachable,
        };
        try self.emitAccess(.{ .op = op, .a = ref.index, .b = src, .c = ref.resolved }, if (init) "" else ref.binding_name);
    }

    // A simple assignment target is evaluated before advancing the iterator
    // or reading a property. A nested destructuring pattern waits for its value.
    fn prepareTarget(self: *Compiler, n: *Node, init: bool) Error!?Reference {
        if (init) return null;
        const target = if (n.data == .assign) n.data.assign.left else n;
        return switch (target.unwrap().data) {
            .id, .member => try self.reference(target),
            .hole, .array, .object => null,
            else => return self.fail("Invalid destructuring assignment target"),
        };
    }

    fn bindTarget(self: *Compiler, ref: ?Reference, n: *Node, value: Reg, init: bool) Error!void {
        const prepared = ref orelse return self.bind(n, value, init);
        if (n.data == .assign) {
            const pair = n.data.assign;
            if (!eq(pair.op, "=")) return self.fail("Invalid destructuring assignment");
            const defined = try self.jump(.if_defined, value);
            try self.move(value, try self.inferredExpression(pair.right, if (pair.left.data == .id) pair.left.data.id else ""));
            self.patch(defined);
        }
        try self.write(prepared, value, false);
    }

    fn bind(self: *Compiler, n: *Node, src: Reg, init: bool) Error!void {
        switch (n.data) {
            .assign => |pair| {
                if (!eq(pair.op, "=")) return self.fail("Invalid destructuring assignment");
                const value = try self.temp();
                try self.move(value, src);
                const defined = try self.jump(.if_defined, value);
                try self.move(value, try self.inferredExpression(pair.right, if (pair.left.data == .id) pair.left.data.id else ""));
                self.patch(defined);
                try self.bind(pair.left, value, init);
            },
            .object => |props| {
                try self.emit(.{ .op = .require_object, .a = src });
                // Only the rest operation consumes an exclusion list.
                // Keep simple keys on the normal named-property path.
                const rest = props.len != 0 and props[props.len - 1].spread != .none;
                const excluded = if (rest) try self.temp() else none;
                if (rest) try self.emit(.{ .op = .array, .a = excluded });
                for (props, 0..) |p, i| {
                    const value = try self.temp();
                    var ref: ?Reference = null;
                    if (p.spread != .none) {
                        ref = try self.prepareTarget(p.value, init);
                        if (i + 1 != props.len or p.spread == .trailing_comma or p.value.data == .assign) return self.fail("Invalid rest property");
                        try self.emit(.{ .op = .object_rest, .a = value, .b = src, .c = excluded });
                    } else {
                        const key = try self.propertyKey(p.key);
                        const literal_key = if (!rest and p.key.data == .string) self.markLiteralKey(key) else 0;
                        if (rest) try self.emit(.{ .op = .push, .a = excluded, .b = key });
                        ref = try self.prepareTarget(p.value, init);
                        try self.emit(.{ .op = .get, .a = value, .b = src, .c = key, .d = none, .e = literal_key });
                    }
                    try self.bindTarget(ref, p.value, value, init);
                }
            },
            .array => |items| {
                const iter = try self.temp();
                try self.emit(.{ .op = .iterator, .a = iter, .b = src });
                var guard: Finally = undefined;
                try self.beginCleanup(&guard, iter, false);
                for (items, 0..) |item, i| {
                    const value = try self.temp();
                    const ref = try self.prepareTarget(if (item.data == .spread) item.data.spread.operand else item, init);
                    if (item.data == .spread) {
                        if (i + 1 != items.len or item.data.spread.trailing_comma or item.data.spread.operand.data == .assign) return self.fail("Rest element must be last element");
                        try self.emit(.{ .op = .array, .a = value });
                        try self.emit(.{ .op = .spread, .a = value, .b = iter, .c = 1 });
                        try self.bindTarget(ref, item.data.spread.operand, value, init);
                    } else {
                        try self.emit(.{ .op = .next, .a = value, .b = iter, .c = try self.temp() });
                        if (item.data != .hole) try self.bindTarget(ref, item, value, init);
                    }
                }
                try self.endCleanup(&guard);
            },
            else => try self.write(try self.reference(n), src, init),
        }
    }

    // A strict call is in tail position if its entire continuation only
    // forwards the result. A handler, cleanup or other effect disqualifies it.
    fn markTailCalls(code: *bc.Code) void {
        if (!code.strict or code.async_fn or code.generator) return;
        switch (code.kind) {
            .function, .arrow, .method => {},
            else => return,
        }
        for (code.insts, 0..) |*site, i| {
            if (site.op != .call or site.handler != none) continue;
            var result = site.a;
            var next = i + 1;
            while (next < code.insts.len) {
                const ins = code.insts[next];
                switch (ins.op) {
                    .ret => {
                        site.tail = ins.a == result;
                        if (site.tail) code.has_tail_calls = true;
                        break;
                    },
                    .jump => if (ins.a > next) {
                        next = ins.a;
                    } else break,
                    .move => if (ins.b == result) {
                        result = ins.a;
                        next += 1;
                    } else break,
                    else => break,
                }
            }
        }
    }

    fn paramExpressions(node: *Node) bool {
        switch (node.data) {
            .assign => return true,
            .array => |items| for (items) |item| {
                if (paramExpressions(item)) return true;
            },
            .object => |props| for (props) |p| {
                if (p.computed or paramExpressions(p.value)) return true;
            },
            .spread => |item| return paramExpressions(item.operand),
            else => {},
        }
        return false;
    }

    // Scope names must stay distinct across direct eval, which can reuse
    // parser arena addresses while its outer code is still in use.
    fn environmentId(self: *Compiler) Error!Name {
        const id = try self.out.create(u8);
        return std.fmt.allocPrint(self.a, "\x00with{d}", .{@intFromPtr(id)});
    }

    fn evalEnvironment(self: *Compiler) Error!void {
        self.env_name = try self.environmentId();
        try self.declare(self.env_name, .constant);
        const env = try self.temp();
        try self.emit(.{ .op = .eval_env, .a = env });
        try self.write(try self.resolveStatic(self.env_name), env, true);
    }

    fn closure(self: *Compiler, f: ast.Function, named: bool, inferred: Name) Error!Reg {
        const code = try self.deferClosure(&f, named, inferred) orelse blk: {
            const workspace = try self.nestedWorkspace();
            var child = Compiler{
                .dialect = self.dialect,
                .layout = self.layout,
                .track_smi = self.track_smi,
                .workspace = workspace,
                .dynamic = self.dynamic,
                .a = workspace.arena.allocator(),
                .out = self.out,
                .source_text = self.source_text,
                .diag = self.diag,
                .filename = self.filename,
                .kind = f.kind,
                .forbid_arguments = f.field_init or (f.kind == .arrow and self.forbid_arguments),
                .strict = f.strict,
                .parent = self,
                .module = self.module,
                .loc = f.body.loc,
                .async_generator = f.async_fn and f.generator,
                .debug_generator = self.dialect.native_syntax and f.generator,
                .debug_function = if (self.dialect.native_syntax) &f else null,
            };
            if (f.summary == null) break :blk try child.functionCode(f, named, inferred);
            var whole = try parser.parseFunction(child.a, self.source_text, self.module, f, self.diag, self.dialect);
            whole.name = f.name;
            break :blk try child.functionCode(whole, named, inferred);
        };
        const dst = try self.temp();
        try self.emit(.{ .op = .closure, .a = dst, .b = @intCast(self.children.items.len) });
        try self.children.append(self.a, code);
        return dst;
    }

    /// Record how to compile a function later. Its captures are resolved now,
    /// while the enclosing scopes exist. Null means that it must be compiled.
    fn deferClosure(self: *Compiler, f: *const ast.Function, named: bool, inferred: Name) Error!?*bc.Code {
        if (self.track_smi or self.dynamic or self.eval_scope != null or !lazy.eligible(f, self.dialect)) return null;
        if (self.immediate) |site| if (site.contains(f.source.ptr)) return null;
        const workspace = try self.nestedWorkspace();
        const a = workspace.arena.allocator();
        // A function that was released while parsing only repeats its summary.
        var analyzer = lazy.Analyzer{ .a = a, .dialect = self.dialect, .owner = self.ownerKind(), .forbid_arguments = self.forbid_arguments };
        analyzer.analyze(f, named) catch |err| switch (err) {
            error.Unsupported => return null,
            error.OutOfMemory => return error.OutOfMemory,
        };
        var captures: std.ArrayList(bc.Capture) = .empty;
        var outer: std.ArrayList(lazy.Outer) = .empty;
        const names = analyzer.free.keys();
        // An unresolved private name is an error. Report it from the compiler
        // before this function has marked any binding as captured.
        for (names) |name| if (name.len != 0 and name[0] == '#' and !self.declares(name)) return null;
        for (names) |name| {
            // Free names are unique, so each gets its own slot in order.
            const ref = try self.findBinding(name) orelse continue;
            if (ref.kind == .global) continue;
            const local = ref.kind == .local;
            if (local) try self.markBoxed(ref.index);
            try captures.append(a, .{ .local = local, .index = ref.index });
            const kept = try self.keep(name);
            try outer.append(a, .{
                .ptr = kept.ptr,
                .len = @intCast(kept.len),
                .lexical = ref.binding_name.len != 0,
                .immutable = ref.immutable,
                .immutable_module = ref.immutable_module,
                .named_fn = ref.named_fn,
            });
        }
        if (self.placeholder == null) self.placeholder = try self.out.dupe(Inst, &.{.{ .op = .reference_error }});
        const site = try self.out.create(lazy.Deferred);
        site.* = .{
            .start = f.start,
            .context = f.context,
            .owner = self.ownerKind(),
            .has_name = f.name.len != 0,
            .named = named,
            .forbid_arguments = self.forbid_arguments,
            .text = self.source_text,
            .outer = try self.out.dupe(lazy.Outer, outer.items),
        };
        const code = try self.out.create(bc.Code);
        code.* = .{
            .register_layout = self.layout,
            .kind = f.kind,
            .module = self.module,
            .strict = f.strict,
            // Direct entry may choose a tail-call slot before prepare()
            // compiles the body. Materialization replaces this conservative
            // flag with the result of markTailCalls.
            .has_tail_calls = f.strict and !f.generator and !f.async_fn,
            .generator = f.generator,
            .async_fn = f.async_fn,
            .name = try self.keep(if (f.name.len != 0) f.name else inferred),
            .filename = self.filename,
            .source = f.source,
            .params_offset = f.params_offset,
            .opaque_source = f.opaque_source,
            .simple_parameters = simpleParameters(f.params),
            .length = expectedArguments(f.params),
            .captures = try self.out.dupe(bc.Capture, captures.items),
            .has_templates = analyzer.templates,
            .regs = 3,
            .positions = .{ .pending = site },
            .insts = self.placeholder.?,
        };
        return code;
    }

    fn declares(self: *Compiler, name: Name) bool {
        if (self.outer) |site| for (site.outer) |item| if (eq(item.name(), name)) return true;
        var scope = self.matches(name);
        if (scope.next() != null) return true;
        return if (self.parent) |parent| parent.declares(name) else false;
    }

    fn simpleParameters(params: ast.Nodes) bool {
        for (params) |param| if (param.data != .id) return false;
        return true;
    }

    fn expectedArguments(params: ast.Nodes) Reg {
        for (params, 0..) |param, i| if (param.data == .spread or param.data == .assign) return @intCast(i);
        return @intCast(params.len);
    }

    fn functionCode(self: *Compiler, f: ast.Function, named: bool, inferred: Name) Error!*bc.Code {
        try self.coverageEntry(f.body.end_offset -| @as(u32, @intFromBool(f.body.data == .block)));
        if (named and f.name.len != 0) {
            try self.declare(f.name, .self);
            const fn_reg = try self.temp();
            try self.emit(.{ .op = .callee, .a = fn_reg });
            try self.write(try self.resolve(f.name), fn_reg, true);
            self.releaseTemps(fn_reg);
        }
        // Sloppy direct eval can introduce var bindings unknown at compile
        // time. Reserve a null-prototype environment only in potential callers.
        if (!f.strict and f.direct_eval) {
            try self.evalEnvironment();
        }
        const simple = simpleParameters(f.params);
        for (f.params) |param| {
            if (simple and !f.strict and f.kind == .function) {
                var duplicate = false;
                for (self.vars.items) |v| if (v.kind == .parameter and eq(v.name, param.data.id)) {
                    duplicate = true;
                };
                if (duplicate) continue;
            }
            try self.declarePattern(param, .parameter);
        }
        var args_var: ?usize = null;
        var args_pc: Reg = 0;
        if (f.kind != .arrow) {
            var shadowed = false;
            for (self.vars.items) |v| if (eq(v.name, "arguments")) {
                shadowed = true;
            };
            if (!shadowed) {
                args_var = self.vars.items.len;
                try self.declare("arguments", .variable);
                self.vars.items[args_var.?].implicit_args = true;
                const args = try self.temp();
                args_pc = self.pc();
                try self.emit(.{ .op = .arguments, .a = args });
                try self.emit(.{ .op = .init_local, .a = self.vars.items[args_var.?].index, .b = args });
                self.releaseTemps(args);
            }
        }
        // declarePattern has already reserved every binding. Once bind
        // returns, its input and any destructuring scratch are dead.
        self.parameters = true;
        var length: Reg = 0;
        for (f.params, 0..) |param, i| {
            const rest = param.data == .spread;
            if (!rest and param.data != .assign and length == i) length += 1;
            const value = try self.temp();
            try self.emit(.{ .op = if (rest) .rest else .argument, .a = value, .b = @intCast(i) });
            try self.bind(if (rest) param.data.spread.operand else param, value, true);
            self.releaseTemps(value);
        }
        self.parameters = false;
        // Closures created by parameter expressions cannot see var bindings
        // introduced by a subsequent direct eval inside the function body.
        for (f.params) |param| if (paramExpressions(param)) {
            self.separate_vars = true;
            if (self.env_name.len != 0) try self.evalEnvironment();
            break;
        };
        // In debugger mode a fresh generator exposes declared locals and
        // hoisted functions. Pause after instantiation, before statements.
        if (f.generator and (!self.debug_generator or !simple)) try self.emit(.{ .op = .generator_start });
        if (self.debug_generator and !simple) {
            self.debug_body_depth = 1;
            self.debug_range = .{ f.body.loc.offset, f.body.end_offset };
        }
        if (f.body.data == .block) {
            try self.statements(f.body.data.block, true);
            try self.emit(.{ .op = .ret, .a = try self.literal(V.undef) });
        } else if (f.field_name_arg) {
            // Pass the field key into the initializer without introducing
            // a visible parameter or repeating its ToPropertyKey side effects.
            const key = try self.temp();
            try self.emit(.{ .op = .argument, .a = key, .b = 0 });
            const ctor = try self.classExpression(f.body.unwrap().data.class.*, "", key);
            try self.emit(.{ .op = .ret, .a = ctor });
        } else {
            try self.emit(.{ .op = .ret, .a = try self.expression(f.body) });
        }
        if (args_var) |idx| {
            if (!self.vars.items[idx].used) {
                // Elide creation in the common case where arguments never escapes.
                self.insts.items[args_pc] = .{ .op = .move };
                self.insts.items[args_pc + 1] = .{ .op = .move };
            }
        }
        var mapped: ?[]Reg = null;
        if (args_var != null and self.vars.items[args_var.?].used and simple and !f.strict) {
            const slots = try self.out.alloc(Reg, f.params.len);
            @memset(slots, none);
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            var index = f.params.len;
            while (index > 0) {
                index -= 1;
                const name = f.params[index].data.id;
                if ((try seen.getOrPut(self.a, name)).found_existing) continue;
                const ref = try self.resolveStatic(name);
                while (self.boxed.items.len <= ref.index) try self.boxed.append(self.a, false);
                self.boxed.items[ref.index] = true;
                slots[index] = ref.index;
            }
            mapped = slots;
        }
        const code = try self.finish(if (f.name.len > 0) f.name else inferred, f.source);
        if (mapped) |map| (try code.ensureTables(self.out)).mapped_args = map;
        code.simple_parameters = simple;
        code.opaque_source = f.opaque_source;
        code.params_offset = f.params_offset;
        code.field_init = f.field_init;
        code.length = length;
        code.generator = f.generator;
        if (self.debug_generator) (try code.ensureTables(self.out)).generator_layout = try self.finishGeneratorLayout();
        code.async_fn = f.async_fn;
        if (args_var != null and code.insts[args_pc].op == .arguments) self.analyzeArguments(code, args_pc);
        // V8 exposes the caller to Error.prepareStackTrace even in strict
        // tail position. Keep the frame only in the shell dialect.
        if (!self.dialect.d8) markTailCalls(code);
        return code;
    }

    /// Only the implicit, unaliased binding can be replaced by frame reads.
    /// A direct eval, a captured binding or an assignment needs the object.
    fn analyzeArguments(self: *Compiler, code: *bc.Code, init: Reg) void {
        if (code.tables().mapped_args) |mapped| if (mapped.len != 0) return;
        const ins = code.insts;
        const slot = ins[init + 1].a;
        if (code.isBoxed(slot)) return;
        var use: Reg = none;
        var reads: usize = 0;
        for (ins, 0..) |inst, i| {
            if (inst.evalScope() != null) return;
            switch (inst.op) {
                .eval_env, .with_enter => return,
                .init_local, .write_local => if (inst.a == slot and i != init + 1) return,
                .read_local => if (inst.b == slot) {
                    use = @intCast(i);
                    reads += 1;
                },
                else => {},
            }
        }
        if (reads == 0) return;
        const sites = self.argument_reads.items;
        if (self.layout == .v2 or reads != sites.len or code.tables().mapped_args != null or code.generator or code.async_fn or self.dialect.native_syntax) {
            if (reads == 1) analyzeForwarding(code, init, slot, use);
            return;
        }

        // Verify every recorded pair, including the local slot in case
        // another scope shadows the name. Key expressions stay in place.
        for (sites) |site| {
            const base = ins[site.load];
            const get = ins[site.get];
            if (base.b != slot or get.op != .get or get.b != base.a) return;
            if (get.e == 0) {
                const key = ins[site.get - 1];
                if (key.op != .index_key or key.c != base.a or key.a != get.c) return;
            }
        }
        ins[init] = .{ .op = .move };
        ins[init + 1] = .{ .op = .move };
        for (sites) |site| {
            ins[site.load] = .{ .op = .move };
            const get = &ins[site.get];
            if (get.e == 0) {
                get.c = ins[site.get - 1].b;
                ins[site.get - 1] = .{ .op = .move };
            }
            get.op = .argument_get;
            get.b = slot;
        }
    }

    /// Keep an unaliased arguments list virtual when its only use is the
    /// final input of a call. The runtime checks the actual callee and
    /// materializes a persistent object on the first observable escape.
    fn analyzeForwarding(code: *bc.Code, init: Reg, slot: Reg, use: Reg) void {
        const ins = code.insts;
        if (use + 1 >= ins.len) return;
        var pc_after = use + 1;
        var argument = ins[use].a;
        if (ins[pc_after].op == .move) {
            if (ins[pc_after].b != argument) return;
            argument = ins[pc_after].a;
            pc_after += 1;
            if (pc_after >= ins.len) return;
        }
        const site = ins[pc_after];
        if (site.op != .call or (site.e != 2 and site.e != 3) or argument != site.d + site.e - 1) return;
        for (ins) |inst| {
            const target = switch (inst.op) {
                .jump, .loop => inst.a,
                .if_true, .if_false, .if_defined, .if_nullish, .if_not_nullish => inst.b,
                else => none,
            };
            if ((target > use and target <= pc_after) or (inst.handler > use and inst.handler <= pc_after)) return;
        }
        // The initial declaration sets the local to undefined. Keep the
        // ordinary load so a later visit sees a materialized list.
        ins[init] = .{ .op = .move };
        ins[init + 1] = .{ .op = .move };
        code.forward_pc = pc_after;
        code.forward_slot = slot;
    }

    fn propertyKey(self: *Compiler, n: *Node) Error!Reg {
        const key = try self.expression(n);
        if (n.data != .string) try self.emit(.{ .op = .to_key, .a = key, .b = key });
        return key;
    }

    fn anonymous(n: *Node) bool {
        return switch (n.unwrap().data) {
            .function => |f| f.name.len == 0,
            .class => |c| c.name.len == 0,
            else => false,
        };
    }

    fn method(self: *Compiler, p: ast.Property, target: Reg, is_class: bool, supplied_key: ?Reg) Error!void {
        if (p.spread != .none) {
            try self.emit(.{ .op = .copy_props, .a = target, .b = try self.expression(p.value) });
            return;
        }
        if (p.shorthand and p.value.data == .assign) return self.fail("Invalid shorthand property initializer");
        const key = supplied_key orelse try self.propertyKey(p.key);
        const id = if (!p.computed and p.key.data == .string) p.key.data.string else "";
        if (p.field) {
            // Each instance gets a fresh initializer evaluated with that receiver.
            const class_name = p.value.unwrap().data == .class and anonymous(p.value);
            const initializer = try self.closure(.{
                .kind = .method,
                .name = "",
                .params = &.{},
                .body = p.value,
                .strict = true,
                .field_init = true,
                .field_name_arg = class_name,
            }, false, "");
            try self.emit(.{ .op = .field, .a = target, .b = key, .c = initializer, .d = @intFromBool(p.is_static), .e = if (class_name) bc.field_name_arg else if (anonymous(p.value)) 4 else 0 });
            return;
        }
        const proto_setter = !is_class and !p.shorthand and p.kind == .normal and eq(id, "__proto__");
        const infer_key = (p.computed or p.key.data != .string) and anonymous(p.value);
        const early_name = infer_key and p.value.unwrap().data == .class;
        const value = if (early_name) try self.classExpression(p.value.unwrap().data.class.*, "", key) else try self.inferredExpression(p.value, if (proto_setter) "" else id);
        if (p.kind != .normal or (infer_key and !early_name)) {
            try self.emit(.{ .op = .name_function, .a = value, .b = key, .c = @backingInt(p.kind) });
        }
        if (is_class and p.key.data == .private_name) {
            try self.emit(.{ .op = .field, .a = target, .b = key, .c = value, .d = @intFromBool(p.is_static), .e = @backingInt(p.kind) });
        } else if (proto_setter) {
            try self.emit(.{ .op = .set_proto, .a = target, .b = value });
        } else try self.emit(.{ .op = .define, .a = target, .b = key, .c = value, .d = @backingInt(p.kind), .e = @intFromBool(is_class) });
    }

    fn decoratorValues(self: *Compiler, nodes: ast.Nodes) Error!Reg {
        if (nodes.len == 0) return none;
        const list = try self.temp();
        try self.emit(.{ .op = .array, .a = list });
        for (nodes) |expr| {
            var chain: Patches = .empty;
            const decorator = try self.callee(expr, &chain);
            _ = try self.finishChain(decorator.value, chain, V.undef);
            try self.emit(.{ .op = .push, .a = list, .b = decorator.value });
            try self.emit(.{ .op = .push, .a = list, .b = if (decorator.receiver == none) try self.literal(V.undef) else decorator.receiver });
        }
        return list;
    }

    fn decoratedClass(self: *Compiler, class: ast.Class, class_name: Name, ctor: Reg, proto: Reg, decorators: Reg) Error!Reg {
        var elements: std.ArrayList(bc.ClassElement) = .empty;
        for (class.members) |p| {
            if (p.value.data == .function and (p.value.data.function.kind == .constructor or p.value.data.function.kind == .derived)) continue;
            const list = try self.decoratorValues(p.decorators);
            const key = if (p.static_block) none else try self.propertyKey(p.key);
            const value = if (p.field or p.static_block) try self.closure(.{
                .kind = .method,
                .name = "",
                .params = &.{},
                .body = p.value,
                .strict = true,
                .field_init = true,
            }, false, "") else try self.expression(p.value);
            if (!p.field and !p.static_block) try self.emit(.{ .op = .name_function, .a = value, .b = key, .c = @backingInt(p.kind) });
            try elements.append(self.a, .{
                .key = key,
                .value = value,
                .decorators = list,
                .static = p.is_static,
                .inferred = p.field and anonymous(p.value),
                .kind = if (p.static_block) .block else if (p.auto_accessor) .accessor else if (p.field) .field else switch (p.kind) {
                    .getter => .getter,
                    .setter => .setter,
                    else => .method,
                },
            });
        }
        if (class.name.len != 0) try self.write(try self.resolve(class.name), ctor, true);
        const idx: Reg = @intCast(self.class_plans.items.len);
        try self.class_plans.append(self.a, elements.items);
        try self.emit(.{ .op = .decorate, .a = ctor, .b = proto, .c = idx, .d = try self.string(class_name), .e = decorators });
        return ctor;
    }

    fn classExpression(self: *Compiler, class: ast.Class, inferred: Name, inferred_key: ?Reg) Error!Reg {
        const class_name = if (class.name.len == 0) inferred else class.name;
        const start = self.vars.items.len;
        self.depth += 1;
        defer {
            self.depth -= 1;
            self.leaveScope(start);
        }
        if (class.name.len != 0) try self.declare(class.name, .constant);
        const decorators = try self.decoratorValues(class.decorators);
        const outer_strict = self.strict;
        self.strict = true;
        defer self.strict = outer_strict;
        var decorated = decorators != none;
        for (class.members) |p| if (p.auto_accessor or p.decorators.len != 0) {
            decorated = true;
        };
        const base = if (class.base) |n| try self.expression(n) else none;
        // Each evaluation has fresh private names. Captures share their
        // identity across the constructor, field initializers and methods.
        for (class.members) |p| {
            if (p.key.data != .private_name) continue;
            const name = p.key.data.private_name;
            var seen = self.matches(name);
            if (seen.next()) |i| if (i >= start) continue;
            try self.declare(name, .constant);
            const value = try self.temp();
            try self.emit(.{ .op = .private_key, .a = value, .b = try self.keyId(name), .c = try self.keyId(if (p.field or std.mem.findScalar(u8, class_name, ':') != null) "" else class_name) });
            try self.write(try self.resolve(name), value, true);
        }
        var ctor: ?Reg = null;
        for (class.members) |p| {
            if (p.value.data != .function) continue;
            var f = p.value.data.function.*;
            if (f.kind != .constructor and f.kind != .derived) continue;
            f.name = class_name;
            ctor = try self.closure(f, false, "");
        }
        if (ctor == null) {
            var body = Node{ .loc = self.loc, .data = .{ .block = &.{} } };
            ctor = try self.closure(.{
                .kind = if (base == none) .constructor else .derived,
                .name = class_name,
                .params = &.{},
                .body = &body,
                .strict = true,
            }, false, "");
            self.children.items[self.children.items.len - 1].default_ctor = true;
        }
        // Function.prototype.toString returns the whole class. A stack
        // frame for an explicit constructor starts at its method instead.
        const constructor = self.children.items[self.children.items.len - 1];
        const source_info = try constructor.ensureTables(self.out);
        if (!constructor.default_ctor) source_info.constructor_source = constructor.source;
        constructor.source = try self.keep(class.source);
        source_info.field_range = class.field_range;
        const proto = try self.temp();
        try self.emit(.{ .op = .class, .a = ctor.?, .b = base, .c = proto });
        // Static fields, blocks and decorators can observe the inferred name.
        if (inferred_key) |key| try self.emit(.{ .op = .name_function, .a = ctor.?, .b = key, .c = @backingInt(bc.PropertyKind.normal) });
        if (decorated) return self.decoratedClass(class, class_name, ctor.?, proto, decorators);
        const keys = try self.a.alloc(Reg, class.members.len);
        for (class.members, 0..) |p, i| {
            if (p.static_block) continue;
            if (p.value.data == .function and (p.value.data.function.kind == .constructor or p.value.data.function.kind == .derived)) continue;
            keys[i] = try self.propertyKey(p.key);
            if (!p.field) try self.method(p, if (p.is_static or p.key.data == .private_name) ctor.? else proto, true, keys[i]);
        }
        if (class.name.len != 0) try self.write(try self.resolve(class.name), ctor.?, true);
        // Register all instance fields before any static initializer can
        // instantiate the class. Static blocks and fields keep source order.
        var seen_field = false;
        for (class.members, 0..) |p, i| {
            if (p.field and !p.is_static) {
                try self.method(p, ctor.?, true, keys[i]);
                if (!seen_field) self.initializerCoverage(class.field_range);
                seen_field = true;
            }
        }
        var seen_static = false;
        for (class.members, 0..) |p, i| {
            if (p.static_block) {
                const block = try self.closure(.{ .name = "", .kind = .method, .params = &.{}, .body = p.value, .strict = true, .field_init = true }, false, "");
                try self.emit(.{ .op = .static_block, .a = ctor.?, .b = block });
            } else if (p.field and p.is_static) try self.method(p, ctor.?, true, keys[i]) else continue;
            if (!seen_static) self.initializerCoverage(class.static_range);
            seen_static = true;
        }
        return ctor.?;
    }

    // d8 exposes one initializer range per group even though the bytecode
    // evaluates each initializer independently in the correct order.
    fn initializerCoverage(self: *Compiler, range: [2]u32) void {
        if (!self.dialect.native_syntax) return;
        const info = self.children.items[self.children.items.len - 1].coverage orelse return;
        info.span = .{ .start = range[0], .end = range[1] };
    }

    fn inferredExpression(self: *Compiler, node: *Node, id: Name) Error!Reg {
        if (node.data == .group) return self.inferredExpression(node.data.group, id);
        if (node.data == .class) return self.classExpression(node.data.class.*, id, null);
        if (node.data == .function) return self.closure(node.data.function.*, node.data.function.kind == .function, id);
        return self.expression(node);
    }

    /// Build a contiguous range one operand at a time. Most expressions
    /// write the first free register themselves. Later operands have no
    /// reserved slots that could retain stale values across a suspension.
    fn appendOperand(self: *Compiler, node: *Node, inferred: ?Name) Error!void {
        const mark = self.next_reg;
        const result = if (inferred) |name| try self.inferredExpression(node, name) else try self.expression(node);
        self.next_reg = mark;
        const dst = try self.temp();
        try self.move(dst, result);
    }

    /// A logical expression can reuse its left operand's result slot.
    fn expressionInto(self: *Compiler, dst: Reg, node: *Node) Error!void {
        const mark = self.next_reg;
        std.debug.assert(dst < mark);
        try self.move(dst, try self.expression(node));
        self.next_reg = mark;
    }

    /// Evaluate the values left to right into a contiguous range. These
    /// plain fields cannot observe the fresh object before it is returned.
    /// Methods, spreads, duplicate names and computed keys keep the general
    /// path, which can update the object between initializer expressions.
    fn simpleObject(self: *Compiler, props: []const ast.Property, dst: Reg) Error!bool {
        if (props.len == 0 or props.len > @import("shapes.zig").max_fields) return false;
        var sparse = false;
        for (props, 0..) |p, i| {
            if (p.spread != .none or p.computed or p.kind != .normal or p.key.data != .string or
                (p.shorthand and p.value.data == .assign)) return false;
            const name = p.key.data.string;
            if (name.len > 128 or eq(name, "__proto__")) return false;
            if (name.len > 0 and std.ascii.isDigit(name[0])) sparse = true;
            for (props[0..i]) |prev| if (eq(prev.key.data.string, name)) return false;
        }
        const names = try self.out.alloc(Name, props.len);
        self.next_reg = dst;
        var array_pc: ?Reg = null;
        for (props, names) |p, *name| {
            name.* = try self.keep(p.key.data.string);
            const start = self.pc();
            try self.appendOperand(p.value, name.*);
            // A single constant array instruction has no user effects. Its
            // only consumer is the object below. Keep all other expressions
            // and the first allocation at this site in source order.
            if (array_pc == null and props.len <= @import("shapes.zig").inline_count and
                !sparse and !self.dialect.native_syntax and p.value.data == .array and self.pc() == start + 1)
            {
                const ins = self.insts.items[start];
                if (ins.op == .array and ins.e == 0 and ins.d == 0 and ins.c > @import("shapes.zig").inline_count)
                    array_pc = start;
            }
        }
        const site: Reg = @intCast(self.literals.items.len);
        try self.literals.append(self.a, .{ .names = names, .sparse_indices = sparse });
        var record = Inst{ .op = .object, .a = dst, .b = dst, .c = @intCast(props.len), .d = site };
        if (array_pc) |at| {
            // A suspended operand can survive a snapshot. The restored
            // program starts with fresh feedback, so keep a real array.
            for (self.insts.items[at + 1 ..]) |later| {
                if (later.op == .yield or later.op == .await_value) break;
            } else {
                const child = &self.insts.items[at];
                std.debug.assert(child.a >= dst and child.a < dst + props.len);
                const store = try self.out.create(@import("heap.zig").Properties.Store);
                store.* = .{ .array_field = .{ .pc = at, .index = @intCast(child.a - dst) } };
                child.record(.literal_store, store);
                record.record(.literal_store, store);
            }
        }
        // The object is published only after copying its fields.
        try self.emit(record);
        self.next_reg = dst + 1;
        return true;
    }

    fn array(self: *Compiler, items: ast.Nodes) Error!Reg {
        const dst = try self.temp();
        // A fresh array can share immutable program constants until its
        // first element mutation. A hole keeps its internal empty sentinel.
        literals: {
            if (items.len == 0) break :literals;
            var numeric = true;
            for (items) |item| switch (item.data) {
                .nil, .boolean, .hole, .string => numeric = false,
                .number => {},
                .unary => |u| if (!eq(u.op, "-") or u.operand.data != .number) break :literals,
                else => break :literals,
            };
            const base: Reg = @intCast(self.constants.items.len);
            try self.constants.ensureUnusedCapacity(self.a, items.len);
            for (items) |item| self.constants.appendAssumeCapacity(switch (item.data) {
                .nil => V.nil,
                .boolean => |b| V.boolean(b),
                .hole => V.empty,
                .number => |n| V.num(n),
                .unary => |u| V.num(-u.operand.data.number),
                .string => |s| try self.literalString(s),
                else => unreachable,
            });
            try self.emit(.{ .op = .array, .a = dst, .b = base, .c = @intCast(items.len), .feedback = if (numeric) .number else .generic });
            return dst;
        }
        fixed: {
            if (items.len == 0 or items.len > 64) break :fixed;
            var holes = false;
            for (items) |item| {
                if (item.data == .spread) break :fixed;
                if (item.data == .hole) holes = true;
            }
            self.next_reg = dst;
            for (items) |item| try self.appendOperand(item, null);
            try self.emit(.{ .op = .array, .a = dst, .b = dst, .c = @intCast(items.len), .e = if (holes) 2 else 1 });
            self.next_reg = dst + 1;
            return dst;
        }
        try self.emit(.{ .op = .array, .a = dst, .d = @intCast(items.len) });
        for (items) |item| {
            const spread = item.data == .spread;
            const mark = self.next_reg;
            const src = try self.expression(if (spread) item.data.spread.operand else item);
            try self.emit(.{ .op = if (spread) .spread else .push, .a = dst, .b = src });
            self.next_reg = mark;
        }
        return dst;
    }

    // Every use must carry the constant index. A later assignment
    // target or a default expression may itself evaluate arbitrary JS.
    fn markLiteralKey(self: *Compiler, key: Reg) Reg {
        const load_key = &self.insts.items[self.pc() - 1];
        if (load_key.op != .constant or load_key.a != key) return 0;
        load_key.c = 1;
        return load_key.b + 1;
    }

    fn member(self: *Compiler, m: ast.Member, chain: *Patches, node: *Node) Error!Reference {
        const super = m.base.data == .super;
        // The current receiver cannot be rebound after a successful
        // read. Retain the read for the derived-constructor TDZ check, but
        // use its stable slot through computed keys, arguments and stores.
        const base: Reg = if (super) try self.temp() else if (m.base.data == .id and eq(m.base.data.id, "this")) blk: {
            const old = self.loc;
            defer self.loc = old;
            self.loc = m.base.loc;
            try self.emit(.{ .op = .read_local, .a = 1, .b = 1 });
            break :blk 1;
        } else try self.chainExpr(m.base, chain);
        if (super) {
            const owner = self.ownerKind();
            if (owner == .script or owner == .module or owner == .function or m.key.data == .private_name)
                return self.fail("Unexpected super property access");
            // Resolve the receiver before evaluating the key. Lookup of
            // the home object's prototype happens after key evaluation.
            try self.emit(.{ .op = .read_local, .a = base, .b = 1 });
        }
        if (m.optional) {
            try chain.append(self.a, try self.jump(.if_nullish, base));
            try self.countRegion(node.loc.offset, node.end_offset);
        }
        const key = try self.expression(m.key);
        const literal_key = if (m.key.data == .string) self.markLiteralKey(key) else 0;
        if (super) try self.emit(.{ .op = .get_super, .a = base });
        return .{ .kind = .property, .index = base, .key = key, .literal_key = literal_key, .convert_key = m.key.data != .string, .receiver = if (super) 1 else none };
    }

    const Callee = struct { value: Reg, receiver: Reg };

    fn callee(self: *Compiler, n: *Node, chain: *Patches) Error!Callee {
        const unwrapped = n.unwrap();
        if (unwrapped.data == .id and !eq(unwrapped.data.id, "this")) {
            const ref = try self.resolve(unwrapped.data.id);
            return .{ .value = try self.read(ref), .receiver = ref.dynamic };
        }
        if (unwrapped.data == .member) {
            const ref = try self.member(unwrapped.data.member, chain, unwrapped);
            return .{ .value = try self.read(ref), .receiver = if (ref.receiver != none) ref.receiver else ref.index };
        }
        return .{ .value = try self.chainExpr(n, chain), .receiver = none };
    }

    fn ownerKind(self: *Compiler) bc.Kind {
        var scope = self;
        while (scope.kind == .arrow and scope.parent != null) scope = scope.parent.?;
        if (scope.kind == .arrow) if (scope.outer) |site| return site.owner;
        return if (scope.eval_scope) |site| site.owner else scope.kind;
    }

    fn evalSite(self: *Compiler) Error!*bc.EvalScope {
        var list: std.ArrayList(bc.EvalBinding) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var scope: ?*Compiler = self;
        while (scope) |owner| : (scope = owner.parent) {
            var i = owner.vars.items.len;
            while (i > 0) {
                i -= 1;
                const v = owner.vars.items[i];
                if (v.eval_new or (try seen.getOrPut(self.a, v.name)).found_existing or v.global) continue;
                const ref = try self.resolveStatic(v.name);
                if (ref.kind == .local) {
                    while (self.boxed.items.len <= ref.index) try self.boxed.append(self.a, false);
                    self.boxed.items[ref.index] = true;
                }
                var policy: @FieldType(bc.EvalBinding, "policy") = .outer;
                if (owner == self and v.kind != .self and !v.allow_var) {
                    policy = if (self.eval_scope != null and v.depth == 0) v.eval_policy else if (self.parameters or v.kind == .constant or v.kind == .lexical) .forbid else if (self.separate_vars and (v.kind == .parameter or v.implicit_args)) .outer else .reuse;
                }
                try list.append(self.a, .{ .name = v.name, .kind = v.kind, .from = .{ .local = ref.kind == .local, .index = ref.index }, .policy = policy });
            }
        }
        std.mem.reverse(bc.EvalBinding, list.items);
        const site = try self.out.create(bc.EvalScope);
        const saved = try self.out.dupe(bc.EvalBinding, list.items);
        for (saved) |*binding| binding.name = try self.keep(binding.name);
        site.* = .{ .bindings = saved, .env = try self.keep(self.env_name), .owner = self.ownerKind(), .forbid_arguments = self.forbid_arguments, .strict = self.strict };
        return site;
    }

    fn call(self: *Compiler, c: ast.Call, chain: *Patches, node: *Node) Error!Reg {
        const super = c.callee.data == .super;
        if (super and self.ownerKind() != .derived) return self.fail("Unexpected super call");
        const previous = self.immediate;
        defer self.immediate = previous;
        if (lazy.immediate(&c)) self.immediate = &c;
        const fn_ref = if (super) Callee{ .value = try self.temp(), .receiver = none } else try self.callee(c.callee, chain);
        if (super) try self.emit(.{ .op = .get_super, .a = fn_ref.value, .b = 1 });
        if (c.optional) {
            try chain.append(self.a, try self.jump(.if_nullish, fn_ref.value));
            try self.countRegion(node.loc.offset -| 2, node.end_offset);
        }
        var spread = false;
        for (c.args) |arg| if (arg.data == .spread) {
            spread = true;
        };
        var args: Reg = undefined;
        if (spread) {
            args = try self.array(c.args);
        } else {
            args = self.next_reg;
            for (c.args) |arg| try self.appendOperand(arg, null);
        }
        const dst = try self.temp();
        var site = Inst{
            .op = if (super) .call_super else if (c.construct) .construct else .call,
            .a = dst,
            .b = fn_ref.value,
            .c = fn_ref.receiver,
            .d = args,
            .e = if (spread) none else @intCast(c.args.len),
        };
        if (c.directEval()) site.record(.eval, try self.evalSite());
        // A call frame points at the called identifier or the property,
        // whereas a constructor frame starts at the new keyword.
        const old = self.loc;
        defer self.loc = old;
        if (!c.construct and !c.optional) {
            const target = c.callee;
            if (target.data == .id or super) {
                self.loc = target.loc;
            } else if (target.data == .member and !target.data.member.computed and target.data.member.key.data == .string) {
                self.loc = target.data.member.key.loc;
            }
        }
        try self.emit(site);
        return dst;
    }

    fn chainExpr(self: *Compiler, n: *Node, chain: *Patches) Error!Reg {
        self.expr_depth += 1;
        defer self.expr_depth -= 1;
        if (self.expr_depth > 512) return self.diag.exhaustedStack(self.loc);
        const prev = self.loc;
        self.loc = n.loc;
        defer self.loc = prev;
        return switch (n.data) {
            .member => |m| blk: {
                // Record only value reads. Assignment targets and method
                // receivers take different paths and require an object.
                const start = self.pc();
                const ref = try self.member(m, chain, n);
                const result = try self.read(ref);
                if (!m.optional and m.base.data == .id and eq(m.base.data.id, "arguments")) {
                    const base_inst = self.insts.items[start];
                    if (base_inst.op == .read_local and base_inst.a == ref.index)
                        try self.argument_reads.append(self.a, .{ .load = start, .get = self.pc() - 1 });
                }
                break :blk result;
            },
            .call => |c| self.call(c, chain, n),
            else => self.expression(n),
        };
    }

    fn finishChain(self: *Compiler, dst: Reg, chain: Patches, absent: V) Error!Reg {
        if (chain.items.len == 0) return dst;
        const skip = try self.jump(.jump, 0);
        self.patchAll(chain);
        try self.load(dst, absent);
        self.patch(skip);
        return dst;
    }

    fn template(self: *Compiler, t: ast.Template) Error!Reg {
        if (t.tag) |tag| {
            var chain: Patches = .empty;
            const fn_ref = try self.callee(tag, &chain);
            if (chain.items.len > 0) return self.fail("Invalid tagged template on optional chain");
            const count = 1 + t.parts.len / 2;
            const args = try self.temp();
            const cooked: Reg = @intCast(self.constants.items.len);
            for (t.parts, 0..) |part, i| {
                if (i % 2 != 0) continue;
                try self.constants.append(self.a, if (part.data == .empty) V.undef else try self.literalString(part.data.string));
            }
            const raw: Reg = @intCast(self.constants.items.len);
            for (t.raw) |part| try self.constants.append(self.a, try self.literalString(part.data.string));
            try self.emit(.{ .op = .template_object, .a = args, .b = cooked, .c = raw, .d = @intCast(t.raw.len) });

            for (t.parts, 0..) |part, i| if (i % 2 != 0) {
                try self.appendOperand(part, null);
            };
            const dst = try self.temp();
            try self.emit(.{ .op = .call, .a = dst, .b = fn_ref.value, .c = fn_ref.receiver, .d = args, .e = @intCast(count) });
            return dst;
        }
        const dst = try self.expression(t.parts[0]);
        for (t.parts[1..], 1..) |part, i| {
            const mark = self.next_reg;
            const value = try self.expression(part);
            if (i % 2 == 1) try self.emit(.{ .op = .to_string, .a = value, .b = value });
            try self.emit(.{ .op = .add, .a = dst, .b = dst, .c = value });
            self.next_reg = mark;
        }
        return dst;
    }

    fn binaryOp(self: *Compiler, op: Name) Error!Op {
        const ops = [_]struct { Name, Op }{
            .{ "+", .add },  .{ "-", .sub }, .{ "*", .mul },         .{ "/", .div },               .{ "%", .mod },  .{ "**", .pow },
            .{ "&", .band }, .{ "|", .bor }, .{ "^", .bxor },        .{ "<<", .shl },              .{ ">>", .shr }, .{ ">>>", .ushr },
            .{ "==", .eq },  .{ "!=", .ne }, .{ "===", .strict_eq }, .{ "!==", .strict_ne },       .{ "<", .lt },   .{ "<=", .le },
            .{ ">", .gt },   .{ ">=", .ge }, .{ "in", .has },        .{ "instanceof", .instance },
        };
        for (ops) |entry| if (eq(op, entry[0])) return entry[1];
        return self.fail("Unknown binary operator");
    }

    fn shortCircuit(op: Name) ?Op {
        if (eq(op, "&&")) return .if_false;
        if (eq(op, "||")) return .if_true;
        if (eq(op, "??")) return .if_not_nullish;
        return null;
    }

    /// A string literal has no side effects, so either order can use
    /// the same type check. Preserve the entire operand evaluation and
    /// its binding resolution, replacing only the final typeof operation.
    fn typeTest(self: *Compiler, pair: ast.Binary) Error!?Reg {
        if (!eq(pair.op, "===") and !eq(pair.op, "!==") and !eq(pair.op, "==") and !eq(pair.op, "!=")) return null;
        const a = pair.left.unwrap();
        const b = pair.right.unwrap();
        const expr = if (a.data == .string) b else a;
        const key = if (a.data == .string) a else b;
        if (key.data != .string or expr.data != .unary or !eq(expr.data.unary.op, "typeof")) return null;
        const dst = try self.expression(expr);
        const ins = &self.insts.items[self.pc() - 1];
        std.debug.assert(ins.op == .typeof and ins.a == dst);
        ins.op = .type_is;
        ins.c = @backingInt(bc.RuntimeType.parse(key.data.string));
        ins.d = @intFromBool(pair.op[0] == '!');
        return dst;
    }

    // Parser precedence climbing creates a left spine for x + y + z ...
    // Walk it iteratively so long chains never consume native stack space.
    // Each right operand still runs at its own point in evaluation order.
    fn binary(self: *Compiler, node: *Node) Error!Reg {
        var count: usize = 0;
        var first = node;
        while (first.data == .binary) : (first = first.data.binary.left) count += 1;
        var local: [8]*Node = undefined;
        const path = if (count <= local.len) local[0..count] else try self.a.alloc(*Node, count);
        var cursor = node;
        while (count > 0) : (cursor = cursor.data.binary.left) {
            count -= 1;
            path[count] = cursor;
        }
        var i: usize = 0;
        var dst: Reg = undefined;
        if (try self.typeTest(path[0].data.binary)) |reg| {
            dst = reg;
            i = 1;
        } else if (first.data == .string) {
            // Concatenate a constant prefix in one allocation. Reassociating
            // after a dynamic operand would change addition and coercions.
            var length = first.data.string.len;
            while (i < path.len) : (i += 1) {
                const b = path[i].data.binary;
                if (!eq(b.op, "+") or b.right.data != .string) break;
                length += b.right.data.string.len;
            }
            if (i == 0) {
                dst = try self.string(first.data.string);
            } else {
                const joined = try self.out.alloc(u8, length);
                var at = first.data.string.len;
                @memcpy(joined[0..at], first.data.string);
                for (path[0..i]) |part| {
                    const piece = part.data.binary.right.data.string;
                    @memcpy(joined[at..][0..piece.len], piece);
                    at += piece.len;
                }
                dst = try self.literal(try V.literal(self.out, joined));
            }
        } else if (first.data == .number) {
            var value = V.num(first.data.number);
            while (i < path.len and value.isNumber()) : (i += 1) {
                const b = path[i].data.binary;
                if (b.right.data != .number or shortCircuit(b.op) != null or eq(b.op, ",")) break;
                const op = try self.binaryOp(b.op);
                if (op == .has or op == .instance) break;
                value = arithmetic.binary(op, value.asNum(), b.right.data.number);
            }
            dst = try self.literal(value);
        } else dst = try self.expression(first);
        for (path[i..]) |part| {
            self.loc = part.loc;
            const b = part.data.binary;
            if (shortCircuit(b.op)) |test_op| {
                const skip = try self.jump(test_op, dst);
                try self.countRegion(part.loc.offset, part.end_offset);
                try self.expressionInto(dst, b.right);
                self.patch(skip);
            } else if (eq(b.op, ",")) {
                dst = try self.expression(b.right);
            } else {
                const op = try self.binaryOp(b.op);
                const mark = self.next_reg;
                const rhs = try self.expression(b.right);
                try self.emit(.{ .op = op, .a = dst, .b = dst, .c = rhs });
                self.next_reg = mark;
            }
        }
        return dst;
    }

    fn assignment(self: *Compiler, pair: ast.Binary) Error!Reg {
        if ((pair.left.data == .array or pair.left.data == .object) and eq(pair.op, "=")) {
            const src = try self.expression(pair.right);
            try self.bind(pair.left, src, false);
            return src;
        }
        if (pair.left.unwrap().data == .call and shortCircuit(pair.op[0 .. pair.op.len - 1]) != null) return self.fail("Invalid logical assignment target");
        var ref = try self.reference(pair.left);
        if (eq(pair.op, "=")) {
            const src = try self.inferredExpression(pair.right, if (pair.left.data == .id) pair.left.data.id else "");
            // A property assignment can supply a diagnostic name while
            // leaving the observable Function.prototype.name unchanged.
            if (self.dialect.d8 and pair.left.data == .member and pair.right.unwrap().data == .function) {
                const m = pair.left.data.member;
                const child = self.children.items[self.children.items.len - 1];
                if (child.name.len == 0 and m.base.data == .id and m.key.data == .string) {
                    (try child.ensureTables(self.out)).debug_name = try std.mem.concat(self.out, u8, &.{ m.base.data.id, ".", m.key.data.string });
                }
            }
            try self.write(ref, src, false);
            return src;
        }
        ref = try self.preparedAccess(ref);
        const dst = try self.read(ref);
        const op = pair.op[0 .. pair.op.len - 1];
        if (shortCircuit(op)) |test_op| {
            const skip = try self.jump(test_op, dst);
            try self.move(dst, try self.inferredExpression(pair.right, if (pair.left.data == .id) pair.left.data.id else ""));
            try self.write(ref, dst, false);
            self.patch(skip);
        } else {
            const rhs = try self.expression(pair.right);
            try self.emit(.{ .op = try self.binaryOp(op), .a = dst, .b = dst, .c = rhs });
            try self.write(ref, dst, false);
        }
        return dst;
    }

    fn unary(self: *Compiler, u: ast.Unary) Error!Reg {
        const n = u.operand.unwrap();
        if (eq(u.op, "++") or eq(u.op, "--")) {
            const ref = try self.preparedAccess(try self.reference(n));
            const before = try self.read(ref);
            try self.emit(.{ .op = .to_numeric, .a = before, .b = before });
            const after = try self.temp();
            try self.emit(.{ .op = if (eq(u.op, "++")) .inc else .dec, .a = after, .b = before });
            try self.write(ref, after, false);
            return if (u.post) before else after;
        }
        if (eq(u.op, "delete")) {
            if (n.data == .member) {
                if (n.data.member.key.data == .private_name) return self.fail("Cannot delete private field");
                var chain: Patches = .empty;
                const ref = try self.member(n.data.member, &chain, n);
                const result = try self.temp();
                try self.emit(.{ .op = .remove, .a = result, .b = ref.index, .c = if (ref.receiver != none) ref.key else try self.keyForAccess(ref), .d = @intFromBool(ref.receiver != none), .e = ref.literal_key });
                return self.finishChain(result, chain, V.yes);
            }
            if (n.data == .id and !eq(n.data.id, "this")) {
                const ref = try self.resolve(n.data.id);
                if (self.strict) return self.fail("Delete of an identifier in strict mode");
                const dst = try self.temp();
                const dynamic = if (ref.dynamic != none) try self.jump(.if_defined, ref.dynamic) else none;
                if (ref.kind == .global) try self.emit(.{ .op = .delete_global, .a = dst, .b = ref.index }) else try self.load(dst, V.no);
                if (dynamic != none) {
                    const skip = try self.jump(.jump, 0);
                    self.patch(dynamic);
                    try self.emit(.{ .op = .remove, .a = dst, .b = ref.dynamic, .c = ref.dynamic_key });
                    self.patch(skip);
                }
                return dst;
            }
            _ = try self.expression(n);
            return self.literal(V.yes);
        }
        if (eq(u.op, "typeof") and n.data == .id and !eq(n.data.id, "this")) {
            const ref = try self.resolve(n.data.id);
            // Only an unresolvable global produces undefined here. A TDZ
            // or an exception from a resolved property must still escape.
            const dst = if (ref.kind == .global) try self.readBinding(ref, true) else try self.read(ref);
            try self.emit(.{ .op = .typeof, .a = dst, .b = dst });
            return dst;
        }
        const mark = self.next_reg;
        const src = try self.expression(u.operand);
        if (eq(u.op, "void")) return self.literal(V.undef);
        if (eq(u.op, "yield*")) {
            const iter = try self.temp();
            const step = try self.temp();
            const done = try self.temp();
            const result = try self.temp();
            const sent = try self.literal(V.undef);
            const command = try self.literal(V.undef);
            const async_flag: Reg = @intFromBool(self.async_generator);
            try self.emit(.{ .op = .iterator, .a = iter, .b = src, .c = 3, .d = async_flag });
            const head = self.pc();
            try self.emit(.{ .op = .delegate, .a = step, .b = iter, .c = sent, .d = command, .e = async_flag });
            if (self.async_generator) try self.emit(.{ .op = .await_value, .a = step, .b = step });
            try self.emit(.{ .op = .delegate_result, .a = result, .b = step, .c = done, .d = async_flag });
            const exit = try self.jump(.if_true, done);
            try self.emit(.{ .op = .yield, .a = sent, .b = result, .d = command, .e = @intFromBool(!self.async_generator) });
            try self.emit(.{ .op = .loop, .a = head });
            self.patch(exit);
            const normal = try self.jump(.if_false, command);
            try self.unwind(null);
            try self.emit(.{ .op = .ret, .a = result });
            self.patch(normal);
            return result;
        }
        const op: Op = if (eq(u.op, "!")) .not else if (eq(u.op, "~")) .bnot else if (eq(u.op, "-")) .neg else if (eq(u.op, "+")) .pos else if (eq(u.op, "await")) .await_value else if (eq(u.op, "yield")) .yield else .typeof;
        if (op == .yield and self.async_generator) try self.emit(.{ .op = .await_value, .a = src, .b = src, .e = mark << 1 });
        if (op == .yield and self.finalizer != null) {
            const returning = try self.literal(V.no);
            try self.emit(.{ .op = .yield, .a = src, .b = src, .c = returning });
            const normal = try self.jump(.if_false, returning);
            try self.unwind(null);
            try self.emit(.{ .op = .ret, .a = src });
            self.patch(normal);
        } else if (op == .yield or op == .await_value) {
            // The operand has been consumed. Resumption supplies a fresh
            // value for src. Keep any surrounding expression's inputs.
            try self.emit(.{ .op = op, .a = src, .b = src, .e = mark << 1 });
        } else try self.emit(.{ .op = op, .a = src, .b = src });
        return src;
    }

    /// Long right-associative conditional chains share one result and
    /// one set of temporaries. Only the selected arm runs. Join directly
    /// at the end instead of copying through each enclosing expression.
    fn conditionalChain(self: *Compiler, root: *Node) Error!Reg {
        const dst = try self.temp();
        const mark = self.next_reg;
        var joins: Patches = .empty;
        var item = root;
        while (item.data == .conditional) {
            self.loc = item.loc;
            const branch = item.data.conditional;
            const otherwise = try self.testCondition(branch.condition, .if_false, none);
            self.next_reg = mark;
            try self.countRegion(item.loc.offset, branch.yes.end_offset);
            try self.move(dst, try self.expression(branch.yes));
            try joins.append(self.a, try self.jump(.jump, 0));
            self.patchCondition(otherwise);
            self.next_reg = mark;
            try self.countRegion(branch.alternative, item.end_offset);
            item = branch.no.?;
        }
        try self.move(dst, try self.expression(item));
        self.next_reg = mark;
        self.patchAll(joins);
        return dst;
    }

    fn expression(self: *Compiler, n: *Node) Error!Reg {
        self.expr_depth += 1;
        defer self.expr_depth -= 1;
        if (self.expr_depth > 512) return self.diag.exhaustedStack(self.loc);
        const prev = self.loc;
        self.loc = n.loc;
        defer self.loc = prev;
        switch (n.data) {
            .empty => return self.literal(V.undef),
            .hole => return self.literal(V.empty),
            .nil => return self.literal(V.nil),
            .boolean => |b| return self.literal(V.boolean(b)),
            .number => |v| return self.literal(V.num(v)),
            .string => |v| return self.string(v),
            .bigint => |v| {
                const dst = try self.temp();
                try self.emit(.{ .op = .bigint, .a = dst, .b = try self.keyId(v) });
                return dst;
            },
            .regexp => |re| {
                const dst = try self.temp();
                const program = @import("pattern.zig").compileWith(self.out, try self.keep(re.pattern), try self.keep(re.flags), self.dialect) catch |err| switch (err) {
                    error.NonLinear => return self.fail("Invalid regular expression: Cannot be executed in linear time"),
                    error.UnterminatedGroup => return self.fail(if (self.dialect.d8) try std.mem.concat(self.a, u8, &.{ "Invalid regular expression: /", re.pattern, "/", re.flags, ": Unterminated group" }) else "Invalid regular expression"),
                    error.InvalidPattern, error.NegatedStringSet => return self.fail("Invalid regular expression"),
                    else => return error.OutOfMemory,
                };
                try self.patterns.append(self.a, program);
                try self.emit(.{ .op = .regexp, .a = dst, .b = @intCast(self.patterns.items.len - 1) });
                return dst;
            },
            .id => |id| {
                if (eq(id, "this")) {
                    const dst = try self.temp();
                    try self.emit(.{ .op = .read_local, .a = dst, .b = 1 });
                    return dst;
                }
                return self.read(try self.resolve(id));
            },
            .private_name => |name| {
                const ref = try self.resolve(name);
                if (ref.kind == .global) return self.fail("Private field must be declared in an enclosing class");
                return self.read(ref);
            },
            .import_meta => {
                const dst = try self.temp();
                try self.emit(.{ .op = .import_meta, .a = dst });
                return dst;
            },
            .dynamic_import => |d| {
                const dst = try self.temp();
                const spec = try self.expression(d.specifier);
                const opts = if (d.options) |opt| try self.expression(opt) else try self.literal(V.undef);
                try self.emit(.{ .op = .dynamic_import, .a = dst, .b = spec, .c = opts, .d = @backingInt(d.phase) });
                return dst;
            },
            .intrinsic => |op| {
                // Evaluate the receiver and arguments once, in source
                // order. %Call uses ordinary call feedback and tiering.
                if (op.kind == .Call or op.kind == .Apply or op.kind == .SetGeneratorScopeVariableValue) {
                    const start = self.next_reg;
                    for (op.args) |arg| try self.appendOperand(arg, null);
                    const dst = try self.temp();
                    if (op.kind == .Call) {
                        try self.emit(.{ .op = .call, .a = dst, .b = start, .c = start + 1, .d = start + 2, .e = @intCast(op.args.len - 2) });
                    } else try self.emit(.{ .op = .intrinsic, .a = dst, .b = @backingInt(op.kind), .c = start });
                    return dst;
                }
                const first = if (op.args.len > 0) try self.expression(op.args[0]) else none;
                const second = if (op.args.len > 1) try self.expression(op.args[1]) else none;
                // The optional V8 inline-allocation switch has no matching
                // Bubali tier. Evaluate it for its side effects in call order.
                if (op.args.len == 3) _ = try self.expression(op.args[2]);
                const dst = try self.temp();
                if (op.kind.operator()) |inst| {
                    try self.emit(.{ .op = inst, .a = dst, .b = first, .c = second });
                } else {
                    try self.emit(.{ .op = .intrinsic, .a = dst, .b = @backingInt(op.kind), .c = first, .d = second });
                }
                return dst;
            },
            .new_target => {
                if (self.ownerKind() == .script or self.ownerKind() == .module) return self.fail("new.target outside a function");
                const dst = try self.temp();
                try self.move(dst, 2);
                return dst;
            },
            .group => |inner| return self.expression(inner),
            .array => |items| return self.array(items),
            .object => |props| {
                const dst = try self.temp();
                if (try self.simpleObject(props, dst)) return dst;
                try self.emit(.{ .op = .object, .a = dst });
                var has_proto = false;
                const mark = self.next_reg;
                for (props) |p| {
                    if (p.spread == .none and !p.computed and !p.shorthand and p.kind == .normal and p.key.data == .string and eq(p.key.data.string, "__proto__")) {
                        if (has_proto) return self.fail("Duplicate __proto__ property");
                        has_proto = true;
                    }
                    try self.method(p, dst, false, null);
                    self.releaseTemps(mark);
                }
                return dst;
            },
            .template => |t| return self.template(t.*),
            .function => |f| return self.closure(f.*, f.kind == .function, ""),
            .class => |c| return self.classExpression(c.*, "", null),
            .call, .member => {
                var chain: Patches = .empty;
                const result = try self.chainExpr(n, &chain);
                return self.finishChain(result, chain, V.undef);
            },
            .unary => |u| return self.unary(u),
            .binary => return self.binary(n),
            .assign => |b| return self.assignment(b),
            .conditional => |b| {
                if (b.no.?.data == .conditional) return self.conditionalChain(n);
                const otherwise = try self.testCondition(b.condition, .if_false, none);
                const dst = self.next_reg;
                try self.countRegion(n.loc.offset, b.yes.end_offset);
                try self.appendOperand(b.yes, null);
                const skip = try self.jump(.jump, 0);
                self.patchCondition(otherwise);
                self.next_reg = dst;
                try self.countRegion(b.alternative, n.end_offset);
                try self.appendOperand(b.no.?, null);
                self.patch(skip);
                return dst;
            },
            else => return self.fail("Invalid expression"),
        }
    }

    fn hoistVars(self: *Compiler, n: *Node) Error!void {
        switch (n.data) {
            .declaration => |d| if (d.kind == .variable) {
                const saved = self.loc;
                if (self.debug_generator) self.loc = n.loc;
                defer self.loc = saved;
                for (d.vars) |v| try self.declarePattern(v.target, .variable);
            },
            .block => |items| for (items) |item| try self.hoistVars(item),
            .loop => |l| {
                if (l.init) |init| try self.hoistVars(init);
                try self.hoistVars(l.body);
            },
            .for_each => |l| {
                try self.hoistVars(l.target);
                try self.hoistVars(l.body);
            },
            .label => |label| try self.hoistVars(label.body),
            .with => |w| try self.hoistVars(w.body),
            .branch => |b| {
                try self.hoistVars(b.yes);
                if (b.no) |other| try self.hoistVars(other);
            },
            .selection => |s| for (s.cases) |case| {
                for (case.body) |item| try self.hoistVars(item);
            },
            .attempt => |t| {
                try self.hoistVars(t.body);
                if (t.handler) |h| try self.hoistVars(h);
                if (t.finalizer) |f| try self.hoistVars(f);
            },
            else => {},
        }
    }

    fn annexBindings(self: *Compiler, nodes: ast.Nodes) Error!void {
        next: for (try annex.candidates(self.a, nodes, self.dialect.d8)) |node| {
            const name = node.data.fn_decl.name;
            for (self.vars.items) |v| {
                if (!eq(v.name, name)) continue;
                if (self.eval_scope != null and v.depth == 0) {
                    if (v.eval_policy == .forbid) continue :next;
                } else if (v.kind == .constant or v.kind == .lexical or v.kind == .parameter) continue :next;
            }
            const before = self.pc();
            try self.declare(name, .variable);
            if (before != self.pc() and self.insts.items[before].op == .declare_global)
                self.insts.items[before].c = 1;
            try self.legacy_copies.put(self.a, node, {});
        }
        self.root_len = self.vars.items.len;
    }

    fn copyBlockFunction(self: *Compiler, n: *Node) Error!void {
        if (!self.legacy_copies.contains(n)) return;
        const name = n.data.fn_decl.name;
        const value = try self.read(try self.resolveStatic(name));
        // Set the variable environment directly, even inside a catch or
        // with statement that shadows the same identifier.
        const all = self.vars.items;
        const names = self.names;
        self.names = .empty;
        self.vars.items = self.vars.items[0..self.root_len];
        defer {
            self.names = names;
            self.vars.items = all;
        }
        const dest = try self.variableBinding(name, true);
        if (dest.kind == .global and dest.dynamic == none) {
            try self.emit(.{ .op = .write_global, .a = dest.index, .b = value, .d = 1 });
        } else try self.write(dest, value, false);
    }

    fn predeclare(self: *Compiler, stmt: *Node) Error!void {
        const n = annex.unlabel(stmt);
        self.loc = n.loc;
        switch (n.data) {
            .declaration => |d| if (d.kind != .variable) {
                for (d.vars) |v| try self.declarePattern(v.target, d.kind);
            },
            .fn_decl => |f| {
                const block = self.depth > 0 and !(self.eval_scope != null and self.depth == 1);
                const ordinary = block and !self.strict and !f.generator and !f.async_fn;
                if (ordinary) for (self.vars.items) |v| {
                    if (v.depth == self.depth and v.block_function and eq(f.name, v.name)) return;
                };
                try self.declare(f.name, if (block) .lexical else .function);
                if (ordinary) self.vars.items[self.vars.items.len - 1].block_function = true;
            },
            .class_decl => |c| try self.declare(c.name, .lexical),
            else => {},
        }
    }

    fn variableBinding(self: *Compiler, name: Name, root: bool) Error!Reference {
        if (self.eval_scope) |site| if (!self.strict and root and self.env_name.len != 0) {
            for (site.bindings) |v| if (eq(v.name, name) and v.policy == .reuse) return self.resolveStatic(name);
            return .{ .kind = .property, .index = try self.read(try self.resolveStatic(self.env_name)), .key = try self.string(name) };
        };
        return self.resolveStatic(name);
    }

    fn initFunction(self: *Compiler, f: ast.Function) Error!void {
        const fn_value = try self.closure(f, false, "");
        var scope = self.matches(f.name);
        const binding = if (self.debug_generator) scope.next() else null;
        const was_used = if (binding) |i| self.vars.items[i].used else false;
        try self.write(try self.variableBinding(f.name, self.depth == 1), fn_value, true);
        // Initializing a declaration alone does not expose its function.
        if (binding) |i| if (self.vars.items[i].kind == .function) {
            self.vars.items[i].used = was_used;
        };
    }

    fn statements(self: *Compiler, nodes: ast.Nodes, root: bool) Error!void {
        const start = self.vars.items.len;
        if (!root) self.depth += 1;
        defer if (!root) {
            self.depth -= 1;
            self.leaveScope(start);
        };
        if (root) for (nodes) |n| try self.hoistVars(n);
        for (nodes) |n| try self.predeclare(n);
        if (root and !self.strict) try self.annexBindings(nodes);
        var mark = self.next_reg;
        for (nodes) |stmt| {
            const n = annex.unlabel(stmt);
            if (n.data != .fn_decl) continue;
            self.loc = n.loc;
            try self.initFunction(n.data.fn_decl.*);
            self.next_reg = mark;
        }
        // Instantiation makes hoisted functions visible through live bindings.
        // Resume the same frame after linking the module graph.
        if (root and (self.kind == .module or (self.debug_generator and self.debug_body_depth == 0))) try self.emit(.{ .op = .generator_start });
        var disposal: ast.Disposal = .none;
        for (nodes) |n| if (n.data == .declaration and n.data.declaration.disposal != .none) {
            disposal = n.data.declaration.disposal;
            if (disposal == .asynchronous) break;
        };
        var cleanup_scope: Finally = undefined;
        if (disposal != .none) try self.beginCleanup(&cleanup_scope, none, disposal == .asynchronous);
        mark = self.next_reg;
        for (nodes, 0..) |n, i| {
            try self.statement(n, "");
            if (self.dialect.coverage == .block and i + 1 < nodes.len) switch (n.data) {
                .ret, .throw, .jump, .branch, .loop, .for_each, .selection, .attempt => {
                    // A continuation runs up to the next independent edge.
                    // A do-while condition is skipped by an abrupt body exit.
                    const begin = if (n.data == .loop and n.data.loop.post) n.data.loop.body.end_offset else n.end_offset;
                    var end = self.region_end;
                    for (nodes[i + 1 ..]) |next| {
                        if (next.data == .branch) {
                            end = next.data.branch.yes.loc.offset;
                            break;
                        }
                        if (next.data == .ret or next.data == .throw or next.data == .jump) {
                            end = next.end_offset;
                            break;
                        }
                    }
                    try self.countRegion(begin, end);
                },
                else => {},
            };
            self.next_reg = mark;
        }
        if (disposal != .none) try self.endCleanup(&cleanup_scope);
    }

    fn loop(self: *Compiler, l: ast.Loop, label: Name) Error!void {
        const start = self.vars.items.len;
        self.depth += 1;
        defer {
            self.depth -= 1;
            self.leaveScope(start);
        }
        var flow = Flow{ .parent = self.flow, .label = label, .can_continue = true, .finalizer = self.finalizer };
        self.flow = &flow;
        defer self.flow = flow.parent;
        const disposal = if (l.init != null and l.init.?.data == .declaration) l.init.?.data.declaration.disposal else ast.Disposal.none;
        var guard: Finally = undefined;
        if (disposal != .none) {
            try self.beginCleanup(&guard, none, disposal == .asynchronous);
            flow.finalizer = &guard;
        }
        if (l.init) |init| {
            if (init.data == .declaration) {
                try self.predeclare(init);
                try self.statement(init, "");
                if (init.data.declaration.kind == .lexical) {
                    for (self.vars.items[start..]) |v| try self.emit(.{ .op = .clone_local, .a = v.index });
                }
            } else _ = try self.expression(init);
        }
        const head = self.pc();
        var exits = if (!l.post and l.condition != null) try self.testCondition(l.condition.?, .if_false, none) else none;
        try self.countRegion(l.body.loc.offset, l.body.end_offset);
        try self.statement(l.body, "");
        self.patchAll(flow.continues);
        for (self.vars.items[start..]) |v| try self.emit(.{ .op = .clone_local, .a = v.index });
        if (l.update) |update| _ = try self.expression(update);
        if (l.post) exits = try self.testCondition(l.condition.?, .if_false, none);
        try self.emit(.{ .op = .loop, .a = head });
        self.patchCondition(exits);
        self.patchAll(flow.breaks);
        if (disposal != .none) try self.endCleanup(&guard);
    }

    fn iteratorStep(self: *Compiler, iter: Reg, value: Reg, done: Reg, async_iter: bool, delegate: bool) Error!void {
        if (!async_iter) {
            try self.emit(.{ .op = .next, .a = value, .b = iter, .c = done, .d = @intFromBool(delegate) });
        } else {
            const step = try self.temp();
            try self.emit(.{ .op = .next_async, .a = step, .b = iter });
            try self.emit(.{ .op = .await_value, .a = step, .b = step });
            try self.emit(.{ .op = .unpack_step, .a = value, .b = step, .c = done, .d = iter, .e = @intFromBool(delegate) });
        }
    }

    fn forEach(self: *Compiler, l: ast.ForEach, label: Name) Error!void {
        const start = self.vars.items.len;
        self.depth += 1;
        defer {
            self.depth -= 1;
            self.leaveScope(start);
        }
        var flow = Flow{ .parent = self.flow, .label = label, .can_continue = true, .finalizer = self.finalizer };
        self.flow = &flow;
        defer self.flow = flow.parent;
        const decl = l.target.data == .declaration;
        if (decl) {
            try self.predeclare(l.target);
            if (l.target.data.declaration.kind == .variable) {
                try self.checkVar(l.target.data.declaration.vars[0].target);
                if (l.target.data.declaration.vars[0].init != null) try self.statement(l.target, "");
            }
        }
        const src = try self.expression(l.source);
        const iter = try self.temp();
        const value = try self.temp();
        const done = try self.temp();
        try self.emit(.{ .op = .iterator, .a = iter, .b = src, .c = if (l.async_iter) 2 else @intFromBool(l.keys) });
        const head = self.pc();
        try self.iteratorStep(iter, value, done, l.async_iter, false);
        const finished = try self.jump(.if_true, done);
        var guard: Finally = undefined;
        if (!l.keys) {
            try self.beginCleanup(&guard, iter, l.async_iter);
            flow.finalizer = &guard;
        }
        for (self.vars.items[start..]) |v| try self.emit(.{ .op = .declare_local, .a = v.index });
        const disposal = if (decl) l.target.data.declaration.disposal else ast.Disposal.none;
        var scope: Finally = undefined;
        if (disposal != .none) {
            try self.beginCleanup(&scope, none, disposal == .asynchronous);
            try self.emit(.{ .op = .resource_add, .a = scope.stack, .b = value, .c = @intFromBool(disposal == .asynchronous) });
        }
        try self.bind(if (decl) l.target.data.declaration.vars[0].target else l.target, value, decl);
        try self.countRegion(l.body.loc.offset, l.body.end_offset);
        try self.statement(l.body, "");
        if (disposal != .none) try self.endCleanup(&scope);
        self.patchAll(flow.continues);
        try self.emit(.{ .op = .loop, .a = head });
        self.patchAll(flow.breaks);
        if (!l.keys) try self.endCleanup(&guard);
        self.patch(finished);
    }

    fn selection(self: *Compiler, s: ast.Switch, label: Name) Error!void {
        const value = try self.expression(s.value);
        const start = self.vars.items.len;
        self.depth += 1;
        defer {
            self.depth -= 1;
            self.leaveScope(start);
        }
        var flow = Flow{ .parent = self.flow, .label = label, .can_continue = false, .finalizer = self.finalizer };
        self.flow = &flow;
        defer self.flow = flow.parent;
        for (s.cases) |case| for (case.body) |n| try self.predeclare(n);
        // Keep the discriminant and the shared lexical scope across cases.
        // Each test and statement can reuse everything above them, even
        // when control falls through to the next case.
        const mark = self.next_reg;
        for (s.cases) |case| for (case.body) |stmt| {
            const n = annex.unlabel(stmt);
            if (n.data == .fn_decl) try self.initFunction(n.data.fn_decl.*);
            self.next_reg = mark;
        };
        const jumps = try self.a.alloc(Reg, s.cases.len);
        for (s.cases, 0..) |case, i| {
            if (case.condition) |condition| {
                const cmp = try self.temp();
                const begin = self.pc();
                try self.emit(.{ .op = .strict_eq, .a = cmp, .b = value, .c = try self.expression(condition) });
                jumps[i] = try self.testJump(.if_true, cmp, if (self.layout == .v2) null else begin, mark);
            }
        }
        const fallback = try self.jump(.jump, 0);
        var has_default = false;
        for (s.cases, 0..) |case, i| {
            if (case.condition == null) has_default = true;
            self.patch(if (case.condition == null) fallback else jumps[i]);
            try self.countRegion(case.range[0], case.range[1]);
            for (case.body) |n| {
                try self.statement(n, "");
                self.releaseTemps(mark);
            }
        }
        if (!has_default) self.patch(fallback);
        self.patchAll(flow.breaks);
    }

    fn handleRange(self: *Compiler, start: Reg, id: Reg) void {
        for (self.insts.items[start..]) |*ins| if (ins.handler == id) {
            ins.handler = self.pc();
        };
    }

    fn beginCleanup(self: *Compiler, f: *Finally, iter: Reg, async_flag: bool) Error!void {
        const stack = if (iter == none) try self.temp() else none;
        if (stack != none) try self.emit(.{ .op = .resource_new, .a = stack, .b = @intFromBool(async_flag) });
        f.* = .{
            .parent = self.finalizer,
            .handler = self.handler,
            .flow = self.flow,
            .depth = self.depth,
            .binding_count = self.vars.items.len,
            .start = self.pc(),
            .iterator = iter,
            .stack = stack,
            .asynchronous = async_flag,
        };
        self.finalizer = f;
        self.handler -= 1;
    }

    // A pending throw wins over errors from IteratorClose. Disposable
    // resources instead combine failures in reverse order via SuppressedError.
    fn cleanup(self: *Compiler, f: *Finally, reason: Reg) Error!void {
        const parent = self.handler;
        if (f.iterator != none) {
            const start = self.pc();
            if (reason != none) self.handler -= 1;
            if (f.asynchronous) {
                const promise = try self.temp();
                try self.emit(.{ .op = .close_async, .a = promise, .b = f.iterator });
                const skip = try self.jump(.if_nullish, promise);
                try self.emit(.{ .op = .await_value, .a = promise, .b = promise });
                try self.emit(.{ .op = .close_check, .a = promise });
                self.patch(skip);
            } else try self.emit(.{ .op = .close, .a = f.iterator });
            if (reason != none) {
                const done = try self.jump(.jump, 0);
                self.handleRange(start, self.handler);
                self.handler = parent;
                try self.emit(.{ .op = .catch_value, .a = try self.temp() });
                self.patch(done);
                try self.emit(.{ .op = .throw, .a = reason });
            }
            return;
        }
        if (reason != none) try self.emit(.{ .op = .resource_error, .a = f.stack, .b = reason });
        const promise = try self.temp();
        const next = self.pc();
        try self.emit(.{ .op = .resource_next, .a = promise, .b = f.stack });
        if (f.asynchronous) {
            const done = try self.jump(.if_nullish, promise);
            const start = self.pc();
            self.handler -= 1;
            try self.emit(.{ .op = .await_value, .a = promise, .b = promise });
            try self.emit(.{ .op = .jump, .a = next });
            self.handleRange(start, self.handler);
            self.handler = parent;
            try self.emit(.{ .op = .catch_value, .a = promise });
            try self.emit(.{ .op = .resource_error, .a = f.stack, .b = promise });
            try self.emit(.{ .op = .jump, .a = next });
            self.patch(done);
        }
    }

    fn endCleanup(self: *Compiler, f: *Finally) Error!void {
        const jump_normal = try self.jump(.jump, 0);
        self.handleRange(f.start, self.handler);
        self.handler = f.handler;
        self.finalizer = f.parent;
        const reason = try self.temp();
        try self.emit(.{ .op = .catch_value, .a = reason });
        try self.cleanup(f, reason);
        self.patch(jump_normal);
        try self.cleanup(f, none);
    }

    fn finallyBody(self: *Compiler, f: *Finally) Error!void {
        if (f.body == null) {
            const saved = self.handler;
            self.handler = f.handler;
            defer self.handler = saved;
            return self.cleanup(f, none);
        }
        const outer = self.finalizer;
        const prev_handler = self.handler;
        const prev_flow = self.flow;
        const depth = self.depth;
        const saved = try self.a.dupe(Var, self.vars.items[f.binding_count..]);
        self.leaveScope(f.binding_count);
        defer {
            self.finalizer = outer;
            self.handler = prev_handler;
            self.depth = depth;
            self.flow = prev_flow;
        }
        errdefer {
            // Enclosing scopes still unwind to their original binding marks.
            // leaveScope retained capacity, so even an OOM can restore them.
            self.vars.items.len = f.binding_count;
            self.vars.appendSliceAssumeCapacity(saved);
        }
        self.depth = f.depth;
        self.flow = f.flow;
        self.handler = f.handler;
        self.finalizer = f.parent;
        const completion = try self.temp();
        try self.move(completion, 0);
        if (self.kind == .script) try self.load(0, V.undef);
        try self.statement(f.body.?, "");
        try self.move(0, completion);
        for (saved) |v| try self.addVar(v);
    }

    fn unwind(self: *Compiler, until: ?*Finally) Error!void {
        var current = self.finalizer;
        while (current != until) {
            const f = current orelse break;
            try self.finallyBody(f);
            current = f.parent;
        }
    }

    fn attempt(self: *Compiler, t: ast.Try) Error!void {
        const parent = self.handler;
        const prev = self.finalizer;
        var finalizer: Finally = undefined;
        if (t.finalizer) |block| {
            finalizer = .{
                .body = block,
                .parent = prev,
                .binding_count = self.vars.items.len,
                .depth = self.depth,
                .handler = parent,
                .flow = self.flow,
            };
            self.finalizer = &finalizer;
        }
        const start = self.pc();
        self.handler = parent - 1;
        try self.statement(t.body, "");
        const skip_catch = try self.jump(.jump, 0);
        if (t.handler) |handler| {
            self.handleRange(start, parent - 1);
            self.handler = if (t.finalizer != null) parent - 2 else parent;
            try self.countRegion(t.catch_start, if (t.finalizer != null) t.finally_start else handler.end_offset);
            const mark = self.vars.items.len;
            self.depth += 1;
            if (self.kind == .script) try self.load(0, V.undef);
            const exception = try self.temp();
            try self.emit(.{ .op = .catch_value, .a = exception });
            if (t.binding) |binding| {
                const saved = self.debug_range;
                self.debug_range = .{ t.binding_start, handler.end_offset };
                defer self.debug_range = saved;
                try self.declarePattern(binding, .lexical);
                for (self.vars.items[mark..]) |*v| {
                    v.catch_binding = true;
                    v.allow_var = binding.data == .id;
                }
                try self.bind(binding, exception, true);
            }
            try self.statement(handler, "");
            self.depth -= 1;
            self.leaveScope(mark);
        }
        if (t.finalizer != null) {
            const skip_error = try self.jump(.jump, 0);
            self.handleRange(start, if (t.handler == null) parent - 1 else parent - 2);
            self.handler = parent;
            const exception = try self.temp();
            try self.emit(.{ .op = .catch_value, .a = exception });
            try self.finallyBody(&finalizer);
            try self.emit(.{ .op = .throw, .a = exception });
            self.patch(skip_catch);
            self.patch(skip_error);
            try self.finallyBody(&finalizer);
        } else self.patch(skip_catch);
        self.handler = parent;
        self.finalizer = prev;
    }

    fn statement(self: *Compiler, n: *Node, label: Name) Error!void {
        self.loc = n.loc;
        if (label.len != 0 and n.data != .loop and n.data != .for_each and n.data != .selection) {
            var flow = Flow{ .parent = self.flow, .label = label, .can_continue = false, .labeled_only = true, .finalizer = self.finalizer };
            var next = n;
            while (next.data == .label) next = next.data.label.body;
            flow.loop_alias = next.data == .loop or next.data == .for_each;
            self.flow = &flow;
            defer self.flow = flow.parent;
            try self.statement(n, "");
            self.patchAll(flow.breaks);
            return;
        }
        if (self.kind == .script) switch (n.data) {
            .branch, .selection, .loop, .for_each, .attempt => try self.load(0, V.undef),
            else => {},
        };
        switch (n.data) {
            .empty => {},
            .block => |nodes| {
                const end = self.region_end;
                self.region_end = n.end_offset;
                defer self.region_end = end;
                const saved = self.debug_range;
                self.debug_range = .{ n.loc.offset, n.end_offset };
                defer self.debug_range = saved;
                try self.statements(nodes, false);
            },
            .expression => |expr| {
                const value = try self.expression(expr);
                if (self.kind == .script) try self.move(0, value);
            },
            .declaration => |d| for (d.vars) |v| {
                const mark = self.next_reg;
                defer self.releaseTemps(mark);
                if (d.kind == .variable) try self.checkVar(v.target);
                if (d.kind == .variable and v.init == null) continue;
                const prepared = if (d.kind == .variable and v.target.data == .id) try self.resolve(v.target.data.id) else null;
                const src = if (v.init) |init| try self.inferredExpression(init, if (v.target.data == .id) v.target.data.id else "") else try self.literal(V.undef);
                if (d.disposal != .none) {
                    const guard = self.finalizer orelse return self.fail("Invalid resource declaration");
                    if (guard.stack == none) return self.fail("Missing resource scope");
                    try self.emit(.{ .op = .resource_add, .a = guard.stack, .b = src, .c = @intFromBool(d.disposal == .asynchronous) });
                }
                if (prepared) |ref| try self.write(ref, src, false) else try self.bind(v.target, src, d.kind != .variable);
            },
            .fn_decl => try self.copyBlockFunction(n),
            .class_decl => |c| {
                const ctor = try self.classExpression(c.*, "", null);
                try self.write(try self.resolve(c.name), ctor, true);
            },
            .branch => |b| {
                const mark = self.next_reg;
                const otherwise = try self.testCondition(b.condition, .if_false, none);
                try self.countRegion(b.yes.loc.offset, b.yes.end_offset);
                try self.statement(b.yes, "");
                self.releaseTemps(mark);
                if (b.no) |other| {
                    const skip = try self.jump(.jump, 0);
                    self.patchCondition(otherwise);
                    try self.countRegion(b.alternative, other.end_offset);
                    try self.statement(other, "");
                    self.patch(skip);
                } else self.patchCondition(otherwise);
            },
            .with => |w| {
                const src = try self.expression(w.obj);
                const obj = try self.temp();
                try self.emit(.{ .op = .with_enter, .a = obj, .b = src });
                if (self.kind == .script) try self.load(0, V.undef);
                const start = self.vars.items.len;
                self.depth += 1;
                defer {
                    self.depth -= 1;
                    self.leaveScope(start);
                }
                const name = try self.environmentId();
                try self.declare(name, .constant);
                try self.write(try self.resolveStatic(name), obj, true);
                try self.statement(w.body, "");
            },
            .loop => |l| try self.loop(l.*, label),
            .for_each => |l| try self.forEach(l, label),
            .selection => |s| try self.selection(s, label),
            .label => |l| {
                var cursor = self.flow;
                while (cursor) |item| : (cursor = item.parent) {
                    if (eq(item.label, l.name)) return self.fail("Duplicate label");
                }
                try self.statement(l.body, l.name);
            },
            .jump => |j| {
                var flow = self.flow;
                while (flow) |f| : (flow = f.parent) {
                    if (j.label.len > 0 and !eq(j.label, f.label)) {
                        if (!f.can_continue) continue;
                        var alias = f.parent;
                        while (alias) |a| : (alias = a.parent) {
                            if (!a.loop_alias) {
                                alias = null;
                                break;
                            }
                            if (eq(a.label, j.label)) break;
                        }
                        if (alias == null) continue;
                    }
                    if (j.label.len == 0 and f.labeled_only) continue;
                    if (j.is_continue and !f.can_continue) continue;
                    try self.unwind(f.finalizer);
                    const list = if (j.is_continue) &f.continues else &f.breaks;
                    try list.append(self.a, try self.jump(.jump, 0));
                    return;
                }
                return self.fail("Illegal break or continue");
            },
            .attempt => |t| try self.attempt(t.*),
            .throw => |expr| try self.emit(.{ .op = .throw, .a = try self.expression(expr) }),
            .ret => |expr| {
                const result = if (expr) |e| try self.expression(e) else try self.literal(V.undef);
                if (self.async_generator and expr != null) try self.emit(.{ .op = .await_value, .a = result, .b = result });
                try self.unwind(null);
                try self.emit(.{ .op = .ret, .a = result });
            },
            else => return self.fail("Invalid statement"),
        }
    }
};

test "capture analysis, hoisting and handlers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: lex.Diagnostic = .{};
    const code = try compile(arena.allocator(),
        \\function counter(start) {
        \\  let n = start;
        \\  return function() { return ++n; };
        \\}
        \\try { for (let i = 0; i < 5; i++) counter(i)(); }
        \\catch (e) { throw e; } finally { 1; }
    , "test.js", &diag, false);
    const counter = code.children[0];
    const capture = counter.children[0].captures[0];
    try std.testing.expect(capture.local);
    try std.testing.expect(counter.isBoxed(capture.index));
    for (code.insts) |ins| if (ins.handler != none) try std.testing.expect(ins.handler < code.insts.len);
}

test "compile-time binding errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var diag: lex.Diagnostic = .{};
    for ([_]Name{ "let x; let x;", "break;", "x?.foo = 5", "const f = (a, a) => a" }) |src|
        try std.testing.expectError(error.SyntaxError, compile(arena.allocator(), src, "", &diag, false));
}

test "invalid finally bodies unwind through the original scopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Name{
        "function f() { try { return; } finally { -0++; } }",
        "function f() { try { let x = 1; { let y = 2; return x + y; } } finally { -0++; } }",
        "while (true) { try { let x; { break; } } finally { 0--; } }",
        "for (;;) { try { let x; { continue; } } finally { 0++; } }",
        "function f() { try { try { return 0; } finally {} } finally { -1++; } }",
    }) |src| {
        var diag: lex.Diagnostic = .{};
        try std.testing.expectError(error.SyntaxError, compile(arena.allocator(), src, "", &diag, false));
    }
}
