// Test formatted values and the source of each range partition together.
for (const locale of ["en", "fr", "es", "ar", "ja", "zh"]) {
  for (const options of [
    {}, { signDisplay: "always" }, { style: "percent" },
    { style: "unit", unit: "kilometer", unitDisplay: "long" },
    { style: "currency", currency: "EUR" },
    { style: "currency", currency: "USD", currencyDisplay: "name" },
    { notation: "compact" }, { notation: "scientific" }
  ]) {
    const format = new Intl.NumberFormat(locale, options)
    for (const [x, y] of [[1, 3], [-1, -3], [-1, 3], [1000, 2000]]) {
      const label = format.formatRange(x, y)
      const parts = format.formatRangeToParts(x, y)
      if (label !== parts.map(p => p.value).join("")) throw Error("inconsistent range")
      print(locale, label, parts.map(p => p.type + "=" + p.source).join(","))
    }
  }
}
for (const [tag, date] of [["ja-u-ca-japanese", Date.UTC(2019, 4, 23)],
                           ["zh-u-ca-chinese", Date.UTC(2020, 4, 23)]]) {
  for (const dateStyle of [undefined, "short", "medium", "long", "full"]) {
    const f = new Intl.DateTimeFormat(tag, {dateStyle, timeZone: "UTC"})
    print(f.format(date))
  }
}
for (const mark of ["\u0301", "\u0308", "\u0342", "\u0314", "\u0345"]) {
  for (const ch of "αἑηιΥώΏϐϢρᾀΐᾔ") {
    for (const leading of ["", "ά", "α\u0301"]) {
      const word = leading + ch + mark + "ι"
      print(word.toLocaleUpperCase("el-GR"))
    }
  }
}
for (const space of [" ", "\u202f"]) {
  const value = new Date("07/19/2023, 9:25:01" + space + "PM")
  print(value.getFullYear(), value.getMonth(), value.getDate(), value.getHours())
}

