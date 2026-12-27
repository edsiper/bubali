const bc = @import("bytecode.zig");
pub const Loc = bc.Loc;
pub const Name = []const u8;
pub const Nodes = []const *Node;

pub const Function = struct {
    name: Name,
    params: Nodes,
    body: *Node,
    kind: bc.Kind = .function,
    strict: bool,
    generator: bool = false,
    async_fn: bool = false,
    field_init: bool = false,
    field_name_arg: bool = false,
    opaque_source: bool = false,
    params_offset: u32 = 0,
    direct_eval: bool = false,
    source: Name = "",
    // Where and how a deferred function has to be parsed again.
    start: Loc = .{},
    context: Context = .{},
    /// Set when the parser released the body. Only its location remains.
    summary: ?*const Summary = null,
};
/// What enclosing scopes have to know about a function that compiles later.
pub const Summary = struct {
    /// Names that the function does not declare, in the order of their first
    /// use. Its own name is included even if it is bound inside.
    free: []const Name,
    templates: bool,
};
/// Grammar parameters in force where a function begins.
pub const Context = packed struct(u8) {
    strict: bool = false,
    in_function: bool = false,
    static_block: bool = false,
    parameters: bool = false,
    generator: bool = false,
    async_fn: bool = false,
    no_in: bool = false,
    allow_target: bool = false,
};
pub const Property = struct {
    key: *Node,
    value: *Node,
    computed: bool = false,
    shorthand: bool = false,
    spread: enum { none, present, trailing_comma } = .none,
    kind: bc.PropertyKind = .normal,
    is_static: bool = false,
    field: bool = false,
    static_block: bool = false,
    auto_accessor: bool = false,
    decorators: Nodes = &.{},
};
pub const Class = struct { static_range: [2]u32 = .{ 0, 0 }, field_range: [2]u32 = .{ 0, 0 }, source: Name = "", decorators: Nodes = &.{}, name: Name, base: ?*Node, members: []const Property };
pub const Declarator = struct { target: *Node, init: ?*Node };
pub const Disposal = enum { none, sync, asynchronous };
pub const Declaration = struct { kind: bc.Binding, vars: []const Declarator, disposal: Disposal = .none };
pub const Branch = struct { alternative: u32 = 0, condition: *Node, yes: *Node, no: ?*Node };
pub const Loop = struct {
    init: ?*Node = null,
    condition: ?*Node = null,
    update: ?*Node = null,
    body: *Node,
    post: bool = false,
};
pub const ForEach = struct { target: *Node, source: *Node, body: *Node, keys: bool, async_iter: bool = false };
pub const Case = struct { range: [2]u32 = .{ 0, 0 }, condition: ?*Node, body: Nodes };
pub const Switch = struct { value: *Node, cases: []const Case };
pub const Try = struct { catch_start: u32 = 0, finally_start: u32 = 0, body: *Node, binding: ?*Node, binding_start: u32 = 0, handler: ?*Node, finalizer: ?*Node };
pub const Member = struct { base: *Node, key: *Node, optional: bool, computed: bool = false };
pub const Call = struct {
    callee: *Node,
    args: Nodes,
    optional: bool = false,
    construct: bool = false,

    /// Whether this call uses the function whose source starts here as its
    /// callee or as a direct argument.
    pub fn contains(call: *const Call, source: [*]const u8) bool {
        if (startsAt(call.callee, source)) return true;
        const callee = call.callee.unwrap();
        if (callee.data == .member and startsAt(callee.data.member.base, source)) return true;
        for (call.args) |arg| if (startsAt(arg, source)) return true;
        return false;
    }

    fn startsAt(n: *Node, source: [*]const u8) bool {
        const f = n.unwrap();
        return f.data == .function and f.data.function.source.ptr == source;
    }

    pub fn directEval(call: Call) bool {
        if (call.construct or call.optional) return false;
        const target = call.callee.unwrap();
        return target.data == .id and @import("text.zig").eq(target.data.id, "eval");
    }
};
pub const Binary = struct { op: Name, left: *Node, right: *Node };
pub const Unary = struct { op: Name, operand: *Node, post: bool = false };
pub const Template = struct { parts: Nodes, raw: Nodes, tag: ?*Node };

pub const Node = struct {
    loc: Loc,
    end_offset: u32 = 0,
    data: Data,
    pub const Data = union(enum) {
        empty,
        hole,
        nil,
        new_target,
        intrinsic: struct { kind: bc.ShellIntrinsic, args: Nodes },
        super,
        import_meta,
        dynamic_import: struct { specifier: *Node, options: ?*Node, phase: @import("module_record.zig").Phase },
        number: f64,
        bigint: Name,
        boolean: bool,
        string: Name,
        regexp: struct { pattern: Name, flags: Name },
        id: Name,
        private_name: Name,
        array: Nodes,
        object: []const Property,
        function: *const Function,
        class: *const Class,
        template: *const Template,
        // Only spread operands can become rest parameters or patterns.
        // Keep the trailing separator off the common node header.
        spread: struct { operand: *Node, trailing_comma: bool = false },
        group: *Node,
        member: Member,
        call: Call,
        unary: Unary,
        binary: Binary,
        assign: Binary,
        conditional: Branch,
        block: Nodes,
        expression: *Node,
        declaration: Declaration,
        fn_decl: *const Function,
        class_decl: *const Class,
        branch: Branch,
        with: struct { obj: *Node, body: *Node },
        loop: *const Loop,
        for_each: ForEach,
        selection: Switch,
        // Source ranges for catch and finally make this record larger
        // than ordinary expressions. Allocate it only for try statements.
        attempt: *const Try,
        label: struct { name: Name, body: *Node },
        jump: struct { label: Name, is_continue: bool },
        ret: ?*Node,
        throw: *Node,
    };

    pub fn unwrap(n: *Node) *Node {
        return if (n.data == .group) n.data.group.unwrap() else n;
    }
};
pub const Program = struct { body: Nodes, strict: bool };
