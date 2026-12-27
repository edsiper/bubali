// Each upstream program runs as a plain script. Supply deterministic
// inputs and consume the output in every call to keep the work visible.
"use strict";
globalThis.libraryWorkload = (function (name) {
    function checksum(str) {
        let sum = str.length | 0;
        for (let i = 0; i < str.length; ++i)
            sum = (Math.imul(sum, 31) + str.charCodeAt(i)) | 0;
        return sum;
    }
    function rows(size, seed) {
        return Array.from({length: size}, (_, id) => ({
            id, department: "d" + ((id * 17 + seed) % 29),
            name: "Station " + ((id * 31 + seed) % 127) + " <" + id + ">",
            amount: (id * 131 + seed) % 3001, active: (id + seed) % 5 !== 0
        }));
    }
    const inputs = [0, 1];
    if (name === "acorn") {
        let tree;
        return {
            inputs: [0],
            fn() {
                tree = acorn.parse(acornInput, {ecmaVersion: 2022});
                if (tree.end !== acornInput.length || tree.type !== "Program")
                    throw Error("Partial program");
                return tree.end + tree.body.length;
            },
            // Check the entire final tree outside the parse timing.
            finish() {
                let count = 0, sum = 0;
                const stack = [tree];
                while (stack.length) {
                    const node = stack.pop();
                    if (typeof node.type === "string") {
                        count++;
                        sum = (Math.imul(sum, 31) + checksum(node.type)
                            + node.start + node.end) | 0;
                    }
                    for (const key of Object.keys(node)) {
                        const child = node[key];
                        if (child && typeof child === "object") stack.push(child);
                    }
                }
                return [tree.end, count, sum].join(":");
            }
        };
    }
    if (name === "lodash") {
        const orders = inputs.map(seed => rows(1800, seed));
        return {inputs, fn(seed) {
            const groups = _.groupBy(_.filter(orders[seed], "active"), "department");
            const totals = _.map(groups, (group, department) => ({
                department,
                count: _.uniqBy(group, "name").length,
                amount: _.sumBy(group, "amount"),
                top: _.orderBy(group, ["amount", "id"], ["desc", "asc"])[0].id
            }));
            return checksum(JSON.stringify(_.sortBy(totals, "amount")));
        }};
    }
    if (name === "marked") {
        const documents = inputs.map(seed => Array.from({length: 48}, (_, i) =>
            "## Dispatch " + (seed+i) + "\n\nRead the [list](#items) **before** continuing.\n\n" +
            "* station " + i + "\n* `updated` status with _links_\n\n" +
            "| Status | Count |\n|---|---:|\n| Ready | " + (i+7) + " |\n\n" +
            "```js\nconst id = " + i + ";\n```\n").join("\n"));
        return {inputs, fn: seed => checksum(marked.parse(documents[seed]))};
    }
    if (name === "pako") {
        const data = inputs.map(seed => {
            const str = JSON.stringify(rows(440, seed));
            const bytes = new Uint8Array(str.length);
            for (let i = 0; i < str.length; ++i) bytes[i] = str.charCodeAt(i);
            return bytes;
        });
        return {inputs, fn(seed) {
            const input = data[seed];
            const packed = pako.deflate(input, {level: 6});
            const output = pako.inflate(packed);
            if (input.length !== output.length) throw Error("Incorrect inflate length");
            for (let i = 0; i < input.length; ++i)
                if (input[i] !== output[i]) throw Error("Invalid round trip");
            let sum = 0;
            for (let i = 0; i < packed.length; ++i) sum = (sum + packed[i]) | 0;
            return sum ^ packed.length;
        }};
    }
    if (name === "mustache" || name === "handlebars") {
        const data = inputs.map(seed => ({title: "Orders & stations", rows: rows(300, seed)}));
        const template = "<h1>{{title}}</h1><ul>{{#rows}}<li data-id='{{id}}'>" +
            "{{name}} {{department}} <b>{{amount}}</b></li>{{/rows}}</ul>";
        const render = name === "mustache" ? obj => Mustache.render(template, obj)
            : Handlebars.compile(template);
        return {inputs, fn: seed => checksum(render(data[seed]))};
    }
    if (name === "react") {
        const data = inputs.map(seed => rows(240, seed));
        const h = React.createElement;
        function Row({item}) {
            return h("li", {"data-id": item.id}, item.name, " ",
                h("strong", null, item.amount));
        }
        return {inputs, fn(seed) {
            const table = h("ul", null, data[seed].map(item => h(Row, {key: item.id, item})));
            return checksum(ReactDOMServer.renderToString(table));
        }};
    }
    if (name === "prettier") {
        const programs = inputs.map(seed => Array.from({length: 32}, (_, i) =>
            "function step" + i + "(xs,opt={}){return xs.filter(x=>x.ok)" +
            ".map(({id,value})=>({id,score:value*(opt.scale??" + (i+seed) + ")}));}"
        ).join("\n"));
        return {inputs, fn: seed => checksum(prettier.format(programs[seed],
            {parser: "babel", plugins: prettierPlugins}))};
    }
    if (name === "typescript" || name === "babel") {
        const programs = inputs.map(seed => Array.from({length: 40}, (_, i) =>
            "export interface Order" + i + "{id:number; amount?:number}\n" +
            "export class Batch" + i + "{constructor(readonly id:number){} " +
            "total(xs: Order" + i + "[]): number {return xs.reduce((n,x) => n + " +
            "(x.amount ?? " + (seed+i) + "), 0)}}\n").join("\n"));
        if (name === "typescript") return {inputs, fn(seed) {
            const out = ts.transpileModule(programs[seed], {
                fileName: "orders.ts", reportDiagnostics: true,
                compilerOptions: {target: ts.ScriptTarget.ES2018, module: ts.ModuleKind.ESNext}
            });
            if (out.diagnostics.length) throw Error("TypeScript diagnostics");
            return checksum(out.outputText);
        }};
        return {inputs, fn: seed => checksum(Babel.transform(programs[seed],
            {filename: "orders.ts", presets: ["typescript"]}).code)};
    }
    throw Error("Unknown library workload");
})(arguments[1]);

