// Run with either d8 or bubali --d8 followed by this file, -- and the
// directory containing the two abridged dictionaries. Compare stdout.
const segmenter = new Intl.Segmenter("en", {granularity: "word"});
const words = new Intl.v8BreakIterator("en", {type: "word"});
const lines = new Intl.v8BreakIterator("en", {type: "line"});
function boundaries(iterator, text) {
    iterator.adoptText(text);
    let lengths = "";
    for (let i = iterator.first(), j; (j = iterator.next()) >= 0; i = j) {
        if (j <= i || j > text.length) throw Error("invalid break");
        lengths += (j-i) + ",";
    }
    return lengths;
}
function check(text) {
    const actual = boundaries(words, text);
    let lengths = "";
    for (let {segment} of segmenter.segment(text)) lengths += segment.length + ",";
    if (actual !== lengths) throw Error("inconsistent word breaks " + text);
    print(text, lengths, boundaries(lines, text));
}
for (const name of ["lao","khmer"]) {
    const list = read(arguments[0] + "/" + name + "dict.txt").split("\n")
        .map(x => x.trim()).filter(x => x && x[0] !== "#");
    let seed = 4367;
    const pick = () => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return list[seed % list.length];
    };
    for (const word of list) {
        check(word);
        const phrase = word + pick() + pick();
        check(phrase);
        const at = phrase.length >> 1;
        check(phrase.slice(0,at) + pick()[0] + phrase.slice(at+1));
    }
}
