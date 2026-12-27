const std = @import("std");
const VM = @import("vm.zig").Engine;
const Error = @import("vm.zig").Error;
const text = @import("text.zig");
const bc = @import("bytecode.zig");
const V = bc.Value;
const BigInt = @import("heap.zig").BigInt;
const Int = std.math.big.int.Managed;
const Limb = std.math.big.Limb;
const max_bits = 16 * 1024 * 1024;
/// Multiplying or dividing by one limb takes about this many units of work.
const limb_work = 4;

pub fn get(value: V) *const Int {
    std.debug.assert(value.tag() == .bigint);
    return &value.ptr(BigInt).value;
}

/// Octal and base 32 digits can cross limb boundaries. Keep a bit
/// position over the entire magnitude rather than restarting each limb.
pub fn formatRadix(vm: *VM, value: V, radix: u8) Error!V {
    const n = get(value).toConst();
    if (radix != 8 and radix != 32) return vm.str(try format(vm, value, radix));
    if (n.eqlZero()) return vm.str("0");
    const bits: usize = if (radix == 8) 3 else 5;
    const width = @bitSizeOf(std.math.big.Limb);
    const digits = (n.bitCountAbs() + bits - 1) / bits;
    const out = try vm.temp().alloc(u8, digits + @intFromBool(!n.positive));
    if (!n.positive) out[0] = '-';
    for (0..digits) |i| {
        const bit = i * bits;
        const slot = bit / width;
        const offset = bit % width;
        var digit = n.limbs[slot] >> @intCast(offset);
        if (offset + bits > width and slot + 1 < n.limbs.len)
            digit |= n.limbs[slot + 1] << @intCast(width - offset);
        out[out.len - 1 - i] = std.fmt.digitToChar(@intCast(digit & (radix - 1)), .lower);
    }
    return vm.str(out);
}

/// The largest power of the radix in a limb, and its exponent.
fn chunk(radix: u8) struct { Limb, usize } {
    var scale: Limb = radix;
    var digits: usize = 1;
    while (std.math.mul(Limb, scale, radix)) |next| : (digits += 1) scale = next else |_| {}
    return .{ scale, digits };
}

/// Digits in the temporary arena. Converting a long number takes quadratic
/// time, so a metered engine divides in place and pays for each pass.
pub fn format(vm: *VM, value: V, radix: u8) Error![]u8 {
    const n = get(value).toConst();
    if (!vm.metered() or n.limbs.len <= 32) return n.toStringAlloc(vm.temp(), radix, .lower);
    const a = vm.temp();
    const scale, const width = chunk(radix);
    var limbs = try a.dupe(Limb, n.limbs);
    const out = try a.alloc(u8, n.sizeInBaseUpperBound(radix) + width + 1);
    var pos = out.len;
    while (limbs.len != 0) {
        try vm.work(limb_work * limbs.len);
        var rest: Limb = 0;
        var i = limbs.len;
        while (i != 0) {
            i -= 1;
            const part = @as(u128, rest) << @bitSizeOf(Limb) | limbs[i];
            limbs[i] = @truncate(part / scale);
            rest = @intCast(part % scale);
        }
        while (limbs.len != 0 and limbs[limbs.len - 1] == 0) limbs.len -= 1;
        // The leading digits come last, without padding.
        for (0..width) |_| {
            if (limbs.len == 0 and rest == 0) break;
            pos -= 1;
            out[pos] = std.fmt.digitToChar(@intCast(rest % radix), .lower);
            rest /= radix;
        }
    }
    if (!n.positive) {
        pos -= 1;
        out[pos] = '-';
    }
    return out[pos..];
}

/// The reverse of format() for a magnitude with only valid digits.
fn setDigits(vm: *VM, n: *Int, radix: u8, digits: []const u8) Error!void {
    const scale, const width = chunk(radix);
    try n.ensureCapacity(digits.len / width + 2);
    var len: usize = 0;
    var i: usize = 0;
    while (i < digits.len) {
        // Take the short group first to use whole groups afterwards.
        const count = if (i == 0 and digits.len % width != 0) digits.len % width else width;
        var carry: Limb = 0;
        for (digits[i..][0..count]) |c| carry = carry * radix + text.digit(c);
        i += count;
        try vm.work(limb_work * len);
        for (n.limbs[0..len]) |*limb| {
            const part = @as(u128, limb.*) * scale + carry;
            limb.* = @truncate(part);
            carry = @truncate(part >> @bitSizeOf(Limb));
        }
        if (carry != 0) {
            n.limbs[len] = carry;
            len += 1;
        }
    }
    if (len == 0) try n.set(0) else n.setMetadata(true, len);
}

/// Karatsuba multiplication costs about n ** 1.6. Cap the size of a single
/// call and add up partial products, so that each one can be charged.
fn multiply(vm: *VM, result: *Int, x: *const Int, y: *const Int) Error!void {
    const piece = 4096;
    if (!vm.metered() or @max(x.len(), y.len()) <= 64) return result.mul(x, y);
    const p = x.limbs[0..x.len()];
    const q = y.limbs[0..y.len()];
    if (p.len <= piece and q.len <= piece) {
        try vm.work(limb_work * productCost(p.len, q.len));
        return result.mul(x, y);
    }
    const total = p.len + q.len;
    if (vm.heap.budget) |b| try b.check(total * @sizeOf(Limb));
    try result.ensureCapacity(total + 1);
    const out = result.limbs[0 .. total + 1];
    @memset(out, 0);
    var part = try Int.init(vm.a);
    defer part.deinit();
    var i: usize = 0;
    while (i < p.len) : (i += piece) {
        const left = view(p[i..@min(p.len, i + piece)]);
        var j: usize = 0;
        while (j < q.len) : (j += piece) {
            const right = view(q[j..@min(q.len, j + piece)]);
            if (left.eqlZero() or right.eqlZero()) continue;
            try vm.work(limb_work * productCost(left.len(), right.len()));
            try part.mul(&left, &right);
            var carry: u1 = 0;
            var k = i + j;
            for (part.limbs[0..part.len()]) |limb| {
                const sum = @addWithOverflow(out[k], limb);
                const more = @addWithOverflow(sum[0], carry);
                out[k] = more[0];
                carry = sum[1] | more[1];
                k += 1;
            }
            while (carry != 0) : (k += 1) out[k], carry = @addWithOverflow(out[k], 1);
        }
    }
    var len = total;
    while (len > 1 and out[len - 1] == 0) len -= 1;
    result.setMetadata(x.isPositive() == y.isPositive(), len);
}

fn view(limbs: []Limb) Int {
    var len = limbs.len;
    while (len > 1 and limbs[len - 1] == 0) len -= 1;
    return .{ .allocator = undefined, .limbs = limbs, .metadata = len };
}

fn productCost(a: usize, b: usize) usize {
    const small = @min(a, b);
    // Below this size the library multiplies every pair of limbs.
    if (small <= 48) return a * b;
    const levels = std.math.log2_int(usize, small / 24);
    return (std.math.divCeil(usize, @max(a, b), small) catch unreachable) *| std.math.pow(usize, 3, levels) *| 24 * 48;
}

/// Long division by one quotient limb at a time. Knuth, volume 2, 4.3.1 D.
fn divide(vm: *VM, quotient: ?*Int, remainder: ?*Int, x: *const Int, y: *const Int) Error!void {
    const a = vm.temp();
    const n = y.len();
    const m = x.len() - n;
    const bits = @bitSizeOf(Limb);
    const shift: std.math.Log2Int(Limb) = @intCast(@clz(y.limbs[n - 1]));
    const v = try a.alloc(Limb, n);
    const u = try a.alloc(Limb, x.len() + 1);
    _ = shiftUp(v, y.limbs[0..n], shift);
    u[x.len()] = shiftUp(u[0..x.len()], x.limbs[0..x.len()], shift);
    if (quotient) |q| try q.ensureCapacity(m + 1);
    var j = m + 1;
    while (j != 0) {
        j -= 1;
        if (j % 16 == 0 or j == m) try vm.work(limb_work * 16 * n);
        const top = @as(u128, u[j + n]) << bits | u[j + n - 1];
        var guess = top / v[n - 1];
        var rest = top % v[n - 1];
        while (guess >> bits != 0 or guess * v[n - 2] > (rest << bits | u[j + n - 2])) {
            guess -= 1;
            rest += v[n - 1];
            if (rest >> bits != 0) break;
        }
        var borrow: u1 = 0;
        var carry: Limb = 0;
        for (u[j..][0..n], v) |*to, limb| {
            const product = guess * limb + carry;
            carry = @truncate(product >> bits);
            const first = @subWithOverflow(to.*, @as(Limb, @truncate(product)));
            const second = @subWithOverflow(first[0], borrow);
            to.* = second[0];
            borrow = first[1] | second[1];
        }
        const first = @subWithOverflow(u[j + n], carry);
        const second = @subWithOverflow(first[0], borrow);
        u[j + n] = second[0];
        if (first[1] | second[1] != 0) {
            guess -= 1;
            var over: u1 = 0;
            for (u[j..][0..n], v) |*to, limb| {
                const sum = @addWithOverflow(to.*, limb);
                const more = @addWithOverflow(sum[0], over);
                to.* = more[0];
                over = sum[1] | more[1];
            }
            u[j + n] +%= over;
        }
        if (quotient) |q| q.limbs[j] = @intCast(guess);
    }
    if (quotient) |q| {
        var len = m + 1;
        while (len > 1 and q.limbs[len - 1] == 0) len -= 1;
        q.setMetadata(x.isPositive() == y.isPositive(), len);
    }
    if (remainder) |r| {
        try r.ensureCapacity(n);
        for (r.limbs[0..n], 0..) |*to, i| {
            to.* = u[i] >> shift;
            if (shift != 0) to.* |= u[i + 1] << @intCast(bits - @as(usize, shift));
        }
        var len = n;
        while (len > 1 and r.limbs[len - 1] == 0) len -= 1;
        r.setMetadata(x.isPositive(), len);
    }
}

fn shiftUp(out: []Limb, in: []const Limb, shift: std.math.Log2Int(Limb)) Limb {
    var carry: Limb = 0;
    for (out, in) |*to, limb| {
        to.* = limb << shift | carry;
        carry = if (shift == 0) 0 else limb >> @intCast(@bitSizeOf(Limb) - @as(usize, shift));
    }
    return carry;
}

fn finish(vm: *VM, n: *Int) Error!V {
    if (n.eqlZero()) n.setSign(true);
    return vm.heap.bigint(n.*);
}

pub fn fromInt(vm: *VM, n: anytype) Error!V {
    if (comptime @TypeOf(n) == comptime_int or @bitSizeOf(@TypeOf(n)) <= 256) {
        var limbs: [5]usize = undefined;
        const local = std.math.big.int.Mutable.init(&limbs, n);
        return vm.heap.smallBigint(local.toConst());
    }
    var result = try Int.initSet(vm.a, n);
    errdefer result.deinit();
    return finish(vm, &result);
}

pub fn parse(vm: *VM, raw: []const u8) Error!?V {
    const s = text.trim(raw, true, true);
    if (s.len == 0) return try fromInt(vm, 0);
    const radix = text.radixOf(s);
    const signed = s[0] == '+' or s[0] == '-';
    const digits = if (radix != 10) s[2..] else if (signed) s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (text.digit(c) >= radix) return null;
    if (digits.len <= 20) {
        if (std.fmt.parseInt(u64, digits, radix)) |magnitude| {
            const signed_value: i128 = magnitude;
            return try fromInt(vm, if (s[0] == '-') -signed_value else signed_value);
        } else |_| {}
    }
    var n = try Int.init(vm.a);
    errdefer n.deinit();
    if (vm.metered() and digits.len > 256) {
        try setDigits(vm, &n, radix, digits);
    } else n.setString(radix, digits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return vm.fail(.syntax_error, "Invalid BigInt literal"),
    };
    if (s[0] == '-') n.negate();
    return try finish(vm, &n);
}

pub fn fromNumber(vm: *VM, value: f64) Error!V {
    if (!std.math.isFinite(value) or @trunc(value) != value) {
        if (!vm.options.dialect.d8) return vm.rangeError("BigInt requires an integer");
        return vm.rangeError(try std.mem.concat(vm.temp(), u8, &.{ "The number ", try vm.string(V.num(value)), " cannot be converted to a BigInt because it is not an integer" }));
    }
    if (@abs(value) < 0x1p63) return fromInt(vm, @as(i64, @intFromFloat(value)));
    var n = try Int.initCapacity(vm.a, 1 + 1024 / @bitSizeOf(usize));
    errdefer n.deinit();
    var m = n.toMutable();
    _ = m.setFloat(value, .trunc);
    n.setMetadata(m.positive, m.len);
    return finish(vm, &n);
}

pub fn convert(vm: *VM, v: V) Error!V {
    return switch (v.tag()) {
        .bigint => v,
        .number => fromNumber(vm, v.asNum()),
        .primitive => if (v.isBool()) fromInt(vm, @as(u8, @intFromBool(v.is(V.yes)))) else if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.typeError("Cannot convert to BigInt"),
        .string => (try parse(vm, v.bytes())) orelse if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.fail(.syntax_error, "Invalid BigInt string"),
        .object => convert(vm, try @import("operations.zig").primitive(vm, v, .number)),
        else => if (vm.options.dialect.d8) @import("diagnostics.zig").bigint(vm, v) else vm.typeError("Cannot convert to BigInt"),
    };
}

pub fn compareNumber(a: V, n: f64) ?std.math.Order {
    if (std.math.isNan(n)) return null;
    if (std.math.isInf(n)) return if (n > 0) .lt else .gt;
    var limbs: [1 + 1024 / @bitSizeOf(usize)]usize = undefined;
    var b = std.math.big.int.Mutable.init(&limbs, 0);
    const exactness = b.setFloat(n, .trunc);
    const order = get(a).toConst().order(b.toConst());
    if (order != .eq or exactness == .exact) return order;
    return if (n > 0) .lt else .gt;
}

pub fn unary(vm: *VM, op: bc.Op, value: V) Error!V {
    const x = get(value);
    var result = try Int.init(vm.a);
    errdefer result.deinit();
    switch (op) {
        .neg => {
            try result.copy(x.toConst());
            result.negate();
        },
        .bnot => {
            try result.addScalar(x, 1);
            result.negate();
        },
        .inc => try result.addScalar(x, 1),
        .dec => try result.addScalar(x, -1),
        else => return vm.typeError("Cannot convert a BigInt to a number"),
    }
    return finish(vm, &result);
}

pub fn binary(vm: *VM, op: bc.Op, left: V, right: V) Error!V {
    const x = get(left);
    const y = get(right);
    if (vm.metered()) try vm.work(x.len() + y.len());
    if ((op == .add or op == .sub) and @max(x.len(), y.len()) <= 4) {
        var limbs: [5]usize = undefined;
        var out = std.math.big.int.Mutable.init(&limbs, 0);
        if (op == .add) out.add(x.toConst(), y.toConst()) else out.sub(x.toConst(), y.toConst());
        return vm.heap.smallBigint(out.toConst());
    }
    var result = try Int.init(vm.a);
    errdefer result.deinit();
    switch (op) {
        .add => try result.add(x, y),
        .sub => try result.sub(x, y),
        .mul => try multiply(vm, &result, x, y),
        .div, .mod => {
            if (y.eqlZero()) return vm.rangeError("Division by zero");
            if (vm.metered() and y.len() > 1 and x.len() > 64 and x.len() >= y.len()) {
                try divide(vm, if (op == .div) &result else null, if (op == .mod) &result else null, x, y);
                return finish(vm, &result);
            }
            var other = try Int.init(vm.a);
            defer other.deinit();
            if (op == .div) try result.divTrunc(&other, x, y) else try other.divTrunc(&result, x, y);
        },
        .pow => {
            if (!y.isPositive()) return vm.rangeError("Negative BigInt exponent");
            if (y.eqlZero() or x.eqlZero() or (x.len() == 1 and x.limbs[0] == 1)) {
                const v: i8 = if (y.eqlZero()) 1 else if (x.eqlZero()) 0 else if (!x.isPositive() and y.limbs[0] & 1 == 1) -1 else 1;
                try result.set(v);
                return finish(vm, &result);
            }
            const exp = y.toInt(u32) catch return vm.rangeError("BigInt exponent too large");
            if (x.bitCountAbs() > max_bits / exp) return vm.rangeError("BigInt too large") else if (vm.metered()) {
                // Square and multiply from the top bit of the exponent.
                try result.copy(x.toConst());
                var other = try Int.init(vm.a);
                defer other.deinit();
                var bit: usize = std.math.log2_int(u32, exp);
                while (bit != 0) {
                    bit -= 1;
                    try multiply(vm, &other, &result, &result);
                    other.swap(&result);
                    if (exp >> @intCast(bit) & 1 != 0) {
                        try multiply(vm, &other, &result, x);
                        other.swap(&result);
                    }
                }
            } else try result.pow(x, exp);
        },
        .band => try result.bitAnd(x, y),
        .bor => try result.bitOr(x, y),
        .bxor => try result.bitXor(x, y),
        .shl, .shr => {
            const count = @abs(y.toInt(i64) catch std.math.maxInt(i64));
            if ((op == .shl) == y.isPositive()) {
                if (count > max_bits) return vm.rangeError("BigInt too large");
                try result.shiftLeft(x, @intCast(count));
            } else try result.shiftRight(x, @intCast(@min(count, max_bits)));
        },
        else => return vm.typeError("BigInt has no unsigned right shift"),
    }
    return finish(vm, &result);
}

test "metered BigInt operations agree with the standard library" {
    const t = std.testing;
    const source =
        \\let s=1n, seed=12345n;
        \\function big(bits){let v=1n;while(v>>bits===0n){seed=(seed*6364136223846793005n+1442695040888963407n)&((1n<<64n)-1n);v=(v<<64n)|seed}return v}
        \\let out=[], ones=(1n<<9000n)-1n;
        \\for (const [p,q] of [[big(9000n),big(5000n)],[-big(20000n),big(4097n)],[ones*ones+7n,ones],[big(70000n),(1n<<8000n)],
        \\  [(1n<<12800n)-1n,(1n<<6400n)-1n],[big(300000n),-big(280000n)],[(1n<<128n*70n)-(1n<<64n*70n),(1n<<64n*70n)-1n]]) {
        \\  const d=p/q, r=p%q, m=p*q;
        \\  if (d*q+r!==p || m/q!==p) throw Error("division");
        \\  out.push(d.toString(16),r.toString(36),m.toString(),(-m).toString(7),BigInt(m.toString())===m,BigInt("0x"+p.toString(16).replace("-",""))===(p<0n?-p:p));
        \\}
        \\out.push((3n**20001n).toString(),(-7n)**777n,big(6000n)**9n,10n**2000n,(10n**2000n-1n).toString());
        \\out.join()
    ;
    var plain = try VM.init(t.allocator, .{ .jit = .off });
    defer plain.deinit();
    var metered = try VM.init(t.allocator, .{ .jit = .off, .fuel = 1 << 40 });
    defer metered.deinit();
    const expected = try plain.eval(source, "plain.js");
    const actual = try metered.eval(source, "metered.js");
    try t.expect(expected.bytes().len > 100000);
    try t.expectEqualStrings(expected.bytes(), actual.bytes());
}

test "BigInt operations stop when the fuel runs out" {
    const t = std.testing;
    for ([_][]const u8{
        "((1n<<8000000n)-1n).toString()",
        "BigInt('7'.repeat(2000000))",
        "let x=(1n<<8000000n)-1n; x*x",
        "((1n<<16000000n)-1n)/((1n<<8000000n)-3n)",
        "((1n<<16000000n)-1n)%((1n<<8000000n)-3n)",
        "((1n<<160n)-1n)**100000n",
    }) |source| {
        var vm = try VM.init(t.allocator, .{ .jit = .off, .fuel = 10000 });
        defer vm.deinit();
        try t.expectError(error.ExecutionLimit, vm.eval(source, "bigint.js"));
    }
}
