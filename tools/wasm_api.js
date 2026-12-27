// Run the upstream Web Platform Tests shell harness. Older WebAssembly
// limits tests use three assertion names retired from the current harness.
if (typeof self === "undefined") globalThis.self = globalThis;
load(arguments[0]);
setup({explicit_done: true});
if (typeof assert_throws === "undefined")
  globalThis.assert_throws = (error, fn, message) =>
    assert_throws_js(error.constructor, fn, message);
if (typeof promise_rejects === "undefined")
  globalThis.promise_rejects = (t, error, promise, message) =>
    promise_rejects_js(t, error.constructor, promise, message);
if (typeof assertEquals === "undefined")
  globalThis.assertEquals = (expected, actual) => assert_equals(actual, expected);

add_completion_callback((tests, harness) => {
  let failed = 0;
  for (const testCase of tests) {
    if (testCase.status === 0) continue;
    ++failed;
    print("FAIL", testCase.name, testCase.message);
  }
  if (harness.status !== 0) print("HARNESS ERROR", harness.message);
  print("WPT", tests.length, failed, harness.status);
});
for (let i = 1; i < arguments.length; ++i) load(arguments[i]);
done();
