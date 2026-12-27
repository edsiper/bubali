// Accessing a declared but uninitialized binding must report the identifier
// seen by this code, including escaped names and assignments through closures.
function observe(f) {
    try { f(); print("missing exception"); }
    catch (error) { print(error.name, error.message); }
}
observe(() => globalBefore);
observe(() => { globalBefore = 1; });
let globalBefore;
(function () {
    function read(x) {
        switch (x) {
            case 0: let rank = 19; return rank;
            case 1: return rank;
            case 2: return typeof rank;
            case 3: rank = 2;
        }
    }
    for (let i=0; i<50; ++i) read(0);
    for (const k of [1,2,3]) observe(() => read(k));
    observe(() => {let x=x});
    observe(() => {let a=1; { const a=a }});
    observe(() => {function inner(){ return later } inner(); let later=3});
    observe(() => {function inner(){ later=4 } inner(); let later=3});
    observe(() => {let x; function f(a=b,b=3){return a} f()});
    observe(() => {let {q=r, r}={}});
    observe(() => {let 変数=変数});
    observe(() => {const \u00e9=\u00e9});
    observe(() => {const \u{10437}=\u{10437}});
    observe(() => {eval("let viaEval = () => key; viaEval(); let key;")});
    observe(Function("const dynamic=dynamic;"));
    observe(() => {class Child extends Object {constructor(){ this.x=1; super() }} new Child()});
    observe(() => {class Child extends Object {constructor(){}} new Child()});
    observe(() => {class Child extends Object {constructor(){super();super()}} new Child()});
    observe(() => {class Child extends Object {constructor(){super.x; super()}} new Child()});
    observe(() => {class Child extends Object {constructor(){(()=>this)(); super()}} new Child()});
    observe(() => {let g=(function*(){yield inside;let inside=4})();g.next()});
})();

(function () {
    class Parentless extends null {}
    class Explicit extends null {constructor(){super()}}
    class Invalid extends null {constructor(){return 1}}
    Object.defineProperty(Explicit,"name",{get(){throw new Error("unexpected getter")}});
    for (const C of [Parentless, Explicit, Invalid]) observe(() => new C());
    for (const parent of [null, Object.create(null), [], {}, function* g(){}, {get toString(){print("should not run")}},
                          new Proxy({}, {get(){print("should not run")}})]) {
        class Derived extends Object { constructor(){ super() } }
        Object.setPrototypeOf(Derived, parent);
        observe(() => new Derived());
    }
    for (const invalid of [1, true, undefined, Symbol("bad"), 3n, {}, [], /x/, Math.sin]) {
        observe(() => class extends invalid {});
    }
})();
