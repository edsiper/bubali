// After a full collection the array is old. Apart from an array slot,
// only the node's own cycle keeps a reference to it. Check the graph
// after both aging and promotion. A full log must fall back to scanning
// the owner, and a move must leave the reference at the right index.
(function () {
    function full() { if (typeof gc === "function") gc(); }
    function minor() { if (typeof gc === "function") gc({type: "minor"}); }
    const size = 16384;
    const data = new Array(size).fill(0);

    function write(index, n) {
        const value = {id: n, child: [null, 2 * n]};
        value.child[0] = value;
        data[index] = value;
    }

    function read(index) {
        const v = data[index];
        if (v.child[0] !== v || v.child[1] !== 2 * v.id) throw Error("lost reference");
        return v.id;
    }

    full();
    for (const count of [1, 2, 129, 512, 769]) {
        for (let i = 0; i < count; i++) write((i * 701) % size, i);
        minor();
        let first = read(0);
        write(0, count);
        minor();
        minor();
        let sum = first;
        for (let i = 0; i < count; ++i) sum += read((i * 701) % size);
        print(count, sum);
        full();
    }

    full();
    for (let i = size; i < size * 2; ++i) write(i, i);
    for (let i = size - 1; i >= size / 2; --i) write(i, i);
    minor();
    write(size, -1);
    minor();
    minor();
    for (let i = size / 2; i < size * 2; ++i) {
        if (read(i) !== (i === size ? -1 : i)) throw Error("lost range");
    }
    print("grown", data.length);

    const slot = size / 2 + 1;
    function move(mode) {
        data.length = size;
        data.fill(0);
        full();
        write(slot, 21);
        switch (mode) {
            case "reverse": data.reverse(); return size - 1 - slot;
            case "shift": data.shift(); return slot - 1;
            case "unshift": data.unshift(null); return slot + 1;
            case "copy": data.copyWithin(3, slot, slot + 1); data[slot] = 0; return 3;
            case "splice": data.splice(slot - 3, 2); return slot - 2;
            case "descriptor":
                Object.defineProperty(data, slot, {enumerable: false});
                return slot;
        }
    }

    for (const mode of ["reverse", "shift", "unshift", "copy", "splice", "descriptor"]) {
        const index = move(mode);
        minor();
        minor();
        print(mode, read(index));
    }
    data.length = 11;
    minor();
    print(data.length);
})();
