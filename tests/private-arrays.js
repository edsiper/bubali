// An inlined work list may be private on a successful return. A replaced
// method can still retain both objects during a bailout.
(function () {
    function Stack() { this.items = new Array(); }
    Stack.prototype.add = function (item) { this.items.push(item); };
    Stack.prototype.get = function () { return this.items.pop(); };
    Stack.prototype.more = function () { return this.items.length; };

    function total(n, a, b) {
        const work = new Stack();
        work.add(a);
        work.add(b);
        let result = 0;
        while (work.more()) result += work.get().value * n;
        return result;
    }
    const a = {value: 5}, b = {value: 17};
    function round(n) {
        let sum = 0;
        for (let i = 0; i < n; i++) sum += total(i % 5, a, b);
        return sum;
    }
    print(round(600));
    if (typeof gc === "function") gc();
    let queue;
    const saved = Stack.prototype.get;
    Stack.prototype.get = function () {
        if (!queue) queue = this;
        return this.items.pop();
    };
    print(round(1));
    Stack.prototype.get = saved;
    queue.items.push({value: 41});
    print(round(700), queue.items.length, queue.items[0].value);

    // Publishing an empty backing array through a merge still exposes
    // its identity. Check every pair, including nonconsecutive returns.
    function alternate(flag) {
        const work = new Stack();
        work.add(a);
        const backing = flag ? work.items : null;
        while (work.more()) work.get();
        return backing;
    }
    const all = new Set();
    for (let i = 0; i < 600; i++) all.add(alternate(i % 3));
    print(all.size);

    // A constructor guard must also notice inherited setters.
    const escaped = [];
    Object.defineProperty(Stack.prototype, "items", {
        set(v) {
            escaped.push(this, v);
            Object.defineProperty(this, "items", {value: v, configurable: true});
        }
    });
    print(round(80), escaped.length, new Set(escaped).size);
})();
