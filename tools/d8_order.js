// Capture the public installation order separately from names, descriptors
// and implementation. Run with d8 --expose-gc --js-immutable-arraybuffer
// --harmony-shadow-realm tools/d8_order.js > src/d8_order.txt
(() => {
    function emit(path, target) {
        const keys = Reflect.ownKeys(target).map(k => {
            if (typeof k === "symbol") return "@" + k.description.slice(7);
            if (/\s/.test(k)) throw new Error("Unexpected whitespace in " + path);
            return k;
        });
        print([path, ...keys].join(" "));
    }
    emit("$", globalThis);
    for (const path of [
        "Array", "Array.prototype", "ArrayBuffer.prototype",
        "AsyncDisposableStack.prototype", "Atomics", "BigInt", "BigInt.prototype",
        "Boolean.prototype", "Date", "Date.prototype", "DisposableStack.prototype",
        "Error", "Intl", "Intl.DateTimeFormat.prototype", "Intl.Locale.prototype",
        "Intl.NumberFormat.prototype", "Map.prototype", "Math", "Number",
        "Number.prototype", "Object", "Object.prototype", "Promise", "Realm",
        "Reflect", "RegExp", "RegExp.prototype", "Set.prototype",
        "SharedArrayBuffer.prototype", "String.prototype", "Symbol", "Symbol.prototype",
        "Temporal", "Temporal.Duration.prototype", "Temporal.Instant",
        "Temporal.Instant.prototype", "Temporal.Now", "Temporal.PlainDate.prototype",
        "Temporal.PlainDateTime.prototype", "Temporal.PlainMonthDay.prototype",
        "Temporal.PlainTime.prototype", "Temporal.PlainYearMonth.prototype",
        "Temporal.ZonedDateTime.prototype", "WeakMap.prototype", "WeakSet.prototype",
        "Worker.prototype", "d8", "performance"
    ]) emit(path, path.split(".").reduce((o, k) => o[k], globalThis));
    const generator = Object.getPrototypeOf(function*(){});
    const asyncGenerator = Object.getPrototypeOf(async function*(){});
    emit("%iterator", Iterator.prototype);
    emit("%generator_function", generator);
    emit("%generator", generator.prototype);
    emit("%async_generator_function", asyncGenerator);
    emit("%async_generator", asyncGenerator.prototype);
    emit("%typed_array_constructor", Object.getPrototypeOf(Int8Array));
})();
