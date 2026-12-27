"use strict";
function process(rows,change){
    let sum=0;
    for(const row of rows){
        row.visits+=change;
        if(row.flags[1])sum+=row.prices.current;
    }
    return sum;
}
function total(rows){
    let sum=0;
    for(let i=0;i<rows.length;i++){
        const row=rows[i];
        if(!row.flags[1])sum+=row.values[0].cost;
        else sum+=row.values[1].cost;
    }
    return sum;
}
function points(mat){
    let total=0;
    for(let i=0;i<mat.length;i++)total+=mat[i][0]+mat[i][1][0]+mat[i][1][1].z;
    return total;
}
function truth(rows){
    let count=0;
    for(let i=0;i<rows.length;i++)if(rows[i].enabled)count++;
    return count;
}
function observe(rows){
    let sum=0;
    for(const row of rows){
        const value=row.flags[1];
        if(value)sum+=value===1 ? 100 : 1;
    }
    return sum;
}
function mixed(rows){
    let count=0;
    for(let i=0;i<rows.length;i++){
        const value=rows[i].enabled;
        if(value)count++;
        count+=value==1?2:0;
    }
    return count;
}
function assign(rows){
    let tag=0;
    for(let i=0;i<rows.length;i++){
        tag=rows[i].enabled;
        if(tag)tag=tag;
    }
    return typeof tag+":"+tag;
}
function alias(rows){
    let sum=0;
    for(const row of rows){
        ++row.visits;
        sum+=row.child.visits;
    }
    return sum;
}
function enable(rows){
    let count=0;
    for(const row of rows){
        row.enabled=1;
        if(row.child.enabled)count++;
    }
    return count;
}
const entries=[true,false,1,0,NaN,undefined,null,-1,Infinity,-0];
const rows=Array.from({length:128},(_,i)=>({visits:0, flags:[false,entries[i%entries.length]],
    enabled:entries[i%entries.length], prices:{current:i},values:[{cost:i+1},{cost:-i}]}));
const matrix=rows.map((o,i)=>[i,[i-1,{z:i+1}]]);
for(let k=0;k<50;k++){
    print(process(rows,1),total(rows),points(matrix),truth(rows),observe(rows),mixed(rows),assign(rows));
}
for(const value of [true,false,1,0,null,undefined,"","0","$$",42n,Symbol("v"),{},NaN]){
    rows[31].enabled=rows[31].flags[1]=value;
    print(process(rows,2),total(rows),truth(rows),observe(rows),mixed(rows));
}
let seen=[];
Object.defineProperty(rows[43].flags,"1",{get(){
    seen.push([rows[42].visits,rows[43].visits,rows[44].visits]);
    return true;
}});
print(process(rows,3),seen.join(),rows[43].visits);
rows[56].flags=[];
rows[57].flags=[0,,0];
rows[58].flags=Object.setPrototypeOf([false, ,],{1:true});
rows[59].flags=new Proxy(rows[59].flags,{get(t,k){seen.push(k);return t[k];}});
rows[68].flags=[false,false];
Object.defineProperty(rows[68],"prices",{get(){throw Error("unused")}});
print(process(rows,4),seen.join());
Object.defineProperty(rows[78].prices,"current",{get(){throw Error(rows[78].visits)}});
rows[78].flags=[true,true];
try{process(rows,5)}catch(e){print(e.message)}
print(rows[77].visits,rows[78].visits,rows[79].visits,seen.join());
matrix[65][1].length=1;
try{points(matrix)}catch(e){print(e.name)}
const linked=Array.from({length:50},()=>({visits:0,enabled:0,child:null}));
for(const o of linked)o.child=o;
for(let k=0;k<30;k++)print(alias(linked),enable(linked));

