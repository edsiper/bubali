// Old objects in both realms can acquire fresh references between
// nursery collections. Repeated writes to one owner must keep the last.
(function () {
    const other = Realm.createAllowCrossRealmAccess();
    const make = Realm.eval(other, "(i) => ({i, data: [i], flag: null, next:null})");
    const local = i => ({i, data: [i], flag: null, next:null});
    const owners = Array.from({length: 1024}, (_,i) => (i & 1 ? make : local)(i));
    const weak = new WeakMap();
    function collect(minor) {
        if (typeof gc === "function") {
            if (minor) gc({type:"minor"});
            else gc();
        }
    }
    for (let round = 0; round < 20; ++round) {
        collect(round % 4 !== 0);
        const start = round % 7;
        for (let i = start; i < owners.length; i += 7) {
            const o = owners[i];
            for (let k = 0; k < 3; ++k) {
                o.next = (i & 1 ? local : make)(i + round * 1000 + k);
                o.data[0] = o.next;
                o.flag = () => o.next.i + k;
            }
            weak.set(o.next, {sum: o.i + o.next.i});
        }
        collect(true);
        collect(true);
        let a=0, b=0, c=0;
        for (const o of owners) {
            if (o.next === null) continue;
            if (o.next !== o.data[0]) throw Error("alias");
            a += o.flag();
            b += weak.get(o.next).sum;
            c += o.next.data[0];
        }
        print(round, a, b, c);
    }
})();
