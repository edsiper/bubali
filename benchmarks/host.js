// Some browser bundles use self to find the global object in a script.
if (typeof self === "undefined") globalThis.self = globalThis;

