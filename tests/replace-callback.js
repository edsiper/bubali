// Reuse one optimized site while changing each link in the replacement
// protocol. A callback can affect subsequent calls after matching finishes.
(function () {
    function replace(s, re, sub) {
        return s.replace(re, sub);
    }
    const p = RegExp.prototype, sym = Symbol.replace;
    const exec = p.exec, method = p[sym], builtin = String.prototype.replace;
    const regex = /(a)|(z)/g;
    let sum = 0;
    for (let i = 0; i < 180; i++) sum += replace("az", regex, "$2_$1").length;
    const log = [];
    const collect = typeof gc === "function" ? gc : () => {};
    print(sum, replace("a😃z", regex, function (m, a, z, i, s) {
        log.push([m, a, z, i, s, this === undefined, regex.lastIndex, RegExp.lastMatch]);
        if (i === 0) {
            regex.lastIndex = 5;
            p[sym] = () => "new method";
            collect();
            log.push(replace("a", regex, "b"));
            p[sym] = method;
            p.exec = () => null;
        }
        return {toString() { log.push("converted"); return i; }};
    }));
    print(JSON.stringify(log), regex.lastIndex, replace("a", regex, "!"));
    p.exec = exec;
    let count = 0;
    for (const sub of [
        () => { ++count; throw "thrown"; },
        () => ({toString() { ++count; throw "string"; }}),
        () => Symbol(),
        {toString() { ++count; regex.lastIndex = 4; return "$1"; }}
    ]) {
        try { print(replace("aa", regex, sub)); }
        catch (e) { print(e.name || e, count, regex.lastIndex); }
    }
    const re = /./gu;
    print(replace("a😃z", re, (m, i) => {
        if (i === 0) re.compile(/a/y);
        return m + i;
    }), re.lastIndex);
    const custom = Object.create(p, {
        [sym]: {get() { print("method"); return (s, x) => s + x; }}
    });
    print(replace("z", custom, "abc"));
    const own = /a/g;
    Object.defineProperty(own, sym, {get() { ++count; return method; }});
    print(replace("za", own, "!"), count);
    const fixed = Object.freeze(/x/g);
    try { print(replace("x", fixed, "X")); } catch (e) { print(e.name); }
    String.prototype.replace = (r, x) => "custom " + x;
    print(replace("az", regex, "ok"));
    String.prototype.replace = builtin;
    const proto = Object.create(p);
    Object.setPrototypeOf(regex, proto);
    proto[sym] = () => "inherited";
    print(replace("az", regex, ""));
    Object.setPrototypeOf(regex, p);
    Object.defineProperty(p, sym, {get() { print("late"); return method; }});
    print(replace("az", regex, "fin"));
})();
