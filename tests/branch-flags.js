// The comparison may feed control flow, a value, or both.
(function() {
    function compare(x, y) {
        let m = 0;
        if (x === y) m |= 1;
        if (x !== y) m |= 2;
        if (x == y) m |= 4;
        if (x != y) m |= 8;
        if (x < y) m |= 16;
        if (x <= y) m |= 32;
        if (x > y) m |= 64;
        if (x >= y) m |= 128;
        return m;
    }
    function select(x) {
        switch (x) {
        case -0: return "zero";
        case 1: return "one";
        case undefined: return "undefined";
        case true: return "true";
        case null: return "null";
        case "1": return "str";
        case 1n: return "big";
        default: return "other";
        }
    }
    function fixed(x) {
        let m = 0;
        if (x === 0) m |= 1;
        if (0 !== x) m |= 2;
        if (x === true) m |= 4;
        if (x !== false) m |= 8;
        if (x === null) m |= 16;
        if (x == null) m |= 32;
        if (x != null) m |= 64;
        if (x === undefined) m |= 128;
        return m;
    }
    function after(x) {
        if (x === 0) return "zero";
        return x + 1;
    }
    function value(x,y) {
        let saved;
        let a = x === y && 43;
        let b = x != y || 73;
        if (saved = (x <= y)) a = [a];
        return [a,b,saved,x === y ? "same":"other",x === y,x != y,(x === y && x !== 1) || x === 2].join();
    }
    let count = 0;
    for (let i = 0; i < 160; ++i) {
        compare(i,i+1);
        select(i);
        fixed(i);
        after(i);
        value(i,i);
    }
    let values = [0,-0,1,-1,NaN,Infinity,-Infinity,1.25,1e-324,5e-324,
                  1n,0n,NaN,undefined,null,true,false,"1",["1"].join(""),"10","2",{},
                  {valueOf(){++count; return 2;}}];
    for (const x of values) {
        for (const y of values) print(compare(x,y),value(x,y));
        let result;
        try { result = after(x); } catch (e) { result = e.name; }
        print(fixed(x),select(x),result);
    }
    print(count);
    let thrown = {valueOf(){ ++count; throw count; }};
    try { compare(1,thrown); } catch(e) { print(e); }
    print(compare("a","b"),fixed(thrown),select(thrown),count);
    function loops(a,b) {
        let result = "";
        for (;a < b;++a) result += a;
        while (b > 0) result += b--;
        do result += a--; while (a >= 0);
        return result;
    }
    for(let i=0;i<90;++i) loops(1,3);
    print(loops(-1,5),loops(0,NaN),loops(NaN,2));
})();
