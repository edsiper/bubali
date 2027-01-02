// Time string, JSON and source scanning operations in microseconds, the best
// of 12 rounds each. Prints one JSON array of [name, time, checked value].
var now = () => performance.now();
var A = 'The quick brown fox jumps over the lazy dog, then it rests. ';
var big = A.repeat(4000), uni = 'Así es la canción número uno — 😀 fin. '.repeat(2000);
var cyr = 'съешь ещё этих мягких французских булок '.repeat(1500);
var rows = []; for (var i = 0; i < 400; i++) rows.push({ id: i, name: 'user ' + i, mail: 'user' + i + '@example.com', text: 'some words of medium length ' + i, tags: ['a', 'bb', 'ccc'], ok: i % 2 == 0, v: i * 1.5 });
var js = JSON.stringify(rows), pretty = JSON.stringify(rows, null, 2), deep = JSON.stringify(rows, null, 8);
var longText = JSON.stringify([big, big]), esc = JSON.stringify((A + '"\\\n').repeat(800)), escv = JSON.parse(esc);
var words = A.repeat(20).split(' '), mid24 = []; for (i = 0; i < 1000; i++) mid24.push(('k' + i + '-abcdefghijklmnopqrstuvwxyz').slice(0, 24));
var longNeedle = A.repeat(20) + '!', src = 'function f(a, b) {\n        // adds two numbers\n        return a + b + "a string literal";\n}\n'.repeat(600);
var pad = ' '.repeat(3000) + 'x' + ' '.repeat(3000), dense = 'a'.repeat(20000);
function sum(a, f) { var n = 0; for (var i = 0; i < a.length; i++) n += f(a[i]); return n; }
var cases = {
  'indexOf miss 240K': () => big.indexOf('zebra'), 'indexOf char miss 240K': () => big.indexOf('#'), 'lastIndexOf miss 240K': () => big.lastIndexOf('zebra'),
  'indexOf long needle': () => big.indexOf(longNeedle), 'indexOf dense': () => dense.indexOf('aab') + dense.indexOf('aaaaaaaaba'),
  'indexOf unicode': () => uni.indexOf('número dos'), 'indexOf short x1000': () => sum(mid24, s => s.indexOf('xyz')), 'indexOf char short x1000': () => sum(mid24, s => s.indexOf('-')),
  'includes words': () => sum(words, s => s.includes('ow') ? 1 : 0), 'split space 240K': () => big.split(' ').length, 'split ", " 240K': () => big.split(', ').length,
  'replaceAll char 240K': () => big.replaceAll('o', '0').length, 'replaceAll word 240K': () => big.replaceAll('fox', 'cat').length,
  'toUpperCase 240K': () => big.toUpperCase().length, 'toLowerCase 240K': () => big.toLowerCase().length, 'toLowerCase short x1000': () => sum(mid24, s => s.toLowerCase().length), 'toUpperCase words': () => sum(words, s => s.toUpperCase().length),
  'trim 6K': () => pad.trim().length, 'trim short x1000': () => sum(mid24, s => s.trim().length), 'trim padded words': () => sum(words, s => (' ' + s + ' ').trim().length),
  'concat unicode length': () => (uni + 'x').length, 'slice unicode': () => uni.slice(30000, 30100).length, 'concat short unicode': () => sum(words, s => (s + 'ñé').length),
  'JSON.parse compact': () => JSON.parse(js).length, 'JSON.parse indent 2': () => JSON.parse(pretty).length, 'JSON.parse indent 8': () => JSON.parse(deep).length, 'JSON.parse long strings': () => JSON.parse(longText)[1].length, 'JSON.parse escaped': () => JSON.parse(esc).length,
  'JSON.stringify compact': () => JSON.stringify(rows).length, 'JSON.stringify indent 2': () => JSON.stringify(rows, null, 2).length, 'JSON.stringify long strings': () => JSON.stringify([big, big]).length, 'JSON.stringify escaped': () => JSON.stringify(escv).length, 'JSON.stringify 24 B x1000': () => JSON.stringify(mid24).length, 'JSON.parse 24 B x1000': (x => () => JSON.parse(x).length)(JSON.stringify(mid24)),
  'parse JS 60K': () => { var i = cases.k = (cases.k | 1000000) + 1; return typeof Function(src + '//' + i); }, 'template literals': () => { var i = cases.k = (cases.k | 1000000) + 1; return Function('return `' + A.repeat(50) + '${' + i + '}`.length')(); }, 'parse unicode source': () => { var i = cases.k = (cases.k | 1000000) + 1; return Function('/* ' + cyr.slice(0, 20000) + ' */ return "' + cyr.slice(0, 20000) + '".length//' + i)(); },
  'isWellFormed 240K': () => big.isWellFormed(), 'isWellFormed unicode': () => uni.isWellFormed(),
};
var out = [], check = '';
for (var k of Object.keys(cases)) {
  var f = cases[k], n = 1, t; if (typeof f !== 'function') continue;
  for (;;) { t = now(); for (var j = 0; j < n; j++) f(); t = now() - t; if (t > 3) break; n *= 2; }
  var best = Infinity; for (var r = 0; r < 12; r++) { t = now(); for (j = 0; j < n; j++) var v = f(); best = Math.min(best, (now() - t) / n); }
  out.push([k, best * 1e3, String(v)]);
}
print(JSON.stringify(out));
