// Overlapping views must read earlier writes in ordinary JavaScript order.
(function () {
    function copy(a, i, b, j, n) {
        while (n > 0) {
            a[i++] = b[j++];
            n--;
        }
        return [i, j, n];
    }
    function pairs(a, i, b, j, n) {
        do {
            a[i++] = b[j++];
            a[i++] = b[j++];
            n -= 2;
        } while (n > 1);
        return [i, j, n];
    }
    for (const T of [Uint8Array, Int8Array, Uint16Array, Int16Array, Uint32Array, Int32Array]) {
        const a = T.of(123, -7, 0, 45, 0, 1, 2, 3, 4);
        const b = new T(9);
        for (let k = 0; k < 100; k++) {
            pairs(b, 0, a, 0, 8);
            copy(b, 2, a, 1, 7);
        }
        print(T.name, pairs(a.subarray(2), 0, a, 0, 7).join(), a.join());
        print(copy(a, 0, a.subarray(2), 1, 5).join(), a.join());
        print(pairs(a, 0, a, 8, 4).join(), a.join());
    }
    const log = [];
    const input = {get 0() { log.push("read"); return 9; }, 1: 6};
    const dest = {set 0(v) { log.push(v); input[1] = 2; }};
    print(pairs(dest, 0, input, 0, 2).join(), log.join(), dest[1]);
    const x = new Uint8Array(5);
    print(copy(x, 1, Float32Array.of(1.5, 5, -7), 0, 2.25).join(), x.join());
    print(pairs(x, 2, x, 1, 0).join(), x.join());
    print(copy(x, 0, x, 0.5, 1).join(), x.join());
    function alias(a, i, n) {
        while (n > 0) {
            a[i++] = a[i++];
            --n;
        }
        return [i, a.join()];
    }
    for (let k = 0; k < 50; k++) alias(x, 0, 2);
    print(alias(Uint8Array.of(1, 2, 3, 4, 5), 0, 2).join());
}());
