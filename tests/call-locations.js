// The call position is the left parenthesis for optional calls and for
// computed names. Caller information in CallSite must survive unwinding.
Error.prepareStackTrace = (error, frames) => frames.slice(0, 4).map(s =>
    [s.toString(), s.getFunctionName(), s.getMethodName(), s.getTypeName(),
     s.getLineNumber(), s.getColumnNumber(), s.isConstructor(), s.isToplevel()].join(":")
).join(" > ");
function fail() { throw new Error("expected"); }
function record(action) {
    try { action(); }
    catch (error) { print(error.stack); }
}
const item = { fail };
record(() => item.fail?. /* separate */ ());
record(() => item?.["fail"]?.());
record(() => fail?.());
record(() => item["fail"]());
record(() => item?.fail());
record(() => Array.from([1], fail));
record(() => Reflect.get({get n() { fail() }}, "n"));
record(() => Reflect.set({set n(v) { fail() }}, "n", 5));
record(() => Math.abs({ valueOf: fail }));
record(() => Number.parseInt({toString: fail}, 10));
for (const name of ["two words", "x-y", "foo", "Object", "π", "#f", "x.y"]) {
    const target = {[name](){ fail(); }};
    record(() => target[name]());
}
class Holder {
    #secret() { throw new Error(); }
    call() { this.#secret(); }
}
record(() => new Holder().call());
