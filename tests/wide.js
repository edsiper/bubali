// Shape storage, dense slot displacements, layout changes and exits near
// the indexed-layout threshold and the transition to a dictionary.
function makeLiteral(n) {
  const keys = Array.from({ length:n }, (_, i) => "p"+i+": x+"+i);
  return Function("x", "return {"+keys.join(",")+"}");
}
function put(o, v) {
  o.p0 = v;
  o.p23 += v + o.p0;
  o.p33 = o.p23 + 11;
  o.p65 = o.p33 + 1;
  o.p127 = o.p65 + 2;
  return [o.p0, o.p23, o.p33, o.p65, o.p127];
}
function exercise(n) {
  const fn = makeLiteral(n);
  const records = Array.from({length: 4}, (_,i) => fn(i));
  let total=0;
  for(let i=0;i<180;i++){
    const record=records[i%4];
    if(i===87)delete records[0].p23;
    if(i===90)records[0].p23=40;
    if(i===119)Object.defineProperty(records[2],"p65",{
      get() { return this.delta+1; }, set(v) { this.delta=v*3; }
    });
    total += put(record,i).reduce((x,y)=>x+(y||0),0);
  }
  let sum=0, order=0;
  for(const item of records) {
    const copy=JSON.parse(JSON.stringify(item));
    for(const key in copy){
      order=(order*31+key.charCodeAt(0)+(Number(key.substring(1))||0))|0;
      sum+=copy[key]||0;
    }
  }
  print(n,total,sum,order,records.map(r=>Object.keys(r).slice(-4).join(":")).join("/"));
}
for(const n of [23,24,25,31,32,33,34,35,63,64,65,66,100,127,128,129,130])exercise(n);

