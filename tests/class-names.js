"use strict";
// Class initializers see the inferred name before a static field replaces it.
// The property key must be converted once, even for instance initializers.
function observe(key) {
    let reads = 0, log = [];
    const converted = { [Symbol.toPrimitive]() { reads++; return key } };
    const obj = {
        [converted]: (class {
            static before = this.name;
            static { log.push(this.name) }
            static name = "custom";
            static after = this.name;
        })
    };
    class Fields {
        [converted] = class { static seen = this.name };
        static [converted] = class { static seen = this.name };
        #hidden = class { static seen = this.name };
        capture(){ return this.#hidden.seen }
    }
    const a = new Fields(), b = new Fields();
    const named = { [converted]: class Fixed { static seen = this.name } };
    return [reads, obj[key].before, obj[key].name, obj[key].after, log,
            Fields[key].seen, a[key].seen, b[key].seen, a.capture(),
            named[key].seen, a[key] === b[key]].join("|");
}
for (let i = 0; i < 100; ++i) {
    const key = ["z", "0", Symbol("key"), Symbol(), -42][i % 5];
    const row = observe(key);
    if (i < 5 || i >= 95) print(row);
}

