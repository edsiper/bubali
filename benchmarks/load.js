// Run each input once in a fresh process. The parent measures elapsed
// time from process launch through printing this signature and exit.
"use strict";
(function (work) {
    const answers = work.inputs.map(x => work.fn(x));
    if (!answers.every(Number.isSafeInteger)) throw new Error("Non-integer result");
    print(work.finish ? work.finish() : answers.join(":"));
})(libraryWorkload);
