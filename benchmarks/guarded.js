// Independent probes for property access, allocation and mutable bindings.
// Run with benchmarks/measure.js -- zig NAME 180 90 5 in each shell.
"use strict";
let guardedOffset = 13;
function guardedAdd(x) { return x + guardedOffset; }
(function (name) {
    function Box(x) { this.value = x; }
    function read(o) { return o.value; }
    function write(o, x) { o.value = x; }
    const numeric = Array.from({length: 64}, (_, i) => new Box(i));
    const left = {code: 7}, right = {code: 11};
    function Ref(x) { this.value = x; }
    const reference = new Ref(left);
    const escaped = new Array(128);
    const data = [new Uint32Array(5), new Uint32Array(7)];
    const keys = Array.from({length: 64}, (_, i) => "name_" + i);
    const record = Object.create(null);
    const dictionary = Object.create(null);
    const labels = ["width","height","rate","angle","weight","size","x","y"];
    const row = {width:5,height:7,rate:11,angle:9,weight:3,size:4,x:1,y:2};
    const pick = k => o => o == null ? undefined : o[k];
    const columns = labels.map(pick);
    const readings = new Uint32Array(128);
    for (let i=0; i<readings.length; ++i) readings[i] = i * 7321;
    const target = {value:0};
    let visible = 0x12, highlighted = 3;
    const cell = {flags:0, matches() { return (this.flags & visible) !== 0 || this.flags === highlighted; }};
    function bounded(x,lo,hi) { return x >= lo && x < hi; }
    function transfer(i) { target.value = readings[i]; }
    // A non-configurable property rules out Bubali's compact layout.
    Object.defineProperty(dictionary, "marker", {value: "dictionary"});
    for (let i = 0; i < keys.length; i++) record[keys[i]] = dictionary[keys[i]] = i;
    function metadata(view) { return view.byteLength + view.length; }
    const operands = Array.from({length:64}, (_, i) => ((i - 33) * 7) | 1);
    const timesThree = Math.imul.bind(null, 3);
    const multiply = Math.imul;
    function viaApply() { return multiply.apply(null, arguments); }
    function viaSpread() { return multiply(...arguments); }
    class Stack {
        constructor() { this.values = []; }
        add(x) { this.values.push(x); }
        remove() { return this.values.pop(); }
    }
    const stacks = [new Stack(), new Stack()];
    const units = ["Zig / JS: ".repeat(128), "Cafe\u0301 € 🗻".repeat(128)];
    const samples = new Int16Array(2048);
    for (let i=0; i<samples.length; ++i) samples[i] = 113 * i - 65535;
    const groups = [operands.slice(0, 5), operands.slice(8, 14)];
    const fractions = Array.from({length:256}, (_,i) => (i - 128) * 1.25);
    const integers = new Uint32Array(1024);
    for (let i=0; i<integers.length; ++i) integers[i] = Math.imul(i, 2347823587);
    const floats = new Float64Array(fractions);
    const numbers = new Set(fractions);
    const fixedRecord = {x:1,y:2,z:3,w:4,a:11,b:12,c:13,d:14};
    Object.defineProperty(fixedRecord,"z",{writable:false,configurable:false});
    const programs = {
        "record-spread"(seed) {
            let total=seed;
            for(let i=0;i<96;i++) { row.x=seed+i; const copy={...row}; total+=copy.x+copy.y; }
            return total;
        },
        "record-assign"(seed) {
            let total=seed;
            for(let i=0;i<96;i++) { row.x=seed+i; const copy=Object.assign({},row); total+=copy.x+copy.y; }
            return total;
        },
        "record-attrs"(seed) {
            let total=seed;
            for(let i=0;i<96;i++) { fixedRecord.x=seed+i; const copy={...fixedRecord}; total+=copy.x+copy.z; }
            return total;
        },
        "record-freeze"(seed) {
            let total=seed;
            for(let i=0;i<96;i++) {
                const x=Object.freeze({x:seed+i,y:2,z:3,w:4,a:11,b:12,c:13,d:14});
                total+=x.x+x.d;
            }
            return total;
        },
        "sum-array"(seed) { fractions[0] = seed; return Math.sumPrecise(fractions); },
        "sum-integers"(seed) { integers[0] = seed; return Math.sumPrecise(integers); },
        "sum-floats"(seed) { floats[0] = seed; return Math.sumPrecise(floats); },
        "sum-set"(seed) { return seed + Math.sumPrecise(numbers); },
        "array-moves"(seed) {
            const a = operands.slice();
            let sum = seed;
            for (let i = 0; i < 96; ++i) {
                a.unshift(seed + i);
                a.copyWithin(2, 0, 7);
                sum += a.shift() * (i + 1);
                sum += a.splice(i & 15, 1, seed - i)[0];
            }
            return sum + a[3];
        },
        "iterators"(seed) {
            let sum = 0;
            for (let i = 0; i < 96; ++i) {
                for (const value of groups[(i + seed) & 1]) sum += value * (i + 1);
            }
            return sum;
        },
        "array-copy"(seed) {
            let sum = 0;
            for (let i = 0; i < 64; ++i) {
                const a = groups[(i + seed) & 1];
                const copy = a.slice(i & 3).concat(a);
                sum += copy[i % copy.length] * (i + 1);
            }
            return sum;
        },
        "view-copy"(seed) {
            let sum = 0;
            for (let i = 0; i < 64; ++i) {
                const copy = samples.slice(i + seed, i + seed + 8);
                sum += copy[i & 7] * (i + 1);
            }
            return sum;
        },
        "text-fold"(seed) {
            const input = units[seed & 1];
            let result = 17;
            for (let i=0; i<input.length; ++i)
                result = (Math.imul(result, 67) + input.charCodeAt(i)) | 0;
            return result;
        },
        "word-fold"(seed) {
            const input = samples;
            let result = seed;
            for (let i=0; i<input.length; ++i)
                result = Math.imul(result ^ input[i], -13);
            return result;
        },
        "array-wrapper"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const stack = stacks[(i + seed) & 1];
                stack.add(i + seed);
                sum += stack.remove() * (i + 1);
            }
            return sum;
        },
        "math-map"(seed) {
            let sum = 0;
            for (let i = 0; i < 32; i++) {
                operands[i] = i - seed;
                const out = operands.map(Math.abs);
                sum += out[i] + out[32 + ((i ^ seed) & 31)];
            }
            return sum;
        },
        "math-reduce"(seed) {
            let sum = 0;
            for (let i = 0; i < 32; i++) sum += operands.reduce(multiply, i + seed);
            return sum;
        },
        "math-call"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) sum += timesThree(i) + multiply.call(null, i + 1, seed);
            return sum;
        },
        "math-forward"(seed) {
            let sum = 0;
            for (let i = 0; i < 256; i++) sum += viaApply(i, seed + 1) + viaSpread(i + seed, 3);
            return sum;
        },
        "field-read"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) sum += read(numeric[(seed + i * 3) & 63]) * (i + 1);
            return sum;
        },
        "field-write"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const o = numeric[i & 63];
                write(o, i ^ seed);
                sum += o.value * (i + 1);
            }
            return sum;
        },
        "ref-write"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                write(reference, (seed + i) & 1 ? left : right);
                sum += reference.value.code * (i + 1);
            }
            return sum;
        },
        construct(seed) {
            for (let i = 0; i < escaped.length; i++) escaped[i] = new Box(i + seed);
            let sum = 0;
            for (let i = escaped.length - 1; i >= 0; i--) sum += escaped[i].value;
            return sum;
        },
        "typed-getters"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) sum += metadata(data[(i + seed) & 1]) * (i + 1);
            return sum;
        },
        gaps(seed) {
            const a = [];
            for (let i = 0; i < 128; i++) a[5 * i + seed] = i;
            let sum = a.length;
            for (let i = 0; i < 128; i++) sum += a[5 * i + seed];
            return sum;
        },
        "predicates"(seed) {
            let hits = 0;
            highlighted = seed & 7;
            visible = (seed & 16) | 2;
            for (let i = 0; i < 1024; ++i) {
                cell.flags = (i + seed) & 31;
                if (cell.matches()) hits++;
                if (bounded(cell.flags,7,23)) hits++;
            }
            return hits;
        },
        keyed(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const key = keys[i & 63];
                record[key] = i ^ seed;
                sum += record[key] * (i + 1);
            }
            return sum;
        },
        "literal-keys"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const k = labels[i & 7];
                row[k] = i ^ seed;
                sum += row[k] * (i + 1);
            }
            return sum;
        },
        "column-read"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const fn = columns[(i + seed) & 7];
                sum += fn(row) * (i + 1);
            }
            return sum;
        },
        "typed-fields"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                target.value = readings[(i + seed) & 127];
                sum += target.value * (i + 1);
            }
            return sum;
        },
        "typed-transfer"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                transfer.call(null, (i + seed) & 127);
                sum += target.value * (i + 1);
            }
            return sum;
        },
        "integer-join"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const s = "key-" + (i * 1307 + seed);
                sum += s.charCodeAt(s.length - 1) * (i + 1);
            }
            return sum;
        },
        "word-offsets"(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const x = (i ^ seed) + 4294967295 - 4294967294;
                sum += x * (i + 1);
            }
            return sum;
        },
        dictionary(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) {
                const key = keys[i & 63];
                dictionary[key] = i ^ seed;
                sum += dictionary[key] * (i + 1);
            }
            return sum;
        },
        lexical(seed) {
            let sum = 0;
            for (let i = 0; i < 512; i++) sum += guardedAdd(i ^ seed) * (i + 1);
            return sum;
        }
    };
    if (!Object.hasOwn(programs, name)) throw new Error("Unknown guard probe");
    globalThis.chosenCase = programs[name];
})(arguments[1]);
