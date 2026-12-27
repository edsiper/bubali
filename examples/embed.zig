const std = @import("std");
const bubali = @import("bubali");

fn twice(vm: *bubali.Engine, _: bubali.Value, args: []const bubali.Value) bubali.Error!bubali.Value {
    const input = if (args.len == 0) bubali.Value.undef else args[0];
    return bubali.Value.num(2 * try vm.number(input));
}

pub fn main(init: std.process.Init) !void {
    const a = std.heap.smp_allocator;
    var vm = try bubali.Engine.init(a, .{ .io = init.io });
    defer vm.deinit();
    try vm.builtin(vm.globalObject(), "twice", try vm.hostFunction("twice", 1, twice));
    const value = try vm.eval(
        \\const xs = [2, 3, 5, 11];
        \\xs.map(twice).reduce((a, b) => a + b, 0)
    , "example.js");
    if (!value.is(bubali.Value.num(42))) return error.BadResult;
    const output = try vm.valueText(a, value);
    defer a.free(output);
    std.debug.print("answer = {s}\n", .{output});
}
