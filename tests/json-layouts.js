"use strict";

function stream() {
    for (let i = 0; i < 40; ++i) {
        const inputs = [
            '{"id":' + i + ',"service":"api","data":{"ok":true,"code":204}}',
            '{"service":"db","id":' + i + ',"data":{"code":503,"ok":false}}',
            '{"id":' + i + ',"service":null}',
            '{"service":false,"id":42,"id":' + i + '}',
            '{"id":' + i + ',"\\u0073ervice":"db","0":"index","__proto__":13}',
            '{"service":"other","items":[' + i + '],"active":true}'
        ];
        for (const source of inputs) {
            const record = JSON.parse(source);
            const text = JSON.stringify(record);
            record[1] = i;
            delete record.service;
            Object.defineProperty(record, "id", {get() { return -1; }});
            if (record.items) record.items[0] = 7;
            if (record.data) record.data.ok = false;
            if (JSON.stringify(JSON.parse(source)) !== text) throw Error("shared parse");
            if (i === 39) print(text, Object.keys(record).join(), JSON.stringify(record));
        }
    }
}
stream();

const source = '[0,10,127,128,65535,999999999,1000000000,-0,0.07,45.1,22e3,100  ]';
const tokens = [];
const values = JSON.parse(source, (key, value, context) => {
    if (key) tokens.push(context.source);
    return value;
});
print(values.join(), Object.is(values[7], -0), tokens.join("|"));
for (const text of ["[00]", "[01]", "[11.]", "[1000000e]", "[999999999x]", '{"id":123,"service":}']) {
    try {
        JSON.parse(text);
        throw Error("accepted " + text);
    } catch (e) {
        if (!(e instanceof SyntaxError)) throw e;
    }
}
