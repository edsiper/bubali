// Supplemental timing probe for the three calls in V8 Intl overrides/caching.js.
// Run in a fresh shell. Pass a starting index 0, 1 or 2 after -- .
(function (rotation) {
    "use strict";
    const collator = new Intl.Collator();
    const calls = [
        function defaultLocale(n) {
            let ok = 0;
            for (let i = 0; i < n; i++) ok += "a".localeCompare("c") < 0;
            return ok;
        },
        function explicitLocale(n) {
            let ok = 0;
            for (let i = 0; i < n; i++) ok += "a".localeCompare("c", "sr") < 0;
            return ok;
        },
        function existingCollator(n) {
            let ok = 0;
            for (let i = 0; i < n; i++) ok += collator.compare("a","c") < 0;
            return ok;
        }
    ];
    function measure(fn) {
        let count = 0;
        const start = performance.now();
        let ms;
        do {
            if (fn(1000) !== 1000) throw Error("Incorrect comparison");
            count += 1000;
            ms = performance.now() - start;
        } while (ms < 50);
        return [ms, count];
    }
    const samples = [[], [], []];
    for (let r = 0; r <= 5; r++) {
        for (let i = 0; i < 3; i++) {
            const which = (i + rotation + r) % 3;
            const sample = measure(calls[which]);
            if (r > 0) samples[which].push(sample);
        }
    }
    print(JSON.stringify(samples));
})(Number(arguments[0] || 0));
