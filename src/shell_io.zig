//! File and input services for the optional standalone shell. The core
//! engine performs no file I/O on behalf of these functions.
const std = @import("std");
const Io = std.Io;
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const Shell = @import("shell.zig").Shell;
const V = @import("value.zig").Value;
const Object = @import("heap.zig").Object;
const text = @import("text.zig");
const buffers = @import("buffers.zig");
const arg = @import("builtins.zig").arg;
const Name = []const u8;
const max_bytes = 64 * 1024 * 1024;

pub fn readLine(reader: *Io.Reader, a: std.mem.Allocator) !?Name {
    var out = Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    const n = try reader.streamDelimiterLimit(&out.writer, '\n', .limited(max_bytes));
    if (reader.bufferedLen() != 0) reader.toss(1) else if (n == 0) {
        out.deinit();
        return null;
    }
    const bytes = try out.toOwnedSlice();
    return bytes;
}

fn readline(vm: *VM, _: V, _: []const V) Error!V {
    const reader = Shell.host(vm).input orelse return V.undef;
    if (vm.options.output) |out| try out.flush();
    const line = readLine(reader, vm.temp()) catch return vm.fail(.err, "Unable to read line");
    const s = line orelse return V.undef;
    return vm.utf8String(std.mem.trimEnd(u8, s, "\r"));
}

fn filename(vm: *VM, value: V) Error!Name {
    const name = try text.utf8(vm.temp(), try vm.string(value));
    if (std.mem.findScalar(u8, name, 0) != null) return vm.typeError("Invalid file name");
    return name;
}

fn fileError(vm: *VM, name: Name, reading: bool) Error {
    const msg = std.mem.concat(vm.temp(), u8, &.{ if (reading) "Error loading file: " else "Error writing file: ", name }) catch return error.OutOfMemory;
    return vm.fail(.err, msg);
}

fn readBytes(vm: *VM, name: Name) Error![]u8 {
    const dir = Shell.host(vm).file_dir orelse return vm.fail(.err, "File access disabled");
    return dir.readFileAlloc(vm.clockIo(), name, vm.a, .limited(max_bytes)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return fileError(vm, name, true);
    };
}

fn read(vm: *VM, this: V, args: []const V) Error!V {
    const mode = arg(args, 1);
    if (mode.isString() and text.eq(mode.bytes(), "binary")) return readBuffer(vm, this, args);
    const contents = try readBytes(vm, try filename(vm, arg(args, 0)));
    defer vm.a.free(contents);
    return vm.utf8String(contents);
}

fn readBuffer(vm: *VM, _: V, args: []const V) Error!V {
    const contents = try readBytes(vm, try filename(vm, arg(args, 0)));
    errdefer vm.a.free(contents);
    return vm.object(.array_buffer, .{ .buffer = .{
        .bytes = contents,
        .maximum = contents.len,
        .resizable = false,
        .shared = false,
    } });
}

fn execute(vm: *VM, _: V, args: []const V) Error!V {
    // The native load() call may itself run a long script. Keep its
    // argument values alive and isolate its temporary arena, so that the
    // nested script can collect garbage at normal safepoints.
    var local: [4]V = undefined;
    const files = if (args.len <= local.len) local[0..args.len] else try vm.temp().alloc(V, args.len);
    @memcpy(files, args);
    var roots = rt.NativeRoots{ .values = files };
    roots.link(vm);
    defer roots.unlink(vm);
    for (files) |value| {
        const name = try filename(vm, value);
        const source = try readBytes(vm, name);
        defer vm.a.free(source);
        const code = vm.compile(source, name) catch |err| {
            if (err == error.SyntaxError) return vm.fail(.syntax_error, vm.diagnostic.message);
            return err;
        };
        defer vm.releaseCode(code);
        const saved = vm.scratch;
        const used = vm.scratch_used;
        vm.scratch = .init(vm.a);
        vm.scratch_used = false;
        vm.gc_block -= 1;
        defer {
            vm.gc_block += 1;
            vm.scratch.deinit();
            vm.scratch = saved;
            vm.scratch_used = used;
        }
        _ = try vm.run(code);
    }
    return V.undef;
}

fn exists(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 1) return vm.fail(.err, "exists() takes one argument");
    const name = try filename(vm, args[0]);
    const dir = Shell.host(vm).file_dir orelse return V.no;
    dir.access(vm.clockIo(), name, .{}) catch return V.no;
    return V.yes;
}

fn outputBytes(vm: *VM, value: V) Error!Name {
    if (buffers.isBuffer(value)) {
        const buffer = Object.from(value).data.buffer;
        if (buffer.shared or buffer.detached) return vm.typeError("Expected a non-shared ArrayBuffer");
        return buffer.bytes;
    }
    if (buffers.isView(value)) {
        const view = Object.from(value).data.view;
        if (view.backing().shared) return vm.typeError("Expected a non-shared buffer view");
        const n = view.byteLength() orelse return vm.typeError("Out-of-bounds buffer view");
        return view.backing().bytes[view.offset..][0..n];
    }
    return text.utf8(vm.temp(), try vm.string(value));
}

fn writeFile(vm: *VM, _: V, args: []const V) Error!V {
    if (args.len != 2) return vm.fail(.err, "writeFile() expects a name and data");
    const shell = Shell.host(vm);
    if (!shell.allow_write) return vm.fail(.err, "File writes require --allow-write");
    const dir = shell.file_dir orelse return vm.fail(.err, "File access disabled");
    const name = try filename(vm, args[0]);
    const bytes = try outputBytes(vm, args[1]);
    dir.writeFile(vm.clockIo(), .{ .sub_path = name, .data = bytes, .flags = .{ .permissions = if (vm.options.dialect.d8) shell.os.permissions(0o666) else .default_file } }) catch return fileError(vm, name, false);
    return V.undef;
}

fn getContext(vm: *VM, _: V, _: []const V) Error!V {
    return vm.continuation_data;
}

fn setContext(vm: *VM, _: V, args: []const V) Error!V {
    vm.continuation_data = arg(args, 0);
    return V.undef;
}

fn traceEnabled(vm: *VM, _: V, args: []const V) Error!V {
    if (!arg(args, 0).isString()) return vm.typeError("Trace event category must be a string.");
    return V.no;
}

fn emitTrace(vm: *VM, receiver: V, args: []const V) Error!V {
    return traceEnabled(vm, receiver, &.{arg(args, 1)});
}

fn extras(vm: *VM, _: V, _: []const V) Error!V {
    return vm.realm.extras;
}

fn hooksUnavailable(vm: *VM, _: V, _: []const V) Error!V {
    return vm.fail(.err, "d8.promise.setHooks is disabled due to missing build flag v8_enabale_javascript_in_promise_hooks");
}

fn installExtras(vm: *VM, d8: V) Error!void {
    const obj = try vm.heap.object(V.nil, .ordinary);
    vm.realm.extras = obj;
    try Shell.method(vm, obj, "isTraceCategoryEnabled", 1, traceEnabled);
    try Shell.method(vm, obj, "trace", 5, emitTrace);
    try Shell.method(vm, obj, "getContinuationPreservedEmbedderData", 0, getContext);
    try Shell.method(vm, obj, "setContinuationPreservedEmbedderData", 1, setContext);
    try vm.builtin(obj, "console", try vm.get(vm.globalObject(), "console"));
    const promise = try vm.object(.object, .ordinary);
    try vm.put(promise, "setHooks", try Shell.publicFunction(vm, "setHooks", 4, hooksUnavailable));
    try vm.put(d8, "promise", promise);
    try vm.put(d8, "getContinuationPreservedEmbedderDataViaAPIForTesting", try Shell.publicFunction(vm, "getContinuationPreservedEmbedderDataViaAPIForTesting", 0, getContext));
    try vm.put(d8, "getExtrasBindingObject", try Shell.publicFunction(vm, "getExtrasBindingObject", 0, extras));
}

pub fn install(shell: *Shell, vm: *VM, global: V) Error!void {
    try Shell.method(vm, global, "readline", 0, readline);
    try @import("console.zig").installOutput(vm, "write");
    const clone = @import("clone.zig");
    if (!vm.options.dialect.d8) try Shell.method(vm, global, "structuredClone", 1, clone.structuredClone);
    const d8 = try vm.object(.object, .ordinary);
    try vm.builtin(global, "d8", d8);
    try installExtras(vm, d8);
    if (vm.options.dialect.d8 or vm.options.expose_fast_api) try @import("shell_test.zig").install(vm, d8);
    if (vm.options.dialect.d8) {
        try Shell.method(vm, d8, "terminate", 0, Shell.terminate);
        try @import("shell_extra.zig").install(vm, d8);
    }
    try @import("shell_profile.zig").install(vm, d8);
    const serializer = try vm.object(.object, .ordinary);
    try vm.put(d8, "serializer", serializer);
    try Shell.method(vm, serializer, "serialize", 0, clone.serialize);
    try Shell.method(vm, serializer, "deserialize", if (vm.options.dialect.d8) 1 else 0, clone.deserialize);
    if (shell.file_dir == null) return;
    const file = try vm.object(.object, .ordinary);
    try vm.put(d8, "file", file);
    try Shell.method(vm, file, "read", 0, read);
    try Shell.method(vm, file, "execute", 0, execute);
    try Shell.method(vm, file, "exists", 0, exists);
    try Shell.method(vm, global, "read", 0, read);
    try Shell.method(vm, global, "readbuffer", 0, readBuffer);
    try Shell.method(vm, global, "load", 0, execute);
    if (shell.allow_write or vm.options.dialect.d8) try Shell.method(vm, global, "writeFile", 0, writeFile);
}
