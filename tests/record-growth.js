// Exercise both sides of a record's storage boundary. Every assignment to
// an existing receiver must keep the previous fields and their identities.
"use strict";
(function () {
    function Seven(a) {
        this.a = a;
        this.b = a + 1;
        this.c = a + 2;
        this.d = a + 3;
        this.e = a + 4;
        this.f = a + 5;
        this.g = a + 6;
    }
    function append(o, child) {
        o.h = child;
        o.i = o.a - o.g;
        return o.h;
    }
    function read(o) {
        return o.b + o.c + o.d + o.e + o.f + o.g + o.h.value + o.i;
    }
    const saved = [];
    for (let a = 0; a < 1200; a++) {
        const row = new Seven(a);
        switch (a % 6) {
            case 0: saved.push(row); break;
            case 1: saved.push({...row}); break;
            case 2: saved.push(Object.assign({}, row)); break;
            case 3: saved.push(JSON.parse(JSON.stringify(row))); break;
            case 4: saved.push({a, b:a+1, c:a+2, d:a+3, e:a+4, f:a+5, g:a+6}); break;
            case 5: saved.push(Reflect.construct(Seven, [a])); break;
        }
    }
    if (typeof gc === "function") gc();
    for (let j = 0; j < saved.length; j++) {
        const child = {owner: saved[j], value: j};
        if (append(saved[j], child) !== child) throw Error("write");
    }
    if (typeof gc === "function") gc({type: "minor"});
    let hash = 0;
    for (let j = 0; j < saved.length; j++) {
        const p = saved[j];
        if (p.h.owner !== p || read(p) !== 7*j+15 ||
            Object.keys(p).join("") !== "abcdefghi") throw Error("growth");
        hash = (Math.imul(hash, 33) + read(p)) | 0;
    }
    let calls = 0;
    const late = new Seven(5);
    Object.defineProperty(Seven.prototype, "h", {
        set(v) {
            calls++;
            this.j = v;
            if (typeof gc === "function") gc();
        },
        get() { return this.j; }
    });
    const marker = {};
    if (append(late, marker) !== marker || calls !== 1 ||
        Object.hasOwn(late, "h") || late.i !== -6) throw Error("setter");
    if (typeof gc === "function") gc();
    if (saved[0].h.owner !== saved[0]) throw Error("retention");
    print(hash, calls, Object.keys(late).join(""));
})();
