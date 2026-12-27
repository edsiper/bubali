// The compat-table project stores tests as functions and commented JS
// bodies. Read them directly from an external checkout. No web page or
// Node.js module system is required in either shell.
(function (args) {
    "use strict";
    if (!args.length) throw Error("Expected the path to compat-table");
    const root=args[0];
    const common=JSON.parse(read(root+"/data-common.json"));
    function data(name) {
        const exports={};
        Function("exports","require",read(root+"/"+name+".js"))(exports, request=>{
            if(request!=="./data-common")throw Error("Unknown dependency "+request);
            return common;
        });
        return exports;
    }
    globalThis.global=globalThis;
    (0,eval)(data("test-utils/testHelpers").createIterableHelper);

    // Some jsshells ignore both the delay and trailing arguments of a
    // timer. Supply the same ordering and arguments on both shells. Each
    // callback runs on a separate host tick, with a microtask checkpoint.
    const hostTimer=globalThis.setTimeout;
    const queue=[];
    const native=args.includes("--native-timers");
    let clock=0, outstanding=0;
    globalThis.setTimeout=function(callback,delay,...values){
        if(native){
            outstanding++;
            return hostTimer((...actual)=>{
                outstanding--;
                callback(...actual);
                if(!outstanding)hostTimer(pump,0);
            },delay,...values);
        }
        queue.push({at:clock+delay,run:()=>callback(...values)});
    };
    const results=[];
    function run(section,parent,item){
        const name=parent?parent+" > "+item.name:item.name;
        if(item.subtests)for(const test of item.subtests)run(section,name,test);
        if(!item.exec)return;
        const row={section,name,ok:false,error:""};
        results.push(row);
        const body=item.exec.toString().match(/[^]*\/\*([^]*)\*\/\}$/);
        const pass=()=>{row.ok=true};
        try{
            let value;
            if(!body)value=(0,item.exec)();
            else{
                // The upstream table removes the indentation of the first
                // line, including inside multiline template literal tests.
                let source=body[1].replace(/\r/g,"");
                const padding=/(?:^|\n)([ \t]+)[^\n]+/.exec(source);
                if(padding)source=source.replace(new RegExp("\n"+padding[1],"g"),"\n");
                try{ value=Function("asyncTestPassed",source)(pass) }
                catch(_){ value=Function("asyncTestPassed","'use strict';"+source)(pass) }
            }
            if(value)pass();
        }catch(e){row.error=String(e)}
    }
    const sections=args.slice(1).filter(s=>!s.startsWith("--"));
    if(!sections.length)sections.push("es5","es6","es2016plus","esintl");
    for(const section of sections){
        for(const test of data("data-"+section).tests)run(section,"",test);
    }
    let finished=false;
    function pump(){
        if(finished||outstanding)return;
        if(queue.length){
            queue.sort((a,b)=>a.at-b.at);
            const next=queue.shift();
            clock=next.at;
            next.run();
            return hostTimer(pump,0);
        }
        finished=true;
        globalThis.setTimeout=hostTimer;
        let failed=0;
        for(const section of sections){
            const rows=results.filter(t=>t.section===section);
            if(!rows.length)throw Error("No tests in "+section);
            const missing=rows.filter(t=>!t.ok);
            failed+=missing.length;
            for(const row of missing)print("FAIL",section,row.name,row.error);
            print(section,rows.length-missing.length,"/",rows.length);
        }
        print("compat-table",results.length-failed,"/",results.length);
        if(failed)throw Error(failed+" compatibility checks failed");
    }
    hostTimer(pump,0);
})(arguments);
