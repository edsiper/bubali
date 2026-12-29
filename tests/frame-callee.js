(function () {
    let keys = 0;
    function factory(value) {
        return function self(arg, expected = self) {
            const {[(++keys, "length")]: length = value} = arg;
            return [expected === self, self, length];
        };
    }
    const left = factory(41), right = factory(42);
    for (let i = 0; i < 500; ++i) {
        const f = i % 2 ? right : left;
        if (f("abc")[1] !== f) throw Error("wrong closure");
    }
    for (const input of [null, undefined, 1, true, "abcd", {length: 7}]) {
        try {
            const a = left(input);
            const b = right(input, left);
            print(a[0], a[1] === left, b[0], b[1] === right, a[2], b[2], keys);
        } catch (err) { print(err.name, keys); }
    }
    function empty({}) { return 1; }
    for (let i = 0; i < 500; i++) empty(i);
    try { empty(null); } catch (err) { print(err.name); }
})();
