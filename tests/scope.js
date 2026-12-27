// Exercise the indexed scope across the small-scope threshold, including
// unwinding and restoring bindings while compiling a finally block.
for (const n of [1, 27, 31, 32, 33, 97, 2000]) {
  const names = Array.from({length: n}, (_, i) => "v" + i)
  const decl = names.map((v, i) => "let " + v + "=" + i + ";").join("")
  const last = names[n - 1]
  const test = Function("obj", decl + `
    const readers = [() => v0];
    with (obj) {
      readers.push(() => v0);
      {
        let v0 = 3;
        readers.push(function nested() { return () => v0 }());
      }
      readers.push(() => v0);
      with ({v0:9}) { readers.push(() => v0) }
    }
    const saved = [];
    for (let i = 0; i < 3; i++) {
      let v0 = 10 + i;
      try {
        let v0 = i * 2;
        saved.push(() => v0);
        if (i < 2) continue;
        break;
      } finally { let y = v0; saved.push(() => y) }
    }
    try { throw {v0:79} } catch ({v0}) { readers.push(() => v0) }
    readers.push(() => v0, () => ${last});
    return readers.concat(saved).map(fn => fn()).join()
  `)
  for (const obj of [{v0:4}, {}]) print(n, test(obj))
  for (const src of [decl + "var v0;", decl + "const " + last + "=1;", decl + "{let v0;var v0}"]) {
    try { Function(src); throw new Error('expected duplicate binding') }
    catch (e) { if (!(e instanceof SyntaxError)) throw e }
  }
  print(Function(decl + "eval('var fromEval=15');return () => fromEval + " + last)()())
}

