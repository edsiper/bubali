(function () {
    "use strict";
    const events = [];
    function Pair(value) { this.left = value; this.right = -value; }
    function Entry(ctx, label, cost) {
        this.label = label;
        this.cost = cost;
        this.valid = true;
        if (ctx.flags.expand) this.pair = new Pair(cost);
        if (ctx.flags.trace) this.trace = ctx.flags.trace;
        if (ctx.flags.history) this.history = [cost, 1];
    }
    function create(ctx, label, cost) { return new Entry(ctx, label, cost); }
    function verify(o, expected) {
        const got = Object.keys(o).join();
        if (got !== expected || !(o instanceof Entry)) throw Error(got);
    }
    const flags = {expand: false, trace: null, history: 0};
    const ctx = {flags};
    let sum = 0;
    for (let i=0; i<600; i++) {
        const o=create(ctx, i, i+1);
        verify(o, "label,cost,valid");
        sum += o.cost;
    }
    const other={flags:{expand:true,trace:"debug",history:1}};
    const test=create(other, "x", 8);
    verify(test, "label,cost,valid,pair,trace,history");
    print(sum,test.pair.left,test.pair.right,test.trace,test.history.join());
    Object.defineProperty(Entry.prototype,"cost",{
        configurable:true,
        set(x){ events.push("set"+x); this.saved=x; if (x===15) flags.expand=true; }
    });
    let seen=create(ctx,"value",15);
    verify(seen,"label,saved,valid,pair");
    if (seen.saved!==15 || seen.pair.left!==15) throw Error("bad delivery");
    Object.defineProperty(flags,"expand",{get(){events.push("expand"); return false;}});
    verify(create(ctx,"x",25),"label,saved,valid");
    delete Entry.prototype.cost;
    verify(create(ctx,"z",43),"label,cost,valid");
    const fromProxy={flags:new Proxy(flags, {get(o,k){events.push("proxy"+k);return o[k];}})};
    verify(create(fromProxy,"q",1),"label,cost,valid");
    let failed=false;
    try {create({get flags(){events.push("throw"); throw 99;}},"y",86);}
    catch(e){failed=e===99;}
    if (!failed) throw Error("missed throw");
    Object.defineProperty(Entry.prototype,"valid",{value:0,writable:false});
    try {create(ctx,2,4);throw Error("missing TypeError");} catch(e){if (!(e instanceof TypeError)) throw e;}
    print(events.join());
})();
