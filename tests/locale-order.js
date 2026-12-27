// A mix of contractions, expansions, non-Latin scripts and reordering.
const orders = [
  ["de-u-co-phonebk", "z ä a ae A äb aeb o ö œ op"],
  ["es-u-co-trad", "coche cueva chico Círculo CH llano luz Londres ma ñ n"],
  ["cs", "C Č h ch H Ch i I ř raz R ž Zablko"],
  ["da", "Åland aa Å ab Ø æ Æ Aachen ål"],
  ["hu", "cs d dz dzs Dzs Dz Sz Szeged Szentes Szerencs Váci Zala"],
  ["tr", "ı Ğ g i I ğ İ s ş ü u O Ö ö"],
  ["pl", "a ą ba b c ć ł lń n ź Ż zo"],
  ["sv", "Yttra å Öl Zulu ä Å väv Varm wien Örebro"],
  ["lt", "y Y ī į i ė e i\u0307\u0301 í"],
  ["vi", "a á à ạ ả ê đ ô ơ o u ă ấ ã ằ"],
  ["fr-CA", "côte coté côté côté còté cote"],
  ["ru", "З Д А Де Е Ё нд У Я e z ai 2010"],
  ["ar", "أ ا و س ج أسم أحمد كريم z a"],
  ["ja", "東 里 京 亜 愛 悪 映 あ ア ｱ ー アー い イ ぁ 一 日"],
  ["ko", "서 가 까 자 안 한글 가 꿈 읽 다 김 山 月 日本"],
  ["zh", "中 爱 中心 你好 一 二 三 乐 音 和 汉 好 三点"],
  ["zh-Hant", "文 中文 王 明 中 安 漢 國 一 二 三 音"],
  ["zh-u-co-zhuyin", "種 北 上 中 十 名 名字 一 二 三"],
  ["en-u-co-emoji", "💖 🌵 🏡 💙 🎉 😀 ☃️ 👩‍👩‍👧 👨‍🚒 👨‍🚀 👩🏻‍🚒 👩🏽‍🚒"],
  ["en", "Ａ A a Á B b b-1 b-010 B１０ b9 b２ a00 a9"],
];
for (const [locale, list] of orders) {
    let words = list.split(" ");
    for (const options of [{}, {numeric:true,ignorePunctuation:true,caseFirst:"upper"},
                           {sensitivity:"base"}, {sensitivity:"case"}, {usage:"search"}]) {
        let collator = new Intl.Collator(locale, options);
        let cmp = collator.compare;
        let sorted = words.slice().sort(cmp);
        let groups = [sorted[0]];
        for (let i=1; i<sorted.length; ++i) {
            let order = Math.sign(cmp(sorted[i-1],sorted[i]));
            if (order > 0) throw new Error(locale);
            groups.push((order === 0 ? "=" : " ") + sorted[i]);
        }
        print(locale, groups.join(""));
    }
}
for (const locale of ["de","ko","tr","es","sv"]) {
    let opts = {usage:"search",sensitivity:"base"};
    let compare = new Intl.Collator(locale, opts).compare;
    for (const [x,y] of [["각","가ᄀ"],["ß","ss"],["oe","ö"],["á","a\u0301"],["İ","i"]]) {
        const sign = Math.sign(compare(x,y));
        if(sign !== Math.sign(x.localeCompare(y,locale,opts))) throw new Error(locale);
        print(x,y,sign);
    }
}
