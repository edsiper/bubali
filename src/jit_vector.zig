//! Pairwise vectorization for guarded JavaScript array loops.
//!
//! The scalar JIT has already validated every base, length and the
//! induction range. Process two successive iterations as packed doubles.
//! No pair has visible effects until all its guards succeed. On a failed
//! guard, or for one remaining element, enter the ordinary scalar loop
//! with its exact next index. Only proven exact sums can reorder.
const std = @import("std");
const loop = @import("jit_loop.zig");
const bc = @import("bytecode.zig");
const invalid = 255;

pub const Plan = struct {
    index: u8,
    step: u8,
    accumulate: u8 = invalid,
    write: u8 = invalid,
    use_index: bool = false,
    use_step: bool = false,

    // Entry guards can consume an affine index entirely, as in
    // map.set(i + offset, value). Its inputs remain checked. Only
    // omit pure arithmetic, never a guard, memory access or update.
    fn unused(n: loop.Node) bool {
        return n.last == 0 and switch (n.op) {
            .add, .sub, .mul, .div, .neg => true,
            else => false,
        };
    }

    pub fn analyze(src: *const loop.Plan) ?Plan {
        if (src.exit_test != invalid or !src.counted or src.num_regions == 0 or src.num_regions > 3 or
            src.num_fields != 0 or src.comparison == invalid or src.has_members) return null;
        const index = src.nodes[src.comparison].left;
        const step = src.nodes[index].next;
        if (step == invalid) return null;
        var p = Plan{ .index = index, .step = step };
        for (src.regions[0..src.num_regions]) |r| {
            if (r.dynamic or r.index != index or r.flags.counter != 0 or r.precheck != .none or
                (r.kinds != 0 and r.kinds != r.kind.mask())) return null;
            switch (r.kind) {
                .dense, .float64, .float32, .int32, .uint32 => {},
                else => return null,
            }
        }
        // All reads precede any store. Only literal output can write
        // multiple columns. These are scratch slots until commit, so a
        // failed lane can restart the pair and overwrite earlier columns.
        // The only loop-carried dependency is an ordered reduction.
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == src.comparison or i == step) continue;
            if (n.projected) return null;
            if (unused(n)) continue;
            switch (n.op) {
                .array, .read_local, .constant, .index_key => {},
                .to_key => if (n.last != 0) return null, // guarded .length metadata
                .get => {
                    if (p.write != invalid or n.slot == invalid) return null;
                },
                .set => {
                    if (p.write != invalid) {
                        const out = src.output orelse return null;
                        if (out.literal == bc.none or out.extra_count != 0 or
                            src.regions[n.reg].output == 0 or src.regions[src.nodes[p.write].reg].output == 0) return null;
                    }
                    p.write = @intCast(i);
                    if (n.right == index) p.use_index = true;
                    if (n.right == step) p.use_step = true;
                },
                .add, .sub, .mul, .div, .neg => {
                    if (n.slot == invalid) return null;
                    if (n.left == index or n.right == index) p.use_index = true;
                    if (n.left == step or n.right == step) p.use_step = true;
                },
                else => return null,
            }
            if (n.next != invalid and i != index) {
                if (p.accumulate != invalid or n.op != .read_local) return null;
                p.accumulate = @intCast(i);
            }
        }
        if (p.accumulate != invalid) {
            const update = src.nodes[p.accumulate].next;
            const sum = src.nodes[update];
            // A dense update can feed a reduction directly. Both lanes'
            // number and hole guards precede the store. Nothing after
            // it can exit before the ordered accumulator update.
            if (p.write != invalid) {
                const put = src.nodes[p.write];
                const r = src.regions[put.reg];
                if (p.write >= update or r.kind != .dense or r.output != 0 or !put.checked or put.right != sum.right) return null;
            }
            if (sum.left != p.accumulate or (sum.op != .add and sum.op != .sub)) return null;
            for (src.nodes[0..src.len], 0..) |n, i| {
                if ((i != update and n.left == p.accumulate) or n.right == p.accumulate or
                    n.left == update or n.right == update) return null;
                // Finish both lanes' guards before changing the accumulator.
                if (i > update and n.op == .get) return null;
            }
        } else if (p.write == invalid) return null;
        if (p.use_step) p.use_index = true;
        return p;
    }

    fn finite(p: *const Plan, src: *const loop.Plan, id: u8) bool {
        if (id == p.index or id == p.step) return true;
        const n = src.nodes[id];
        return n.op == .constant and n.value.isNumber() and std.math.isFinite(n.value.asNum());
    }

    // Adding or subtracting a finite value can only introduce NaN if
    // the other input is already NaN. Check a loop invariant once, after
    // broadcasting it. Multiplication still needs two finite inputs
    // because zero times infinity is NaN.
    const Order = union(enum) { each, proven, broadcast: u8 };
    fn ordering(p: *const Plan, src: *const loop.Plan, id: u8) Order {
        const n = src.nodes[id];
        if (p.finite(src, id) or n.op == .get) return .proven;
        if (n.op != .add and n.op != .sub and n.op != .mul) return .each;
        const left = p.finite(src, n.left);
        const right = p.finite(src, n.right);
        if (left and right) return .proven;
        if (n.op == .mul or (!left and !right)) return .each;
        const other = src.nodes[if (left) n.right else n.left];
        if (other.op != .read_local or other.next != invalid or other.slot == invalid) return .each;
        return .{ .broadcast = other.slot };
    }

    pub fn emit(p: *const Plan, src: *const loop.Plan, backend: anytype, stats: u32) !void {
        var skip: std.ArrayList(u32) = .empty;
        var scalar: std.ArrayList(u32) = .empty;
        if (p.write != invalid) {
            const dst = src.nodes[p.write].reg;
            const target = src.regions[dst];
            // A different typed view of the same bytes could read the first
            // lane's result in the second lane. Require equal element mapping
            // or disjoint ranges. Dense slots cannot overlap a view's bytes.
            if (target.kind != .dense and target.output == 0) {
                for (src.regions[0..src.num_regions], 0..) |r, i| {
                    if (i == dst or r.kind == .dense) continue;
                    try backend.pairSeparate(@intCast(dst), target.kind.scale(), @intCast(i), r.kind.scale(), &skip);
                }
            }
        }
        const counter = src.nodes[p.index].slot;
        const one = src.nodes[src.nodes[p.step].right].slot;
        if (@import("jit_exact.zig").Plan.analyze(p, src)) |exact| try backend.exactSum(exact, stats);
        try backend.pairBegin(&skip);
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (i == p.index or i == p.accumulate) continue;
            if (n.op == .read_local or n.op == .constant or n.op == .index_key) try backend.pairBroadcast(n.slot);
        }
        if (p.use_index) try backend.pairIndex(counter, one);
        for (src.nodes[0..src.len]) |n| {
            if (n.op != .set) continue;
            const check = p.ordering(src, n.right);
            if (check == .broadcast) try backend.checkBroadcast(check.broadcast, &scalar);
        }
        const head = backend.position();
        for (src.nodes[0..src.len], 0..) |n, i| {
            if (n.left == invalid or i == src.comparison or (i == p.step and !p.use_step) or unused(n)) continue;
            const x = src.nodes[n.left].slot;
            const y = src.nodes[n.right].slot;
            if (p.accumulate != invalid and i == src.nodes[p.accumulate].next) {
                try backend.pairReduction(n.op, x, y);
                continue;
            }
            switch (n.op) {
                .get => try backend.pairGet(@intCast(n.reg), src.regions[n.reg].kind, n.slot, &scalar),
                .set => {
                    const r = src.regions[n.reg];
                    try backend.pairSet(@intCast(n.reg), r.kind, y, n.checked or r.output != 0, p.ordering(src, n.right) != .each, &scalar);
                },
                else => try backend.pairMath(n.op, n.slot, x, y),
            }
        }
        // Loop target, realm and depth checks precede the numeric
        // region. Only fully expanded, supported nodes reach this point.
        try backend.pairEnd(head, counter, one, p.use_index, stats, src.num_calls, &scalar);
        for (skip.items) |site| backend.recursivePatch(site, backend.position());
    }
};

test "vector pairs preserve scalar addition order and resume before a failing update" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[];
        \\function adjust(a,b,m) {
        \\    let sum=-0;
        \\    for(let i=0;i<a.length;i++){
        \\        a[i]=a[i]*m+b;
        \\        sum+=a[i];
        \\    }
        \\    return sum;
        \\}
        \\let v=[0,1,2,3,4,5,6,7,8],q=0;
        \\for(let j=0;j<450;j++)q+=adjust(v,1,1);
        \\log.push(q,v.join("-"));
        \\let x=[1e20,1,-1e20,3,2];
        \\log.push(adjust(x,0,1),x.join("-"));
        \\let y=[1,2,3,4,5];
        \\Object.defineProperty(y,"3",{get(){log.push("get",y[2]);return 7},set(t){log.push("set",t);throw "stop"}});
        \\try{adjust(y,2,3)}catch(e){log.push(e,y[0],y[1],y[2],y[4])}
        \\let z=[1,2,3,NaN,5,6,7];
        \\log.push(adjust(z,-1,2),z.join("-"));
        \\let w=[-0,-0,-0];
        \\log.push(1/adjust(w,-0,1),1/w[1]);
        \\log.join()
    , "preserve-scalar-addition.js");
    try std.testing.expectEqualStrings("929475,450-451-452-453-454-455-456-457-458,5,100000000000000000000-1--100000000000000000000-3-2,get,11,set,23,stop,5,8,11,5,NaN,1-3-5-NaN-9-11-13,-Infinity,-Infinity", result.bytes());
    try std.testing.expect(vm.stats.vector_iterations > 3000);
}

test "vector pairs count inlined helpers and revalidate a replaced callee before the first write" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const result = try vm.eval(
        \\let log=[];
        \\function read(a,i){return a[i]}
        \\function scale(value){return value*2}
        \\function total(a) {
        \\    let sum=0;
        \\    for(let i=0;i<a.length;i++){
        \\        a[i]=scale(a[i])+1;
        \\        sum+=read(a,i);
        \\    }
        \\    return sum;
        \\}
        \\let data=[1,2,3,4,5,6,7],q;
        \\for(let i=0;i<400;i++){data=[1,2,3,4,5,6,7];q=total(data)}
        \\log.push(q,data.join("-"));
        \\let prev=read;
        \\read=function(a,i){log.push(i,a[i]);if(i===2)throw "break";return 15};
        \\try{total(data)}catch(e){log.push(e,data.join("-"))}
        \\read=prev;
        \\Object.defineProperty(data,"3",{get(){log.push("late",data[2]);throw "stop"}});
        \\try{total(data)}catch(e){log.push(e,data[0],data[1],data[2],data[4])}
        \\log.join()
    , "count-inlined-helpers.js");
    try std.testing.expectEqualStrings("63,3-5-7-9-11-13-15,0,7,1,11,2,15,break,7-11-15-9-11-13-15,late,31,stop,15,23,31,11", result.bytes());
    try std.testing.expect(vm.stats.vector_iterations > 2000);
    try std.testing.expect(vm.stats.inline_hits > 4800);
}

test "long exact reductions resume at holes, fractional products and large partial sums" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{ .jit = .optimized });
    defer vm.deinit();
    const result = try vm.eval(
        \\function sum(a, lo, hi, s) { for (let i=lo; i<hi; i++) s+=a[i]; return s }
        \\function dot(a,b,hi,s) { for (let i=0; i<=hi; i++) s+=b[i]*a[i]; return s }
        \\const a=Array(141).fill(2), x=new Float64Array(141).fill(2), y=new Float64Array(141).fill(-3)
        \\let out=[], gets=0;
        \\for (let i=0; i<70; i++) { sum(a,3,141,2); dot(x,y,140,1) }
        \\out.push(sum(a,3,141,2), dot(x,y,140,1))
        \\x[99]=1.25
        \\out.push(dot(x,y,140,1))
        \\x[100]=1e30; x[101]=1; x[102]=-1e30
        \\out.push(dot(x,y,140,1))
        \\y.fill(-0); x.fill(1)
        \\out.push(1/dot(x,y,140,-0),1/dot(x,y,140,0))
        \\a[80]={valueOf(){gets++;a[81]=4;return 3}}
        \\out.push(sum(a,3,141,2))
        \\const proto=Object.create(Array.prototype)
        \\Object.defineProperty(proto,90,{get(){gets++;this[91]=6;return 5}})
        \\delete a[90]; Object.setPrototypeOf(a,proto)
        \\out.push(sum(a,3,141,2),gets,1/sum(a,141,141,-0))
        \\out.join()
    , "exact-reduction.js");
    try std.testing.expectEqualStrings("278,-845,-842.75,-228,-Infinity,Infinity,281,288,3,-Infinity", result.bytes());
    try std.testing.expect(vm.stats.vector_iterations > 8000);
}

test "pairs of literal columns commit distinct records before a change of shape" {
    if (!bc.supported) return error.SkipZigTest;
    var vm = try @import("vm.zig").Engine.init(std.testing.allocator, .{});
    defer vm.deinit();
    const value = try vm.eval(
        \\function rows(n,b) {
        \\    const a=[];
        \\    for(let i=0;i<n;i++) a.push({x:i+b,y:i*2});
        \\    return a;
        \\}
        \\function total(a) {
        \\    let sum=0;
        \\    for(const p of a) sum+=p.x+p.y;
        \\    return sum;
        \\}
        \\const log=[];
        \\let a;
        \\for(let i=0;i<200;i++){
        \\    a=rows(67,i);
        \\    total(a);
        \\}
        \\log.push(a.length,total(a),a[0].x,a[66].y,a[63]===a[64]);
        \\a[19]={y:4,x:9};
        \\a[20]={a:0,b:1,c:2,d:3,y:11,x:37};
        \\log.push(total(a));
        \\Object.defineProperty(a[33],"x",{get(){log.push("get");this.y=7;return 10}});
        \\log.push(total(a));
        \\const bad=rows(9,NaN);
        \\log.push(bad.length,bad[6].x,bad[7].y);
        \\log.join()
    , "paired-columns.js");
    try std.testing.expectEqualStrings("67,19966,199,132,false,19512,get,19231,9,NaN,14", value.bytes());
    try std.testing.expect(vm.stats.vector_iterations > 11000);
}
