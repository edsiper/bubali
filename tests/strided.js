// Interleaved stores may leave holes, overwrite existing elements or
// stop before a conversion. Check the state visible to the next read.
(function () {
    "use strict";
    function fill(a, start, end, offset) {
        for (let i = start; i < end; ++i) a[3 * i + offset] = i + 1;
        return a.length;
    }
    function copy(dst, src, count) {
        for (let i = 0; i < count; ++i) dst[2 * i] = src[i] + 1;
    }
    const input = [2, 3, 5, 7, 11, 13, 17, 19], trace = [];
    for (let i = 0; i < 200; ++i) {
        fill([], 0, 20, i & 1);
        copy([], input, input.length);
    }
    const a = ["a", "b", "c", "d", "e", "f"];
    print(fill(a, 1, 8, 1), a.join("/"), Object.keys(a));
    const b = new Array(31);
    print(fill(b, 0, 8, 1), 0 in b, 1 in b, 2 in b, 30 in b);
    const alias = input.slice();
    copy(alias, alias, alias.length);
    print(alias.join("/"), Object.keys(alias));
    const partial = [], reads = input.slice();
    Object.defineProperty(reads, 4, {get() {
        trace.push(partial.length, partial[6], 3 in partial);
        throw 21;
    }});
    try { copy(partial, reads, 8); } catch (e) { trace.push(e); }
    print(trace.join(), Object.keys(partial));
    for (const offset of [-3, 1.5, 70000]) {
        const target = [];
        print(fill(target, 0, 4, offset), Object.keys(target));
    }
    const locked = [];
    Object.defineProperty(locked, "length", { writable: false });
    try { fill(locked, 0, 12, 1); } catch (e) { print(e.name, locked.length); }
    const inherited = [];
    Object.defineProperty(Array.prototype, 13, {configurable: true, set(x) {
        trace.push("set", x, this.length);
    }});
    try { fill(inherited, 0, 10, 1); } finally { delete Array.prototype[13]; }
    print(trace.join(), Object.keys(inherited));
})();
