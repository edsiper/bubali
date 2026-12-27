
function bundle(v) {
  let x = v;
  const add = n => x += n;
  function loop(n) {for(let i=0;i<n;i++) add(i); return x}
  function reset(n){return x=n}
  function copy(){const f=[]; for(let i=0;i<20;i++) f.push(()=>++i+x);return f;}
  return [loop, reset, copy];
}
const [a,b,c]=bundle(0);
print(a(800),b(4),a(60),c().map(f=>[f(),f()]).join('.'));
function tdz(mode) {
  function f() { return mode ? x : (x=1) }
  try {f();} catch(e){print(e.name)}
  let x=123;
  return f();
}
print(tdz(1),tdz(0));
function nested(n) {
  function outer(q) { return r=>n+q+r; }
  return outer(2);
}
let f=nested(5);print(f(7),f(12));
function direct(x){const a=()=>eval("x=x+3");return [a(),a(),x]}
print(direct(3));
function* g(x){
  const u=()=>++x;
  for(let i=0;i<2;i++)yield u();
  yield ++x;
}
print([...g(10)]);
async function aa(x){const read=()=>x; await 0; x+=read();print(read())}
aa(7);
