//! Unicode BCP 47 locale identifiers. A Tag and all its components borrow
//! storage from the arena supplied to parse. Serializing is deterministic,
//! including when the language, variants or extension keys change.
const std = @import("std");
const cldr = @import("cldr.zig");
const Name = []const u8;
const eq = @import("text.zig").eq;
const A = std.mem.Allocator;
const ascii = std.ascii;
const Names = std.ArrayList(Name);
const Buffer = std.ArrayList(u8);
pub const Error = error{ InvalidTag, OutOfMemory };
fn before(_: void, l: Name, r: Name) bool {
    return std.mem.lessThan(u8, l, r);
}
fn add(buf: *Buffer, a: A, value: Name) !void {
    if (value.len == 0) return;
    if (buf.items.len != 0) try buf.append(a, '-');
    try buf.appendSlice(a, value);
}
pub fn alpha(s: Name) bool {
    for (s) |c| if (!ascii.isAlphabetic(c)) return false;
    return true;
}
fn digits(s: Name) bool {
    for (s) |c| if (!ascii.isDigit(c)) return false;
    return true;
}
fn alnum(s: Name) bool {
    for (s) |c| if (!ascii.isAlphanumeric(c)) return false;
    return true;
}
pub fn language(s: Name) bool {
    return s.len >= 2 and s.len <= 8 and s.len != 4 and alpha(s);
}
pub fn script(s: Name) bool {
    return s.len == 4 and alpha(s);
}
pub fn region(s: Name) bool {
    return (s.len == 2 and alpha(s)) or (s.len == 3 and digits(s));
}
fn variant(s: Name) bool {
    return (s.len >= 5 and s.len <= 8 or (s.len == 4 and ascii.isDigit(s[0]))) and alnum(s);
}
pub fn unicodeType(s: Name) bool {
    var it = std.mem.splitScalar(u8, s, '-');
    while (it.next()) |part| if (part.len < 3 or part.len > 8 or !alnum(part)) return false;
    return true;
}
pub fn title(a: A, s: Name) !Name {
    const result = try ascii.allocLowerString(a, s);
    if (s.len != 0) result[0] = ascii.toUpper(result[0]);
    return result;
}
fn split(a: A, s: Name) Error![]Name {
    var array: Names = .empty;
    var it = std.mem.splitScalar(u8, s, '-');
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 8 or !alnum(part)) return error.InvalidTag;
        try array.append(a, part);
    }
    return array.items;
}
fn sorted(items: []Name, reject_duplicates: bool) Error![]Name {
    std.mem.sortUnstable(Name, items, {}, before);
    var count: usize = 0;
    for (items) |v| {
        if (count != 0 and eq(items[count - 1], v)) {
            if (reject_duplicates) return error.InvalidTag;
            continue;
        }
        items[count] = v;
        count += 1;
    }
    return items[0..count];
}
pub fn validVariants(a: A, s: Name) !bool {
    const parts = split(a, try ascii.allocLowerString(a, s)) catch |err| switch (err) {
        error.InvalidTag => return false,
        else => return error.OutOfMemory,
    };
    for (parts) |part| if (!variant(part)) return false;
    _ = sorted(parts, true) catch return false;
    return true;
}
fn member(s: Name, x: Name) bool {
    var it = std.mem.tokenizeScalar(u8, s, ' ');
    while (it.next()) |part| if (eq(part, x)) return true;
    return false;
}

pub const Base = struct {
    lang: Name = "und",
    script: Name = "",
    region: Name = "",
    variants: Name = "",

    fn write(base: Base, a: A, buf: *Buffer) !void {
        try add(buf, a, base.lang);
        try add(buf, a, base.script);
        try add(buf, a, base.region);
        try add(buf, a, base.variants);
    }
    pub fn formatName(base: Base, a: A) !Name {
        var out: Buffer = .empty;
        try base.write(a, &out);
        return out.items;
    }
    fn likely(base: Base, script_id: Name, region_id: Name) ?Base {
        var buf: [24]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}{s}{s}{s}{s}", .{ base.lang, if (script_id.len == 0) "" else "-", script_id, if (region_id.len == 0) "" else "-", region_id }) catch return null;
        const value = cldr.table("likelySubtags").val(key);
        if (value.len == 0) return null;
        var it = std.mem.tokenizeScalar(u8, value, '-');
        return .{ .lang = it.next() orelse return null, .script = it.next() orelse return null, .region = it.next() orelse return null };
    }
    pub fn maximize(base: Base) Base {
        const sc = if (eq(base.script, "Zzzz")) "" else base.script;
        const rg = if (eq(base.region, "ZZ")) "" else base.region;
        const l = base.likely(sc, rg) orelse base.likely(sc, "") orelse base.likely("", rg) orelse base.likely("", "") orelse return base;
        return .{ .lang = if (eq(base.lang, "und")) l.lang else base.lang, .script = if (sc.len == 0) l.script else sc, .region = if (rg.len == 0) l.region else rg, .variants = base.variants };
    }
    fn same(base: Base, b: Base) bool {
        return eq(base.lang, b.lang) and eq(base.script, b.script) and eq(base.region, b.region);
    }
    pub fn minimize(base: Base) Base {
        const max = base.maximize();
        var candidate = Base{ .lang = max.lang, .variants = base.variants };
        if (max.same(candidate.maximize())) return candidate;
        candidate.region = max.region;
        if (max.same(candidate.maximize())) return candidate;
        candidate.region = "";
        candidate.script = max.script;
        if (max.same(candidate.maximize())) return candidate;
        return max;
    }
    fn replace(base: *Base, a: A, replacement: Name, variants: *Names) !void {
        var it = std.mem.tokenizeScalar(u8, replacement, '-');
        const lang = it.next().?;
        if (!eq(lang, "und")) base.lang = lang;
        while (it.next()) |item| {
            if (script(item)) {
                if (base.script.len == 0) base.script = item;
            } else if (region(item)) {
                if (base.region.len == 0) base.region = item;
            } else if (variant(item)) try variants.append(a, item);
        }
    }
    fn canonicalize(base: *Base, a: A, original: []Name) Error!void {
        const list = try sorted(original, true);
        var variants: Names = .empty;
        if (base.region.len != 0) {
            const alias = cldr.alias("languageAlias", try std.mem.join(a, "-", &.{ base.lang, base.region }));
            if (alias.len != 0) {
                base.region = "";
                try base.replace(a, alias, &variants);
            }
        }
        var i: usize = 0;
        while (i < list.len) : (i += 1) {
            const part = list[i];
            if (i + 1 < list.len and eq(part, "hepburn") and eq(list[i + 1], "heploc")) {
                try variants.append(a, "alalc97");
                i += 1;
                continue;
            }
            var alias = cldr.alias("languageAlias", try std.mem.join(a, "-", &.{ base.lang, part }));
            if (alias.len == 0) alias = cldr.alias("languageAlias", try std.mem.concat(a, u8, &.{ "und-", part }));
            if (alias.len != 0) {
                try base.replace(a, alias, &variants);
            } else {
                const preferred = cldr.alias("variantAlias", part);
                try variants.append(a, if (preferred.len != 0) preferred else part);
            }
        }
        const replacement = cldr.alias("languageAlias", base.lang);
        if (replacement.len != 0) try base.replace(a, replacement, &variants);
        const sc = cldr.alias("scriptAlias", base.script);
        if (sc.len != 0) base.script = sc;
        const regions = cldr.alias("territoryAlias", base.region);
        if (regions.len != 0) {
            base.region = "";
            const likely_region = base.maximize().region;
            base.region = if (member(regions, likely_region)) likely_region else std.mem.sliceTo(regions, ' ');
        }
        base.variants = try std.mem.join(a, "-", try sorted(variants.items, false));
    }
    fn parse(a: A, tokens: []Name, index: *usize) Error!Base {
        if (index.* >= tokens.len or !language(tokens[index.*])) return error.InvalidTag;
        var base = Base{ .lang = tokens[index.*] };
        index.* += 1;
        if (index.* < tokens.len and script(tokens[index.*])) {
            base.script = try title(a, tokens[index.*]);
            index.* += 1;
        }
        if (index.* < tokens.len and region(tokens[index.*])) {
            base.region = try ascii.allocUpperString(a, tokens[index.*]);
            index.* += 1;
        }
        const start = index.*;
        while (index.* < tokens.len and variant(tokens[index.*])) index.* += 1;
        try base.canonicalize(a, tokens[start..index.*]);
        return base;
    }
};

pub fn canonicalValue(key: Name, value: Name) Name {
    if (eq(key, "rg") or eq(key, "sd")) {
        const replacement = cldr.alias("subdivisionAlias", value);
        if (replacement.len != 0) return std.mem.sliceTo(replacement, ' ');
    }
    const keys = cldr.keyword(key);
    const direct = keys.get(value);
    if (direct.exists()) {
        const preferred = direct.val("_preferred");
        return if (preferred.len == 0) value else preferred;
    }
    for (0..keys.len()) |i| {
        const item = keys.at(i);
        if (item.get("_preferred").exists()) continue;
        var aliases = std.mem.tokenizeScalar(u8, item.val("_alias"), ' ');
        while (aliases.next()) |alias| if (ascii.eqlIgnoreCase(alias, value)) return keys.key(i);
    }
    return value;
}
pub const Keyword = struct {
    key: Name,
    value: Name,
    fn less(_: void, l: Keyword, r: Keyword) bool {
        return before({}, l.key, r.key);
    }
};
const Pairs = std.ArrayList(Keyword);
/// Convert a POSIX environment locale to a default language tag. Unsupported
/// languages are handled by ResolveLocale, just like explicit requests.
pub fn systemLocale(arena: A, identifier: Name) !Name {
    const raw = std.mem.sliceTo(std.mem.sliceTo(identifier, '.'), '@');
    if (raw.len == 0 or ascii.eqlIgnoreCase(raw, "POSIX") or ascii.eqlIgnoreCase(raw, "C")) return "en-US";
    const name = try arena.dupe(u8, raw);
    std.mem.replaceScalar(u8, name, '_', '-');
    const t = Tag.parse(arena, name) catch |e| switch (e) {
        error.InvalidTag => return "en-US",
        error.OutOfMemory => return e,
    };
    return t.base.formatName(arena);
}

pub const Tag = struct {
    base: Base,
    attrs: []const Name = &.{},
    keywords: Pairs = .empty,
    extensions: []const Name = &.{},
    private: Name = "",

    pub fn parse(a: A, s: Name) Error!Tag {
        const tokens = try split(a, try ascii.allocLowerString(a, s));
        var index: usize = 0;
        var result = Tag{ .base = try Base.parse(a, tokens, &index) };
        var extensions: Names = .empty;
        var seen: [128]bool = @splat(false);
        while (index < tokens.len) {
            const entry = tokens[index];
            if (entry.len != 1 or seen[entry[0]] or index + 1 == tokens.len) return error.InvalidTag;
            seen[entry[0]] = true;
            const start = index;
            index += 1;
            if (entry[0] == 'x') {
                result.private = try std.mem.join(a, "-", tokens[start..]);
                break;
            }
            while (index < tokens.len and tokens[index].len != 1) index += 1;
            if (index == start + 1) return error.InvalidTag;
            switch (entry[0]) {
                'u' => try result.unicode(a, tokens[start + 1 .. index]),
                't' => try extensions.append(a, try transformed(a, tokens[start + 1 .. index])),
                else => try extensions.append(a, try std.mem.join(a, "-", tokens[start..index])),
            }
        }
        result.extensions = try sorted(extensions.items, false);
        return result;
    }
    fn unicode(tag: *Tag, a: A, sub: []Name) Error!void {
        var i: usize = 0;
        while (i < sub.len and sub[i].len >= 3) i += 1;
        tag.attrs = try sorted(sub[0..i], false);
        while (i < sub.len) {
            const key = sub[i];
            if (key.len != 2 or !ascii.isAlphabetic(key[1])) return error.InvalidTag;
            i += 1;
            const start = i;
            while (i < sub.len and sub[i].len >= 3) i += 1;
            if (tag.get(key) != null) continue;
            try tag.set(a, key, try std.mem.join(a, "-", sub[start..i]));
        }
    }
    fn transformed(a: A, sub: []Name) Error!Name {
        var buf: Buffer = .empty;
        try buf.append(a, 't');
        var i: usize = 0;
        if (language(sub[0])) {
            const base = try Base.parse(a, sub, &i);
            try add(&buf, a, try ascii.allocLowerString(a, try base.formatName(a)));
        }
        var fields: Pairs = .empty;
        while (i < sub.len) {
            const key = sub[i];
            if (key.len != 2 or !ascii.isAlphabetic(key[0]) or !ascii.isDigit(key[1])) return error.InvalidTag;
            i += 1;
            const start = i;
            while (i < sub.len and sub[i].len >= 3) i += 1;
            if (start == i) return error.InvalidTag;
            const value = canonicalValue(key, try std.mem.join(a, "-", sub[start..i]));
            try fields.append(a, .{ .key = key, .value = value });
        }
        std.mem.sort(Keyword, fields.items, {}, Keyword.less);
        for (fields.items) |f| {
            try add(&buf, a, f.key);
            try add(&buf, a, f.value);
        }
        return buf.items;
    }
    pub fn get(tag: Tag, key: Name) ?Name {
        for (tag.keywords.items) |entry| if (eq(key, entry.key)) return entry.value;
        return null;
    }
    pub fn set(tag: *Tag, a: A, key: Name, value: Name) !void {
        const preferred = canonicalValue(key, try ascii.allocLowerString(a, value));
        const entry = Keyword{ .key = key, .value = if (eq(preferred, "true")) "" else preferred };
        for (tag.keywords.items, 0..) |*item, i| {
            switch (std.mem.order(u8, key, item.key)) {
                .lt => return tag.keywords.insert(a, i, entry),
                .eq => {
                    item.* = entry;
                    return;
                },
                .gt => {},
            }
        }
        try tag.keywords.append(a, entry);
    }
    fn writeUnicode(tag: Tag, a: A, buf: *Buffer) !void {
        if (tag.attrs.len == 0 and tag.keywords.items.len == 0) return;
        try add(buf, a, "u");
        for (tag.attrs) |attr| try add(buf, a, attr);
        for (tag.keywords.items) |entry| {
            try add(buf, a, entry.key);
            try add(buf, a, entry.value);
        }
    }
    pub fn serialize(tag: Tag, a: A) !Name {
        return tag.display(a, false);
    }
    // ICU's legacy locale-keyword conversion removes singleton values
    // 'yes' and 'true'. Keep well-formed subtags internally so the base
    // locale and all Unicode keywords remain available for matching.
    fn external(ext: Name, shell: bool) Name {
        if (shell and ext.len > 2 and (eq(ext[2..], "true") or eq(ext[2..], "yes"))) return ext[0..1];
        return ext;
    }
    pub fn incompleteExtension(tag: Tag) bool {
        if (tag.attrs.len == 0 and tag.keywords.items.len == 0) return false;
        for (tag.extensions) |ext| if (ext[0] > 'u' and external(ext, true).len == 1) return true;
        return external(tag.private, true).len == 1;
    }
    pub fn display(tag: Tag, a: A, shell: bool) !Name {
        var buf: Buffer = .empty;
        try tag.base.write(a, &buf);
        for (tag.extensions) |ext| if (ext[0] < 'u') try add(&buf, a, external(ext, shell));
        try tag.writeUnicode(a, &buf);
        for (tag.extensions) |ext| if (ext[0] > 'u') try add(&buf, a, external(ext, shell));
        try add(&buf, a, external(tag.private, shell));
        return buf.items;
    }
};

test "language aliases, likely regions, variants and extension syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Name, Name }{
        .{ "sh-u-nu-latn-ca-islamicc", "sr-Latn-u-ca-islamic-civil-nu-latn" },
        .{ "und-Armn-SU", "und-Armn-AM" },
        .{ "JA-latn-hepburn-heploc", "ja-Latn-alalc97" },
        .{ "de-t-iw-M0-names-u-kn-yes-x-A", "de-t-he-m0-prprname-u-kn-x-a" },
        .{ "cmn-hans-cn-u-ca-t-ca-x-t-u", "zh-Hans-CN-t-ca-u-ca-x-t-u" },
    }) |row| {
        const tag = try Tag.parse(a, row[0]);
        try std.testing.expectEqualStrings(row[1], try tag.serialize(a));
    }
    for ([_]Name{ "en--US", "en-u-a", "abcd", "en-1901-1901", "es-t-m0", "en-t-en-1996-1996", "en-u-11-foo" }) |s|
        try std.testing.expectError(error.InvalidTag, Tag.parse(a, s));
}
