// Restoring a queued continuation must not leak context to the next job.
const binding = d8.getExtrasBindingObject();
const readContext = binding.getContinuationPreservedEmbedderData;
const writeContext = binding.setContinuationPreservedEmbedderData;
function report(tag) { print(tag, readContext()?.key, readContext() === d8.getContinuationPreservedEmbedderDataViaAPIForTesting()); }
report("initial");
let pending = Promise.withResolvers();
writeContext({key:"pending"});
pending.promise.then(() => {
    report("first");
    writeContext({key:"nested"});
    queueMicrotask(() => report("nested"));
}).then(() => report("second"));
writeContext({key:"ready"});
Promise.resolve().then(() => report("ready"));
writeContext({key:"awaited"});
(async () => {
    await {then(resolve) { report("thenable"); resolve(1); }};
    report("resumed");
    writeContext({key:"next"});
    await 1;
    report("next");
})();
writeContext({key:"task"});
queueMicrotask(() => { report("task"); pending.resolve(); });
writeContext(undefined);
if (typeof gc === "function") gc();
report("reset");
