//! Attribute samples to named reads with a separate instrumented run.
//! Reuse labels only for a byte-for-byte identical classification map.
//! The annotated run never contributes any samples to the result.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const nested = 16;

const Mapping = struct { base: u64, tags: Bytes };
const Event = union(enum) { map: Mapping, pc: u64 };

const Trace = struct {
    bytes: Bytes,

    fn word(t: *Trace) !u64 {
        if (t.bytes.len < 8) return error.Truncated;
        const value = std.mem.readInt(u64, t.bytes[0..8], .little);
        t.bytes = t.bytes[8..];
        return value;
    }

    fn next(t: *Trace) !?Event {
        if (t.bytes.len == 0) return null;
        const pc = try t.word();
        if (pc != 0) return .{ .pc = pc };
        const addr = try t.word();
        const len = try t.word();
        if (addr % 4096 != 0 or len == 0 or len > t.bytes.len) return error.InvalidMap;
        const tags = t.bytes[0..@intCast(len)];
        t.bytes = t.bytes[tags.len..];
        return .{ .map = .{ .base = addr, .tags = tags } };
    }

    fn nextMap(t: *Trace) !?Mapping {
        while (try t.next()) |event| if (event == .map) return event.map;
        return null;
    }
};

const Span = struct {
    start: usize,
    end: usize,
    root: usize,
    step: usize,
    op: Bytes,
    key: Bytes,
    hits: usize = 0,

    fn same(x: Span, y: Span) bool {
        return x.start == y.start and x.end == y.end and x.root == y.root and x.step == y.step and
            std.mem.eql(u8, x.op, y.op) and std.mem.eql(u8, x.key, y.key);
    }
};

const Image = struct {
    spans: []Span,
    ambiguous: bool = false,
    used: bool = false,

    fn hit(im: *Image, offset: usize) !void {
        if (im.ambiguous) return error.AmbiguousLabels;
        var lo: usize = 0;
        var hi = im.spans.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (im.spans[mid].end <= offset) lo = mid + 1 else hi = mid;
        }
        if (lo == im.spans.len or im.spans[lo].start > offset) return error.UnlabelledRead;
        im.spans[lo].hits += 1;
        im.used = true;
    }
};

// References and label strings are borrowed from the two input buffers.
// Multiple publications can have the same tag map. Require agreement on
// all labels if a sampled read needs that map.
const Labels = std.StringArrayHashMapUnmanaged(Image);

fn add(a: Allocator, labels: *Labels, tags: Bytes, spans: []Span) !void {
    var cursor: usize = 0;
    for (spans) |s| {
        if (s.start < cursor or s.start >= s.end or s.end > tags.len) return error.InvalidRange;
        for (tags[cursor..s.start]) |b| if (b & nested != 0) return error.UnlabelledRead;
        for (tags[s.start..s.end]) |b| if (b & nested == 0) return error.MismatchedRange;
        cursor = s.end;
    }
    for (tags[cursor..]) |b| if (b & nested != 0) return error.UnlabelledRead;
    if (spans.len == 0) return;
    const entry = try labels.getOrPut(a, tags);
    if (!entry.found_existing) {
        entry.value_ptr.* = .{ .spans = spans };
        return;
    }
    const prior = entry.value_ptr;
    if (prior.spans.len == spans.len) {
        for (prior.spans, spans) |x, y| {
            if (!x.same(y)) break;
        } else return;
    }
    prior.ambiguous = true;
}

fn number(text: ?Bytes, base: u8) !usize {
    return std.fmt.parseInt(usize, text orelse return error.MissingField, base);
}

fn metadata(arena: Allocator, log: Bytes, recorded: Bytes) !Labels {
    var labels: Labels = .empty;
    var pending: std.ArrayList(Span) = .empty;
    var ref = Trace{ .bytes = recorded };
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    while (lines.next()) |line| {
        var it = std.mem.splitScalar(u8, line, ' ');
        const token = it.next().?;
        if (std.mem.eql(u8, token, "map")) {
            const m = try ref.nextMap() orelse return error.UnexpectedMap;
            _ = try number(it.next(), 16);
            if (try number(it.next(), 16) != m.base or try number(it.next(), 10) != m.tags.len)
                return error.MismatchedMap;
            try add(arena, &labels, m.tags, try pending.toOwnedSlice(arena));
        } else if (std.mem.eql(u8, token, "slice")) {
            const start = try number(it.next(), 10);
            const end = try number(it.next(), 10);
            const pc = try number(it.next(), 10);
            const step = try number(it.next(), 10);
            const op = it.next() orelse return error.MissingField;
            const name = it.rest();
            if (std.mem.findAny(u8, name, "\r\t") != null) return error.InvalidName;
            try pending.append(arena, .{ .start = start, .end = end, .root = pc, .step = step, .op = op, .key = name });
        } else return error.InvalidLabels;
    }
    if (pending.items.len != 0 or try ref.nextMap() != null) return error.MissingMap;
    return labels;
}

fn collect(a: Allocator, labels: *Labels, bytes: Bytes) !usize {
    var t = Trace{ .bytes = bytes };
    var pages: std.AutoHashMapUnmanaged(u64, struct { m: Mapping, image: ?*Image }) = .empty;
    defer pages.deinit(a);
    var count: usize = 0;
    while (try t.next()) |e| switch (e) {
        .map => |m| {
            const image = labels.getPtr(m.tags);
            for (0..(m.tags.len + 4095) / 4096) |i|
                try pages.put(a, m.base / 4096 + i, .{ .m = m, .image = image });
        },
        .pc => |pc| {
            const slot = pages.get(pc / 4096) orelse continue;
            const offset: usize = @intCast(pc - slot.m.base);
            if (offset >= slot.m.tags.len or slot.m.tags[offset] & nested == 0) continue;
            const im = slot.image orelse return error.UnmatchedMap;
            try im.hit(offset);
            count += 1;
        },
    };
    return count;
}

fn read(a: Allocator, io: std.Io, name: Bytes) !Bytes {
    return std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(128 * 1024 * 1024));
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 4) return error.ExpectedLabelsReferenceAndTraces;
    var labels = try metadata(a, try read(a, init.io, args[1]), try read(a, init.io, args[2]));
    var samples: usize = 0;
    for (args[3..]) |file| {
        const data = try read(std.heap.page_allocator, init.io, file);
        defer std.heap.page_allocator.free(data);
        samples += try collect(std.heap.page_allocator, &labels, data);
    }
    if (samples == 0) return error.NoInlinedReads;
    var buf: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const out = &output.interface;
    try out.writeAll("start\tend\troot_pc\tstep\toperation\tname\tsamples\tmap_sha256\n");
    for (labels.keys(), labels.values()) |tags, image| {
        if (!image.used) continue;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(tags, &digest, .{});
        for (image.spans) |s| try out.print("{d}\t{d}\t{d}\t{d}\t{s}\t{s}\t{d}\t{x}\n", .{
            s.start, s.end, s.root, s.step, s.op, s.key, s.hits, &digest,
        });
    }
    try out.flush();
}

const fixture = struct {
    const zero = "\x00\x00\x00\x00\x00\x00\x00\x00";
    const one = "\x01" ++ "\x00\x00\x00\x00\x00\x00\x00";
    const three = "\x03" ++ "\x00\x00\x00\x00\x00\x00\x00";
    const page = "\x00\x10" ++ "\x00\x00\x00\x00\x00\x00";
    const next = "\x01\x10" ++ "\x00\x00\x00\x00\x00\x00";
    const other = "\x00\x20" ++ "\x00\x00\x00\x00\x00\x00";
    const first = zero ++ page ++ three ++ "\x10\x10\x04";
    const map = "map 0 1000 3\n";
    const log = "slice 0 1 7 2 field x\nslice 1 2 7 3 element -\n" ++ map;
};

test "samples follow mappings in publication order, including address reuse" {
    const f = fixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var labels = try metadata(arena.allocator(), f.log ++ f.log, f.first ++ f.page ++ f.first);
    const relocated = f.zero ++ f.other ++ f.three ++ "\x10\x10\x04";
    const replacement = f.zero ++ f.page ++ f.one ++ "\x04";
    const samples = f.page ++ f.first ++ f.next ++ f.next ++ relocated ++ f.other ++
        replacement ++ f.page ++ f.next;
    try std.testing.expectEqual(3, try collect(std.testing.allocator, &labels, samples));
    const image = labels.get("\x10\x10\x04").?;
    try std.testing.expectEqual(1, image.spans[0].hits);
    try std.testing.expectEqual(2, image.spans[1].hits);
    try std.testing.expectEqual(0, try collect(std.testing.allocator, &labels, f.next));
}

test "every and only nested read byte must have one label" {
    const f = fixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.UnlabelledRead, metadata(a, "slice 1 2 7 0 field x\n" ++ f.map, f.first));
    try std.testing.expectError(error.UnlabelledRead, metadata(a, "slice 0 1 7 0 field x\n" ++ f.map, f.first));
    try std.testing.expectError(error.MismatchedRange, metadata(a, "slice 0 3 7 0 field x\n" ++ f.map, f.first));
    try std.testing.expectError(error.InvalidRange, metadata(a, "slice 0 2 7 0 field x\n" ++ f.log, f.first));
    try std.testing.expectError(error.InvalidRange, metadata(a, "slice 0 4 7 0 field x\n" ++ f.map, f.first));
    try std.testing.expectError(error.MismatchedMap, metadata(a, "map 0 2000 3\n", f.first));
    try std.testing.expectError(error.MissingMap, metadata(a, "", f.first));
}

test "reject unknown maps and conflicting labels on sampled reads" {
    const f = fixture;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alternate = "slice 0 1 7 2 field z\nslice 1 2 7 3 element -\n" ++ f.map;
    var labels = try metadata(arena.allocator(), f.log ++ alternate, f.first ++ f.first);
    try std.testing.expectError(error.AmbiguousLabels, collect(std.testing.allocator, &labels, f.first ++ f.page));
    const changed = f.zero ++ f.page ++ f.three ++ "\x10\x10\x02";
    try std.testing.expectError(error.UnmatchedMap, collect(std.testing.allocator, &labels, changed ++ f.page));
}

test "incomplete records and unaligned maps are invalid" {
    const f = fixture;
    var labels: Labels = .empty;
    const a = std.testing.allocator;
    try std.testing.expectError(error.Truncated, collect(a, &labels, f.first ++ "\x01"));
    try std.testing.expectError(error.Truncated, collect(a, &labels, f.zero ++ f.page));
    try std.testing.expectError(error.InvalidMap, collect(a, &labels, f.zero ++ f.page ++ f.three ++ "\x10"));
    try std.testing.expectError(error.InvalidMap, collect(a, &labels, f.zero ++ f.next ++ f.one ++ "\x10"));
}
