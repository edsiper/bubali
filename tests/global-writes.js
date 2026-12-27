// Resolution precedes RHS evaluation. A reentrant call may refresh a
// shared read cache after redefining the property, before the outer store.
globalThis.changed = 0;
globalThis.other = 7;
globalThis.shadow = 9;
let shadow = 2;
let events = [];
function assign(n) {
    "use strict";
    changed = callback(n) + changed;
}
function sloppy(n) { changed = n }
function read(){return changed}
function untouched(n){other = n; shadow = n + 1}
function callback(n) {
    if (n >= 0) return n;
    if (n === -1) Object.defineProperty(globalThis,"changed",{writable:false});
    if (n === -2) Object.defineProperty(globalThis,"changed",{
        configurable:true,
        get(){events.push("get");return 44},
        set(v){events.push("set",v)}
    });
    if (n === -3) delete globalThis.changed;
    if (n === -4) {
        for (let i=0;i<500;++i) globalThis["more"+i] = i;
        globalThis.changed = 80;
    }
    return -n;
}
function show(n){
    events.length=0;
    try{assign(n)}catch(e){events.push(e.name)}
    try{events.push(read())}catch(e){events.push(e.name)}
    print(n,events.join());
}
for(let i=0;i<260;++i){sloppy(i);assign(1);untouched(i);read()}
show(-4);
show(-1);
sloppy(200);
print(read());
Object.defineProperty(globalThis,"changed",{writable:true});
for(let i=0;i<180;++i)assign(1);
show(-2);
show(-3);
sloppy(71);print(read());
function strictStore(n){"use strict";changed=n}
for(let i=0;i<160;++i)strictStore(i);
Object.defineProperty(globalThis,"changed",{get(){return 42}});
try{strictStore(100)}catch(e){print(e.name)}
print(read());
Object.defineProperty(globalThis,"changed",{writable:true,value:21});
for(let i=0;i<170;++i){untouched(i);strictStore(i)}
Object.freeze(globalThis);
untouched(313);
sloppy(33);
try{strictStore(44)}catch(e){print(e.name)}
print(read(),other,shadow,globalThis.shadow);

