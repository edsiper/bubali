"use strict";
// Interleave settled reactions, queued calls, thenables and resumed frames.
// Every branch must observe the same enqueue order after a collection.
const events = [];
function schedule(fn) { queueMicrotask(fn); }
function follow(p, fn) { return p.then(fn); }
function trace(x) { events.push(x); }
async function run() {
    const ready = Promise.resolve(10);
    let total = 0;
    for (let i = 0; i < 400; ++i) {
        schedule(() => { total += 1; });
        total += await follow(ready, n => n + i);
        total += await i;
    }
    print(total);
    let resolve;
    const pending = new Promise(r => { resolve = r; });
    const first = follow(pending, v => {
        trace("first" + v);
        return {get then() {
            trace("get");
            if (globalThis.gc) gc();
            return (yes, no) => {
                trace("adopt");
                yes("ok");
                no("too late");
                throw Error("also late");
            };
        }};
    });
    const second = follow(pending, () => {
        trace("second");
        return {get then() { trace("fail"); throw 43; }};
    });
    first.then(trace);
    second.catch(trace);
    schedule(() => trace("queued"));
    resolve(17);
    schedule(() => { trace("end"); schedule(() => trace("next")); });
    await 0;
    trace("resumed");
    await Promise.allSettled([first, second]);
    print(events.join(","));

    const cycle = follow(ready, () => cycle);
    try { await cycle; } catch (e) { print(e.name); }
    print(await follow(ready, 23));
    const reason = {id:9};
    try { await follow(Promise.reject(reason), null); } catch (e) { print(e === reason); }
    try { schedule({}); } catch (e) { print(e.name); }
    const original = queueMicrotask;
    globalThis.queueMicrotask = fn => { trace("changed"); fn(); };
    try { schedule(() => trace("now")); } finally { globalThis.queueMicrotask = original; }
    print(events.slice(-2).join(","));

    // A foreign handler and its thenable run in their own realm. The
    // child uses the constructor's realm.
    const realm = Realm.createAllowCrossRealmAccess();
    const foreign = Realm.eval(realm, `({
        Promise,
        make: n => ({get then() {
            if (globalThis.gc) gc();
            return yes => yes([n, Realm.current()]);
        }})
    })`);
    const p = follow(ready, foreign.make);
    const pair = await p;
    print(p instanceof Promise, pair[0], pair[1] === realm);
    const q = foreign.Promise.resolve(12).then(() => foreign.make(13));
    print(q instanceof foreign.Promise, (await q)[0]);

    // Even an already settled source must invoke a custom species
    // immediately and use the functions supplied by its constructor.
    const log = [];
    class Child {
        constructor(init) {
            log.push("child");
            init(x => log.push("yes" + x), x => log.push("no" + x));
        }
    }
    class Source extends Promise {
        static get [Symbol.species]() { log.push("species"); return Child; }
    }
    const src = Source.resolve(5);
    print(follow(src, x => x * 2) instanceof Child);
    follow(src, x => { throw x; });
    log.push("sync");
    await 0;
    print(log.join(","));
}
run().catch(e => print("unexpected", String(e)));
