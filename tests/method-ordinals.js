// A method cache can encounter more receiver paths than inlined bodies.
// Two prototype slots hold closures with the same code and different
// captures. A cache hit still has to restore the particular closure.
(function () {
    function offset(delta) {
        return function (s) { s.calls++; return this.x + delta; };
    }
    function scale(s) { s.calls++; return this.x * 3; }
    function mask(s) { s.calls++; return this.x ^ 37; }
    function scan(list, state) {
        let sum = 0;
        for (let i = 0; i < list.length; i++) sum += list[i].run(state);
        return sum;
    }
    function walk(node, state, n) {
        let sum = 0;
        while (n-- > 0) {
            sum += node.run(state);
            node = node.next;
        }
        return sum;
    }
    const paths = [{run: offset(7)}, {run: scale}, {run: mask}, {run: offset(90)}];
    const list = [], state = {calls: 0};
    for (let i = 0; i < 48; i++) {
        const node = Object.create(paths[i < 4 ? i : i % 5 === 0 ? (i % 4) : 2]);
        node.x = i + 1;
        node.next = null;
        list.push(node);
    }
    for (let i = 0; i < list.length; i++) list[i].next = list[(i + 1) % list.length];
    function check(n) {
        let sum = 0;
        for (let i = 0; i < n; i++) sum += scan(list, state);
        if (walk(list[0], state, n * list.length) !== sum) throw Error("bad dispatch");
        print(sum, state.calls);
    }
    check(300);
    paths[0].run = offset(13);
    Object.setPrototypeOf(list[18], paths[3]);
    check(50);
    Object.defineProperty(paths[1], "run", {
        get() { print("getter", state.calls); throw 17; }
    });
    try { scan(list, state); } catch (e) { print(e, state.calls); }
    try { walk(list[0], state, 48); } catch (e) { print(e, state.calls); }
})();
