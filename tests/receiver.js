// The receiver remains stable across property conversion, method
// arguments, nested calls, direct eval and suspension.
(function() {
    let log=[];
    const key={toString(){log.push("key");return "value";}};
    class Parent {
        constructor(value){this.value=value;}
        get ref(){return this.value;}
        set ref(x){this.value=x;}
        record(x){return x+this.value;}
    }
    class Child extends Parent {
        constructor(n){
            let arrow=()=>this.value;
            for(const f of [arrow,()=>this[key],()=>this.value+=8,
                ()=>this.record(41),()=>eval("this.value")]){
                try {f();} catch(e){log.push(e.name);}
            }
            super(n);
            this.arrow=arrow;
        }
        work(i) {
            const undo=this.record;
            const next=this.record((this.record=()=>-100,this.value++));
            delete this.record;
            this[key]+=this.value;
            super.ref+=i;
            return [next,this.value,this.arrow(),(this.record)(i),this?.["value"],eval("this.value"),undo.call(this,i)].join();
        }
        *mutate(i){
            this[yield key]+=yield i;
            return this.value;
        }
    }
    let obj=new Child(27);
    for(let i=0;i<150;++i){
        obj.value=i;
        const v=obj.work(i);
        if(i%20===0)print(i,v,log.join());
        log.length=0;
    }
    const gen=obj.mutate(5);
    gen.next();
    const saved=obj.value;
    print(gen.next(key).value);
    obj.value=310;
    print(saved,gen.next(4).value,obj.value,log.join());
    function reader(){return this.answer;}
    const parent={answer:19}, list=[];
    for(let j=0;j<5;j++){
        let o=Object.create(parent);
        for(let k=0;k<j;k++)o["entry"+k]=k;
        list.push(o);
    }
    let n=0;
    for(let i=0;i<300;i++)n+=reader.call(list[i%5]);
    parent.answer=11;
    print(n,list.map(o=>reader.call(o)).join());
    Object.setPrototypeOf(list[1],{answer:5});
    Object.defineProperty(parent,"answer",{configurable:true,get(){return this.entry0===0?31:18;}});
    print(list.map(o=>reader.call(o)).join());
    list[0].x=38;
    delete parent.answer;
    print(list.map(o=>reader.call(o)).join());
})();
