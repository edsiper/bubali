// Direct eval can reuse compiled code while each invocation receives the
// current cells. Keep previous closures alive when a site changes source.
(function () {
    const saved = [];
    function make(outer, increment) {
        let value = outer;
        {
            let outer = value * 3;
            const read = () => value;
            const step = eval(increment
                ? "(x) => eval('value += outer + x')"
                : "(x) => (value -= outer - x)");
            value++;
            return [read, step];
        }
    }
    let sum = 0;
    for (let i = 0; i < 180; ++i) {
        const [read, step] = make(i, i % 7);
        sum += step(1) + read();
        saved.push([read, step, new Function("n", "return n + " + i)]);
    }
    for (const [read, step, add] of saved) sum += add(step(3)) + read();
    print(sum);

    // Cross the 64-binding accounting boundary and read both ends of
    // the capture range. A second invocation must own separate cells.
    const names = Array.from({length: 130}, (_, i) => "arg" + i);
    const many = Function(...names, "return eval('() => arg0++ + arg63 + arg64 + ++arg129')");
    const a = many(...names.map((_, i) => i));
    const b = many(...names.map((_, i) => -i));
    print(a(), b(), a(), b());

    const hidden = 41;
    const indirect = (0, eval)("(function(x) { return [typeof hidden, x + 2] })");
    print(eval("hidden + 1"), JSON.stringify(indirect(5)));
})();
