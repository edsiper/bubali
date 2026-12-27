// Check each JavaScript API at every UTF-16 position, including the two
// halves of a supplementary character and composed halfwidth kana.
const cases = [
  "我的中文名字是张三。", "你好世界", "東京都に行きます。",
  "こんにちは世界。カタカナカメラ", "กาแฟไทยภาษาอังกฤษ",
  "ภาษาไทยยินดีต้อนรับ", "မြန်မာဘာသာစကား", "ភាសាខ្មែរ", "한국어테스트",
  "ไทยabcไทย23汉字", "汉字テストをしました", "a:bc", "a：b", "a·b", "a﹕b",
  "1:4", "1.2", "a_b", "123日本語", "ພາສາລາວ", "aภาษาไทยb",
  "ไทย123ไทย", "ภาษาไทยabcภาษาไทย", "汉字abc你好", "你好カタカナภาษาไทย",
  "3漢字4", "abc한국어4", "漢字１０ｶﾞﾗｽ", "ｶﾀｶﾅｶﾒﾗ", "ひらがな カタカナ 漢字",
  "中国中文🇨🇷", "お客様は、どこへ行きますか？", "a_a 漢_字 カ_タ 숫_자 ___ _1 4_",
  "々", "〇", "กำลังซื้อของที่ตลาด", "A.B. A:B.C א'ב", "aaไทยไทยไทย",
  "あ\u3099か\u3099早い", "漢\u{e0100}字水", "ちゃんとたべます。", "กรุงเทพมหานคร",
  "มหาวิทยาลัยเชียงใหม่", "中文abc123_日本語l’économie", "😀ß🧑‍💻हिन्दीफूल",
  "𠀀中文𠀀🤝語𠀁", "東京都\nこんにちは\r\n世界", "ကမ႓ာစစ်", "អ៊‌ឹក", ""
];
const segmenter = new Intl.Segmenter("en", {granularity:"word"});
const legacy = ["word", "line"].map(type => new Intl.v8BreakIterator("en", {type}));
for (const source of cases) {
  const segs = segmenter.segment(source);
  const last = segs.containing(source.length - 1);
  let index = 0;
  const output = [];
  for (const item of segs) {
    if (index !== item.index || !item.segment.length) throw new Error("index");
    output.push(item.segment + (item.isWordLike ? "" : "-"));
    for (let i = 0; i < item.segment.length; ++i) {
      const other = segs.containing(index++);
      if (item.index !== other.index || item.segment !== other.segment ||
          item.isWordLike !== other.isWordLike) throw new Error("containing");
    }
  }
  if (index !== source.length || segs.containing(index) !== undefined ||
      (last && last.index + last.segment.length !== index)) throw new Error("end");
  print(output.join("|"));
  for (const it of legacy) {
    it.adoptText(source);
    const boundaries = [];
    let i = it.first();
    for (let j; (j = it.next()) >= 0; i = j) {
      if (j <= i || j !== it.current()) throw new Error("advance");
      boundaries.push(j + "." + it.breakType());
    }
    if (i !== index || it.first() !== 0) throw new Error("iterator reset");
    print(boundaries.join(" "));
  }
}
