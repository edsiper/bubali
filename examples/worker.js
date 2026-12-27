// Send a buffer to another isolate, let it compute, then transfer it back.
const input = Float64Array.from([3, 4, 5]);
const worker = new Worker(function (factor) {
    onmessage = ({ data }) => {
        for (let i = 0; i < data.length; ++i) data[i] *= factor;
        postMessage(data, [data.buffer]);
        close();
    };
}, { type: "function", arguments: [2] });

worker.onmessage = ({ data }) => console.log(data.join(", "));
worker.postMessage(input, [input.buffer]);
console.log("Bytes left with sender", input.byteLength);
