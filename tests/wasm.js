// The corresponding text modules live beside each binary in testdata.
const W = WebAssembly;
const bytes = readbuffer("src/wasm/testdata/simple.wasm");
const module = new W.Module(bytes);
print(W.validate(bytes), W.validate(bytes.slice(1)));
print(JSON.stringify(W.Module.exports(module)), JSON.stringify(W.Module.imports(module)));
let calls = 0;
const imports = {foo: {report(x) { calls += x | 0; }}};
const {add, count, mem} = new W.Instance(module, imports).exports;
const b = mem.buffer, a = new Uint32Array(b);
for (let i = 0; i < 1000; ++i) {
    const res = add(2 ** i, i * 17.1);
    if (a[0] !== (res >>> 0)) throw Error("bad store");
}
print(count.value, calls, a[0], mem.grow(2), b.byteLength, a.length);
print(mem.buffer.byteLength, new Int32Array(mem.buffer)[0]);
for (const f of [
    () => new W.Module(bytes.slice(1)),
    () => new W.Instance(module, {}),
    () => new W.Instance(module, {foo: {}}),
    () => b.transfer(),
    () => mem.grow(3),
]) {
    try { f(); print("missing error"); } catch (e) { print(e.name); }
}
const table = new W.Table({initial: 1, maximum: 10, element: "anyfunc"});
table.set(0, add);
print(table.grow(2, add), table.length, table.get(1) === add, table.get(2)(-3, 45));
const tag = new W.Tag({parameters: ["i32", "i64", "externref"]});
const ex = new W.Exception(tag, [-3, 14n, module]);
print(ex.is(tag), ex.getArg(tag, 0), ex.getArg(tag, 1), ex.getArg(tag, 2) === module);

async function run() {
    const {instance} = await W.instantiate(bytes, imports);
    print(instance.exports.add(19, 23));
    const mod = await W.compile(readbuffer("src/wasm/testdata/suspend.wasm"));
    let next, sequence = 0;
    const f = (await W.instantiate(mod, {env: {
        next: new W.Suspending(x => next(x)),
        create: () => ({id: sequence++}),
        pair: new W.Suspending(async () => [31, 81n]),
        js: W.JSTag,
    }})).exports;
    const sum = W.promising(f.sum);
    print(typeof sum, sum.length, sum.name);
    next = x => x + 1;
    print(await sum(20));
    next = async x => x + 1;
    for (const name of ["sum", "host", "tail"]) {
        try { f[name](17); } catch (err) { print(name, err.name); }
        print(name, await W.promising(f[name])(17));
    }
    let [p, q, r, s, t] = await W.promising(f.mixed)(14);
    print(p.id, q, r.id, s, t);
    next = async () => { throw "oops"; };
    try { await sum(7); } catch (err) { print("reject", err); }
    print("catch", await W.promising(f.catch)());
    next = x => new Promise(resolve => { Promise.resolve().then(() => resolve(x)); });
    print(await Promise.all([sum(13), sum(14), sum(15)]));
}
run().then(() => print("done"));

function exportsOf(file, host) {
    const bytes = readbuffer("src/wasm/testdata/" + file + ".wasm");
    return new W.Instance(new W.Module(bytes), host).exports;
}
const helpers = exportsOf("inline");
print(helpers.swap(-3n, 4n), helpers.wide(-1n, 2));
for (const i of [1, 2, 3, 10000, 10001, 10002]) {
    print(helpers.loop(i), helpers.rotate(i, 11, 22, 33));
}
const vectors = exportsOf("vector");
print(vectors.mix(10000), vectors.read(65520));
for (const address of [65521, -1]) {
    try { vectors.read(address); } catch (e) { print(e.name); }
}
let id = 0;
const live = exportsOf("live", {env: {create: () => ({id: ++id})}});
const [first, second, bits, third, fourth, fifth] = live.keep(24000);
print(first.id, second.id, BigInt.asUintN(64, bits).toString(16), third.id, fourth.id, fifth.id);

