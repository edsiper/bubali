//! Directory, file mode and environment state belongs to this shell.
//! A worker must never change its parent's cwd, umask or process environment.
const std = @import("std");
const Io = std.Io;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const Shell = @import("shell.zig").Shell;
const text = @import("text.zig");
const Name = []const u8;

pub const State = struct {
    previous: std.ArrayList(Io.Dir) = .empty,
    environment: ?std.process.Environ.Map = null,
    mask: u32 = 0o022,
    pub fn deinit(s: *State, vm: *VM) void {
        for (s.previous.items) |dir| dir.close(vm.clockIo());
        s.previous.deinit(vm.a);
        if (s.environment) |*env| env.deinit();
    }
    pub fn permissions(s: *const State, mode: u32) Io.File.Permissions {
        const P = Io.File.Permissions;
        if (@hasDecl(P, "fromMode")) return P.fromMode(@intCast(mode & ~s.mask & 0o777));
        return .default_file;
    }
};

pub fn install(vm: *VM, global: V) Error!void {
    const os = try vm.object(.object, .ordinary);
    try Shell.method(vm, os, "setenv", 0, setenv);
    try Shell.method(vm, os, "unsetenv", 0, unsetenv);
    try Shell.method(vm, os, "umask", 0, umask);
    try Shell.method(vm, os, "mkdirp", 0, mkdirp);
    try Shell.method(vm, os, "rmdir", 0, rmdir);
    try Shell.method(vm, os, "chdir", 0, chdir);
    const platform = @tagName(@import("builtin").os.tag);
    const path = std.process.executablePathAlloc(vm.clockIo(), vm.temp()) catch "bubali";
    try Object.from(os).put(vm.a, "name", .{ .value = try vm.str(platform), .writable = false });
    try Object.from(os).put(vm.a, "d8Path", .{ .value = try vm.utf8String(path), .writable = false });
    try vm.put(global, "os", os);
}

fn name(vm: *VM, value: V) Error!Name {
    const bytes = try text.utf8(vm.temp(), try vm.string(value));
    if (std.mem.findScalar(u8, bytes, 0) != null) return vm.fail(.err, "Invalid argument");
    return bytes;
}

fn envName(vm: *VM, v: V) Error!Name {
    const key = try name(vm, v);
    if (key.len == 0 or std.mem.findScalar(u8, key, '=') != null) return vm.fail(.err, "Invalid environment variable name");
    return key;
}

fn setenv(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 2) return vm.fail(.err, "setenv() takes two arguments");
    const key = try envName(vm, args[0]);
    const value = try name(vm, args[1]);
    const state = &Shell.host(vm).os;
    if (state.environment == null) state.environment = .init(vm.a);
    try state.environment.?.put(key, value);
    if (text.eq(key, "TZ")) {
        // Worker startup can retain the options long after another setenv.
        vm.options.time_zone = try vm.storage.allocator().dupe(u8, value);
        vm.local_zone = null;
    }
    return V.undef;
}

fn unsetenv(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 1) return vm.fail(.err, "unsetenv() takes one argument");
    const key = try envName(vm, args[0]);
    if (Shell.host(vm).os.environment) |*env| _ = env.swapRemove(key);
    if (text.eq(key, "TZ")) {
        vm.options.time_zone = null;
        vm.local_zone = null;
    }
    return V.undef;
}

fn umask(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 1) return vm.fail(.err, "umask() takes one argument");
    const mode = text.toUint32(try vm.number(args[0]));
    const state = &Shell.host(vm).os;
    const old = state.mask;
    state.mask = mode & 0o777;
    return V.int(old);
}

fn writable(vm: *VM) Error!Io.Dir {
    const shell = Shell.host(vm);
    if (!shell.allow_write) return vm.fail(.err, "File writes require --allow-write");
    return shell.file_dir orelse vm.fail(.err, "File access disabled");
}

fn mkdirp(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len == 0 or args.len > 2) return vm.fail(.err, "mkdirp() takes one or two arguments");
    const dir = try writable(vm);
    const path = try name(vm, args[0]);
    const mode = if (args.len == 2) text.toUint32(try vm.number(args[1])) else 0o777;
    _ = dir.createDirPathStatus(vm.clockIo(), path, Shell.host(vm).os.permissions(mode)) catch return vm.fail(.err, "Unable to create directory");
    return V.undef;
}

fn rmdir(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 1) return vm.fail(.err, "rmdir() takes one arguments");
    const dir = try writable(vm);
    dir.deleteDir(vm.clockIo(), try name(vm, args[0])) catch return vm.fail(.err, "Unable to remove directory");
    return V.undef;
}

fn chdir(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 1) return vm.fail(.err, "chdir() takes one argument");
    const shell = Shell.host(vm);
    const dir = shell.file_dir orelse return vm.fail(.err, "File access disabled");
    const path = try name(vm, args[0]);
    const next = dir.openDir(vm.clockIo(), path, .{}) catch return vm.fail(.err, "Unable to change directory");
    errdefer next.close(vm.clockIo());
    // A running worker may still be reading from an earlier directory.
    try shell.os.previous.append(vm.a, next);
    shell.file_dir = next;
    if (vm.options.module_dir != null) vm.options.module_dir = next;
    return V.undef;
}
