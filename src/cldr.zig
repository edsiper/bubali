//! Indexed Unicode locale resources. The table shares identical subtrees
//! (including regional fallbacks) and strings across all locales. Lookups
//! borrow slices directly from the data segment. See tools/cldr.zig.
const std = @import("std");
const Name = []const u8;
const data = @embedFile("unicode/cldr.bin");
const scalar: u32 = 1 << 31;

fn read(at: usize) u32 {
    return std.mem.readInt(u32, data[at..][0..4], .little);
}
fn name(at: u32) Name {
    return std.mem.sliceTo(data[at..], 0);
}
pub const Node = struct {
    index: u32 = 0,
    pub fn exists(n: Node) bool {
        return n.index != 0;
    }
    pub fn len(n: Node) usize {
        return if (n.index == 0 or n.index >= scalar) 0 else read(n.index);
    }
    pub fn key(n: Node, i: usize) Name {
        std.debug.assert(i < n.len());
        return name(read(n.index + 4 + 8 * i));
    }
    pub fn at(n: Node, i: usize) Node {
        if (i >= n.len()) return .{};
        return .{ .index = read(n.index + 8 + 8 * i) };
    }
    pub fn get(n: Node, k: Name) Node {
        var lo: usize = 0;
        var hi = n.len();
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, n.key(mid), k)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return n.at(mid),
            }
        }
        return .{};
    }
    pub fn str(n: Node) Name {
        return if (n.index >= scalar) name(n.index & ~scalar) else "";
    }
    pub fn val(n: Node, k: Name) Name {
        return n.get(k).str();
    }
    pub fn fallback(n: Node, other: Node) Node {
        return if (n.exists()) n else other;
    }
    pub fn path(n: Node, keys: []const Name) Node {
        var result = n;
        for (keys) |k| result = result.get(k);
        return result;
    }
    pub fn integer(n: Node, default: i32) i32 {
        return std.fmt.parseInt(i32, n.str(), 10) catch default;
    }
};
pub fn table(k: Name) Node {
    return (Node{ .index = read(0) }).get(k);
}
pub fn locale(k: Name) Node {
    return table("main").get(k);
}
pub fn forDialect(id: Name, shell: bool) Node {
    if (shell) {
        const compressed = table("shell").get(id);
        if (compressed.exists()) return compressed;
    }
    return locale(id);
}
pub fn keyword(k: Name) Node {
    return table("keywords").get(k);
}
pub fn alias(group: Name, key: Name) Name {
    return table("metadata").get("alias").get(group).get(key).val("_replacement");
}
test "locale data lookup" {
    try std.testing.expectEqualStrings("sr-Latn", alias("languageAlias", "sh"));
    try std.testing.expectEqualStrings("Europe/Brussels", table("zoneIds").val("CET"));
    try std.testing.expectEqualStrings("Asia/Kolkata", table("zoneIds").val("Asia/Calcutta"));
    try std.testing.expectEqualStrings("de-Latn-DE", table("likelySubtags").val("de"));
    try std.testing.expectEqualStrings("janvier", locale("fr").path(&.{ "ca-gregorian", "months", "format", "wide", "1" }).str());
}
