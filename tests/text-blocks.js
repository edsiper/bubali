// String, JSON and source scanning work on blocks of 16 or 32 bytes. Compare
// each operation with a plain loop at every length and position around them.
"use strict";
let failures = 0;
function same(name, actual, expected, info) {
    if (actual === expected) return;
    if (failures++ < 10) print('FAIL', name, info, JSON.stringify(actual), JSON.stringify(expected));
}
function match(s, n, i) {
    for (let k = 0; k < n.length; k++) if (s.charCodeAt(i + k) !== n.charCodeAt(k)) return false;
    return true;
}
function first(s, n, from) {
    for (let i = from; i + n.length <= s.length; i++) if (match(s, n, i)) return i;
    return -1;
}
function last(s, n) {
    for (let i = s.length - n.length; i >= 0; i--) if (match(s, n, i)) return i;
    return -1;
}
let seed = 12345;
function random(n) { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return (seed >> 8) % n; }
const alphabets = [['a', 'b'], ['a', 'b', 'c', ' '], ['é', 'a', 'b', '\u2028'], ['\ud83d', '\ude00', 'x', 'ñ'], ['日', '本', 'a', '😀']];
function text(chars, n) { let s = ''; for (let i = 0; i < n; i++) s += chars[random(chars.length)]; return s; }

let searches = 0;
for (let n = 0; n < 76; n++) for (const chars of alphabets) {
    const s = text(chars, n);
    for (const m of [1, 2, 3, 7, 17, 33]) {
        const needle = random(3) === 0 ? text(chars, m) : s.slice(random(n + 1)).slice(0, m);
        if (needle === '') continue;
        const from = random(n + 1);
        same('indexOf', s.indexOf(needle, from), first(s, needle, from), n + ',' + m);
        same('lastIndexOf', s.lastIndexOf(needle), last(s, needle), n + ',' + m);
        same('includes', s.includes(needle), first(s, needle, 0) >= 0, n + ',' + m);
        let parts = [], at = 0, next;
        while ((next = first(s, needle, at)) >= 0) { parts.push(s.slice(at, next)); at = next + needle.length; }
        parts.push(s.slice(at));
        same('split', s.split(needle).join('|'), parts.join('|'), n + ',' + m);
        same('replaceAll', s.replaceAll(needle, '<>'), parts.join('<>'), n + ',' + m);
        searches++;
    }
    let well = true;
    for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        if (c >= 0xd800 && c < 0xdc00 && s.charCodeAt(i + 1) >= 0xdc00 && s.charCodeAt(i + 1) < 0xe000) i++;
        else if (c >= 0xd800 && c < 0xe000) well = false;
    }
    same('isWellFormed', s.isWellFormed(), well, n);
}
print('searches', searches, failures);

// Halves of a pair are separate code units and a search can find either one.
const pairs = 'x'.repeat(31) + '😀' + 'y'.repeat(33) + '😀';
print(pairs.length, pairs.indexOf('\ud83d'), pairs.indexOf('\ude00'), pairs.lastIndexOf('\ude00'), pairs.indexOf('\ude00y'),
    pairs.charCodeAt(32).toString(16), pairs.slice(32, 34).length, pairs.split('\ude00').length, pairs.slice(0, 32).isWellFormed());

const spaces = [' ', '\t', '\n', '\v', '\f', '\r', '\u00a0', '\u1680', '\u2000', '\u200a', '\u2028', '\u2029', '\u202f', '\u205f', '\u3000', '\ufeff'];
const solid = ['\u0085', '\u180e', '\u200b', '\u0000', '\u001f', '!', 'é', '\ud83d', '\ude00'];
for (let n = 0; n < 70; n++) for (let k = 0; k < spaces.length; k++) {
    const pad = ' '.repeat(n) + spaces[k] + '\t'.repeat(n % 19), body = solid[(n + k) % solid.length] + ' x ' + solid[(n * k) % solid.length];
    same('trim', (pad + body + pad).trim(), body, n + ',' + k);
    same('trimStart', (pad + body + pad).trimStart(), body + pad, n + ',' + k);
    same('trimEnd', (pad + body + pad).trimEnd(), pad + body, n + ',' + k);
    same('blank', (pad + pad).trim() + pad.trimStart() + pad.trimEnd(), '', n + ',' + k);
}
print('trim', failures);

const ascii = Array.from({ length: 128 }, (_, i) => String.fromCharCode(i)).join('');
for (let n = 0; n < 80; n++) for (const at of [0, 30, 48, 60, 90]) {
    const s = ascii.slice(at, at + n);
    let lower = '', upper = '';
    for (const c of s) {
        const x = c.charCodeAt(0);
        lower += x >= 65 && x <= 90 ? String.fromCharCode(x + 32) : c;
        upper += x >= 97 && x <= 122 ? String.fromCharCode(x - 32) : c;
    }
    same('toLowerCase', s.toLowerCase(), lower, n + ',' + at);
    same('toUpperCase', s.toUpperCase(), upper, n + ',' + at);
}
print('case', failures, ('I'.repeat(33) + 'İ').toLowerCase().length, ('s'.repeat(40) + 'ß').toUpperCase().length);

const special = ['"', '\\', '\n', '\u0000', '\u001f', ' ', '\u007f', 'é', '\u2028', '😀', '\ud800', '\udfff', '\ud7ff', '\ue000'];
const lone = /^[\ud800-\udfff]$/;
for (let n = 0; n < 70; n++) for (const c of special) {
    const before = 'k'.repeat(n), after = 'v'.repeat(n % 37);
    const code = c.charCodeAt(0), hex = '\\u' + code.toString(16).padStart(4, '0');
    const quoted = c === '"' ? '\\"' : c === '\\' ? '\\\\' : c === '\n' ? '\\n' : code < 32 || lone.test(c) ? hex : c;
    const s = before + c + after, json = '"' + before + quoted + after + '"';
    same('stringify', JSON.stringify(s), json, n + ',' + hex);
    same('parse', JSON.parse(json), s, n + ',' + hex);
    const gap = ' \n\t\r'[n % 4].repeat(n);
    same('layout', JSON.parse(gap + '[' + gap + json + gap + ',' + gap + '{"a"' + gap + ':' + gap + '1}]' + gap)[0], s, n + ',' + hex);
}
for (const n of [0, 15, 16, 17, 31, 32, 33]) for (const c of ['\n', '\u0000', '\u001f']) {
    let message = 'none';
    try { JSON.parse('"' + 'k'.repeat(n) + c + '"'); } catch (e) { message = e.name; }
    same('control', message, 'SyntaxError', n);
}
print('json', failures);

// Source text: comments, white space, strings and the lines they span.
function line(source) { try { (0, eval)(source); } catch (e) { return e.message; } return 'none'; }
for (let n = 0; n < 50; n++) {
    const x = 'x'.repeat(n), gap = ' '.repeat(n) + '\t'.repeat(n % 18);
    same('spaces', (0, eval)(gap + '1' + gap + '+' + gap + '2' + gap), 3, n);
    for (const end of ['\n', '\r', '\r\n', '\u2028', '\u2029']) {
        same('line comment', (0, eval)('//' + x + end + '7'), 7, n);
        same('line comment', (0, eval)('//' + x + 'é*/' + x + end + '7//' + x), 7, n);
        same('block comment', (0, eval)('/*' + x + end + '*' + x + '**/8/*' + x + '*/'), 8, n);
        // A line break inside a comment still ends the statement.
        same('restricted', (0, eval)('(function(){return/*' + x + end + x + '*/9})()'), undefined, n);
    }
    same('no break', (0, eval)('(function(){return/*' + x + 'é*' + x + '*/9})()'), 9, n);
    for (const c of ['é', '\u2028', '😀', "\\'", '\\\n', '$', '`', '\\u{1f600}'])
        same('string', (0, eval)("'" + x + c + x + "'"), x + (c === "\\'" ? "'" : c === '\\\n' ? '' : c === '\\u{1f600}' ? '😀' : c) + x, n);
    for (const c of ['$', '$$', '{', '\n', '\r', '\r\n', 'é', '"', '\\`', '${1}', '$${2}'])
        same('template', (0, eval)('`' + x + c + x + '`'), x + (c === '\r' || c === '\r\n' ? '\n' : c === '\\`' ? '`' : c === '${1}' ? '1' : c === '$${2}' ? '$2' : c) + x, n);
    same('unterminated', line("'" + x) !== 'none' && line('/*' + x) !== 'none' && line('/*' + x + '*') !== 'none' && line('`' + x) !== 'none' && line("'" + x + "\n'") !== 'none', true, n);
}
print('source', failures);

// Positions after skipped text.
for (const prefix of ['/*' + 'a'.repeat(40) + '\n' + 'b'.repeat(40) + '*/', '//' + 'c'.repeat(50) + '\n', ' '.repeat(45), '`' + 'd'.repeat(40) + '\n`;', '"' + 'é'.repeat(20) + '";']) {
    const f = (0, eval)('(function(){' + prefix + ' return new Error("x")})');
    print(JSON.stringify(f().stack.split('\n')[1].replace(/.*?(\d+:\d+)\)?$/, '$1')));
}
