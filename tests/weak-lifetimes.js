// Every target has a strong owner throughout observation. No particular
// garbage collection or finalizer scheduling is required for this test.
(async function () {
    "use strict";
    const held = [], cleaned = [];
    const registry = new FinalizationRegistry(v => cleaned.push(v));
    const references = [], tokens = [{}, Symbol("token"), Object.create(null)];
    const weak = new WeakMap();
    async function* visit(step) {
        for (let i = 0; i < held.length; i += step) {
            const target = references[i].deref();
            await i;
            yield [target === held[i], weak.get(target).i, references[i].deref() === target];
        }
    }
    function add(i) {
        const value = i % 3 === 0 ? Symbol("local") : { i };
        held.push(value);
        references.push(new WeakRef(value));
        registry.register(value, { i }, tokens[i % tokens.length]);
        weak.set(value, { i });
    }
    for (let round = 0; round < 8; ++round) {
        for (let j = 0; j < 96; ++j) add(held.length);
        const token = tokens[round % tokens.length];
        const before = registry.unregister(token), after = registry.unregister(token);
        const it = visit(19);
        let n = 0, sum = 0;
        while (true) {
            const [a, b] = await Promise.all([it.next(), it.next()]);
            for (const result of [a,b]) {
                if (result.done) continue;
                const [ok, index, same] = result.value;
                if (!ok || !same || index !== 19*n) throw Error("lost live reference");
                ++n;
                sum += index;
            }
            if (b.done) break;
        }
        print(round, held.length, before, after, n, sum, cleaned.length);
    }
    for (const invalid of [0, null, undefined, Symbol.for("registered"), "primitive", 1n]) {
        for (const check of [
            () => new WeakRef(invalid),
            () => registry.unregister(invalid),
            () => registry.register(invalid, null),
            () => registry.register(held[0], 1, invalid)
        ]) {
            try { check(); print("accepted"); }
            catch(e) { print(e.name); }
        }
    }
    for (const token of tokens) print(registry.unregister(token), registry.unregister(token));
    print(held.every((x, i) => x === references[i].deref()), cleaned.length);
})().catch(e => { print("failed", e.name, e.message); throw e; });
