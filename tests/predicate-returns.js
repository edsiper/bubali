// Exercise the same comparison chains on ordinary records, captured cells,
// accessors, changing globals and non-numeric operands.
var gateMask = 0x80, gateState = 0;
(function () {
    "use strict";
    function flags() { return (this.bits & gateMask) !== 0 || this.state === gateState; }
    function clear(o) { return 0 == (o.bits & 0x80000000) && o.state <= 9; }
    function none(x,k) { return !(x & k); }
    function bit(x,k) { return !!(x & k); }
    function multiple(x,y) { return (x & 1) !== 0 || (y & 4) !== 0 || x <= y; }
    function bounded(x,lo,hi) { return x >= lo && x < hi; }
    function flipped(x,y) { return x !== y && x > -3 && y >= -1; }
    function normal(x,y) { return (x & 255) === 15 || (x & 0x80000000) === 0 && x >= y; }
    function edges(x,y) { return (x & y) === -0 ? y !== x : x === x; }
    function nested(x,y) { return x > y ? (x & y) != 0 : x <= 2 || y < 3; }
    function notBoolean(x,y) { return (x & 4) || (y & 1) === 0; }
    function factory(k) {
        return [x => (x & k) === 0 && x < 20, n => { k = n; }];
    }
    const a = factory(2), b = factory(8);
    const input = {bits: 4, state: 1, flags};
    const special = [-0, 0, -3, -2.75, 7.75, -1, 31, 256, 0x80000000, 0xffffffff,
        2**32 + 15, 2**53 - 1, 2**63, -(2**63), 2**64 + 8192, -(2**80 + 2**28), 2**100,
        Number.MIN_VALUE, Number.MAX_VALUE, NaN, Infinity, -Infinity];
    function run(o,x,y) {
        o.bits = x;
        o.state = y;
        print(o.flags(),clear(o),none(x,y),bit(x,y),multiple(x,y),bounded(x,-5,y),
              flipped(x,y),normal(x,y),edges(x,y),nested(x,y),notBoolean(x,y),a[0](x),b[0](x));
    }
    for (let i=0; i<700; ++i) run(input,i-350,(i*13)%40);
    for (let i=0; i<special.length; ++i) {
        gateMask = special[(i+5)%special.length];
        gateState = special[i];
        a[1](special[i]);
        for (const y of special) run(input,special[i],y);
    }
    gateMask = 4;
    gateState = 7;
    const events = [];
    function check(o) {
        try { print(flags.call(o),events.join()); } catch (e) { print(e.name,events.join()); }
        events.length = 0;
    }
    Object.defineProperty(input,"state",{
        configurable:true,
        get(){events.push("state");return 7;}
    });
    for (const v of [4,0,undefined,null,Infinity,NaN,-1,"8","4",true,{},Symbol(),0n]) {
        input.bits = v;
        check(input);
    }
    input.bits = {valueOf(){events.push("bits");gateMask=1;return 4;}};
    check(input);
    check(input);
    input.bits = 0;
    check(new Proxy(input,{get(t,k){events.push(k);return Reflect.get(t,k);}}));
    Object.defineProperty(input,"state",{get(){events.push("throw");throw RangeError();}});
    input.bits = 1;
    check(input);
    input.bits = 2;
    check(input);
})();
