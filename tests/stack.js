// Exercise CallSite lifetimes after return and after collection.
Error.prepareStackTrace = (_, frames) => frames;
let calls = 0;
const owner = {
    get unused() { throw Error("must not search by reading properties"); },
    build: function record() {
        const prefix = "🧭"; return new Error(prefix);
    }
};
const original = owner.build();
const mapped = ["x"].map(owner.build)[0];
const strict = function sealed() { "use strict"; const err = owner.build(); return err; };
const hidden = strict();
const generated = Function("return new Error('generated')")();
const anonymous = eval("new Error('test')\n//# sourceURL=inside.js");
const errors = [original, mapped, hidden, generated, anonymous];
if (typeof gc === "function") gc();
for (const err of errors) {
    const frames = err.stack;
    print(err.message, frames === err.stack);
    for (const s of frames) {
        print(String(s), s.getFunctionName(), s.getMethodName(), s.getTypeName(),
            s.getPosition(), s.getLineNumber(), s.getColumnNumber(),
            s.getEnclosingLineNumber(), s.getEnclosingColumnNumber(),
            s.getScriptNameOrSourceURL(), s.getFileName(), s.getEvalOrigin(), s.getScriptHash(),
            s.isToplevel(), s.isConstructor(), s.isEval(), s.isNative(),
            s.getFunction()?.name, typeof s.getThis());
    }
}
function omit(target) { Error.captureStackTrace(target, omit); }
let target = Object.create(null);
omit(target);
print(String(target.stack[0]), target.stack.length);

async function capture() { await 1; return new Error("delayed"); }
async function relay(kind) {
    if (kind === "chained") return await capture().then(x => (calls++, x));
    if (kind === "fork") {
        let task = capture();
        task.then(() => calls++);
        return await task;
    }
    const result = await Promise[kind]([capture()]);
    if (kind === "allSettled") return result[0].value;
    return kind === "all" ? result[0] : result;
}
async function run(kind) {
    const err = await relay(kind);
    if (typeof gc === "function") gc();
    for (const site of err.stack)
        print(kind, site.toString(), site.isAsync(), site.isPromiseAll(),
            site.getPromiseIndex(), site.getFunctionName(), site.getPosition());
}
(async () => {
    for (const key of ["all", "allSettled", "race", "any", "chained", "fork"]) await run(key);
    print("callbacks", calls);
})();
