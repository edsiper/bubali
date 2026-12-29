// Revalidate global slots after a descriptor change, a deletion and a new binding.
function typeOfTarget() { return typeof cacheTarget; }
function numberTarget() { return typeof cacheTarget === "number"; }
function readTarget() { return cacheTarget; }
function late() { return typeof cacheTDZ; }

(function () {
    "use strict";
    const collect = typeof gc === "function" ? gc : () => {};
    let reads = 0, count = 0;
    function check(actual, expected) {
        if (!Object.is(actual, expected)) throw Error(String(actual));
        ++count;
    }
    for (let i = 0; i < 80; ++i) {
        check(typeOfTarget(), "undefined");
        try { late(); throw 0; } catch (e) { check(e instanceof ReferenceError, true); }
    }

    for (const value of [17, false, "text", null, 1n, Symbol("ok"), () => 42, undefined]) {
        globalThis.cacheTarget = value;
        for (let i = 0; i < 120; ++i) {
            check(typeOfTarget(), typeof value);
            check(numberTarget(), typeof value === "number");
            check(readTarget(), value);
        }
        Object.defineProperty(globalThis, "cacheTarget", {
            configurable: true,
            get() { ++reads; if (reads % 17 === 1) collect(); return "value"; }
        });
        check(typeOfTarget(), "string");
        check(numberTarget(), false);
        check(readTarget(), "value");
        delete globalThis.cacheTarget;
        check(typeOfTarget(), "undefined");
        check(numberTarget(), false);
        try { readTarget(); throw 0; } catch (e) { check(e instanceof ReferenceError, true); }
    }
    Object.defineProperty(globalThis, "cacheTarget", {
        configurable: true, get() { ++reads; throw 99; }
    });
    try { typeOfTarget(); throw 0; } catch (e) { check(e, 99); }
    delete globalThis.cacheTarget;
    check(reads, 25);
    print(count, reads);
}());
let cacheTDZ = 21;
for (let i = 0; i < 150; ++i) if (late() !== "number") throw Error("late");
cacheTDZ = "ready";
print(late());
