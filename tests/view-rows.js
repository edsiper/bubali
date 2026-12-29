// Moving one view by a few elements changes which reads depend on an
// earlier row. Compare the entire buffer and the final loop variables.
"use strict";

function filter(output, input, seeds, pitch, width, height, weight) {
    var row, col, k, carry;
    for (row = 0; row < height; row++) {
        k = row * pitch;
        carry = seeds[k];
        for (col = 0; col < width; col++) {
            carry = output[k] = weight * (carry + input[k]);
            ++k;
        }
    }
    return [row, col, k, carry];
}
function checksum(arr) {
    const v = new Float64Array(1);
    const words = new Uint32Array(v.buffer);
    let result = 19;
    for (let x of arr) {
        v[0] = x;
        result = Math.imul(result, 31) + (x !== x ? 1 : words[0] ^ words[1]) | 0;
    }
    return result;
}
function fill(a) {
    for (let i = 0; i < a.length; i++) a[i] = ((i * 157) % 199 - 92) * 0.25;
    return a;
}

const data = fill(new Float64Array(768));
const target = data.subarray(160);
for (let i = 0; i < 45; ++i) filter(target, data, data, 34, 32, 13, 0.5);
for (let p of [23, 32, 34, 35, 46]) {
    for (let shift of [-141, -130, -108, -101, -96, -77, -69, -66, -61, -39, -36,
                       -35, -33, -32, -31, -30, -29, -7, -1, 0, 1, 3, 27, 30, 31, 32,
                       33, 34, 36, 45, 64, 66, 72, 94, 107, 123, 131]) {
        const source = data.subarray(160 + shift);
        const seed = data.subarray(160 - shift);
        fill(data);
        const end = filter(target, source, seed, p, 32, 9, 0.375);
        print(p, shift, checksum(data), checksum(end));
    }
}

// Aliases with different lengths and the same base address.
const longer = data.subarray(80, 592);
const shorter = data.subarray(80, 500);
print(filter(longer, longer, shorter, 35, 32, 12, 1).join(), checksum(data));
print(filter(longer, shorter, longer, 35, 32, 12, 0.5).join(), checksum(data));

// An arbitrary noncanonical NaN payload must never become a tagged value.
const raw = new Uint32Array(data.buffer);
for (const hi of [0x7ff10000, 0xfff10000, 0xfffb0000, 0xfffa0000, 0xffffffff]) {
    fill(data);
    raw[296] = 31;
    raw[297] = hi;
    let dst = new Array(384).fill(0);
    const end = filter(dst, data, data, 34, 32, 11, 0.25);
    print(Number.isNaN(data[148]), Number.isNaN(dst[148]), checksum(end), checksum(dst));
}
const stable = fill(new Float64Array(500));
const resized = new ArrayBuffer(4000, {maxByteLength: 8000});
const changing = fill(new Float64Array(resized));
for (const bytes of [4000, 1024, 0, 4000]) {
    resized.resize(bytes);
    print(bytes, checksum(filter(stable, changing, stable, 35, 32, 12, 0.75)), checksum(stable));
}
const detached = new Float64Array(500);
detached.buffer.transfer();
print(checksum(filter(stable, detached, stable, 35, 32, 12, 1)), checksum(stable));
