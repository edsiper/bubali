# Locale data and reference checks

Bubali implements collation and segmentation in Zig. Its normal build reads local data through `@embedFile`. The runtime has no ICU library dependency. The optional programs below link a reference library to measure compatibility.

## Rebuilding the locale data

Use the [ICU 79.1 export archive](https://github.com/unicode-org/icu/releases/download/release-79.1/icu4x-icuexportdata-79.1.zip) and the [CLDR 49 Korean tailoring](https://raw.githubusercontent.com/unicode-org/cldr/release-49/common/collation/ko.xml). Extract the archive into `$EXPORT` and place `ko.xml` in its root. Run the following commands from the repository root. The [ICU license and dictionary notices](../src/unicode/ICU-LICENSE.txt) and [CLDR license](../src/unicode/CLDR-LICENSE.txt) accompany these data.

```sh
zig run tools/locale_collation.zig -- "$EXPORT/collation/unihan" "$EXPORT/ko.xml"
zig run --dep unit_trie -Mroot=tools/word_data.zig -Munit_trie=src/unit_trie.zig -- "$EXPORT/segmenter/dictionary"
```

| Input | SHA-256 |
| --- | --- |
| `icu4x-icuexportdata-79.1.zip` | `edb43178d4a62fac339e619cc0d9b579b3fc9c7173ac021e6286fc0e03ea67ae` |
| `ko.xml` | `d4c35933a28bd6712138e92528f4c6fe0e2d150b296dcaaa0fdde10c7ba8ca34` |

The collation tool packs 143 tables into `src/unicode/order.bin`. Shared data includes code point tries, expansion weights, context-sensitive sequences, script reordering, numeric weights and Hangul rules. The engine normalizes strings before comparing them. [ECMA-402 CompareStrings](https://tc39.es/ecma402/#sec-comparestrings) requires canonical equivalents to compare equal.

The dictionary tool checks each spelling and match cost against the plain text lists before writing `src/unicode/words.bin`. This covers 315,964 Chinese and Japanese words, 26,383 Thai, 30,550 Lao, 81,028 Khmer and 41,120 Burmese entries.

The default [UAX #29](https://unicode.org/reports/tr29/) and [UAX #14](https://unicode.org/reports/tr14/) tests exercise the untailored iterators. For JavaScript word segmentation, the engine refines runs in context. It finds a minimum-cost path through overlapping Chinese and Japanese dictionary matches and uses bounded lookahead for the other four dictionaries. Halfwidth forms can change length under normalization, so the path records positions in the original JavaScript string. `Intl.Segmenter` caches the index lazily for both iteration and `containing()`. The legacy `Intl.v8BreakIterator` also uses dictionary breaks for Southeast Asian line wrapping.

## d8 dictionary selection

The [pinned shell's locale data](https://chromium.googlesource.com/chromium/deps/icu/+/d3c612f4414600bd06a68db89944df130b5bc248/README.chromium) uses shorter [Lao and Khmer word lists](https://chromium.googlesource.com/chromium/deps/icu/+/d3c612f4414600bd06a68db89944df130b5bc248/source/data/brkitr/dictionaries/). Bubali selects these only in `--d8` mode. It also uses the [Khmer thresholds](https://chromium.googlesource.com/chromium/deps/icu/+/d3c612f4414600bd06a68db89944df130b5bc248/patches/khmer-dictbe.patch) for combining an unlisted word with a short match. The ordinary shell and the Test262 runner use the full dictionaries.

The Lao data credits Brian Eugene Wilson and Robert Martin Campbell, copyright 2013, and Unicode, Inc. and IBM. The Khmer data is copyright 2011–2012 International Business Machines Corporation and others. See the [dictionary notices](../src/unicode/ICU-LICENSE.txt). The two abridged lists contain 11,206 and 19,625 words. The following optional rebuild uses `gendict --uchars` from ICU tools to create the input tries. The Zig tool verifies each entry before writing the tables. The normal build uses the checked-in data.

```sh
D=$(mktemp -d)
rev=d3c612f4414600bd06a68db89944df130b5bc248
base="https://chromium.googlesource.com/chromium/deps/icu/+/$rev/source/data/brkitr/dictionaries"
for lang in lao khmer; do
    curl -fsSL "$base/${lang}dict.txt?format=TEXT" | base64 --decode > "$D/${lang}dict.txt"
done
(
    cd "$D" || exit 1
    sha256sum --check <<'END'
d2c4f10b0e80abaa59ef7dcdac0d1adedb785e2f4f40f4f7ff79f87e36bb55f2  laodict.txt
d06150c5e27b1852f89198de7e84f5b71fb9250f0735acd6d0526f343226bed5  khmerdict.txt
END
) || exit 1
for lang in lao khmer; do
    gendict --uchars "$D/${lang}dict.txt" "$D/${lang}dict.dict"
done
zig run --dep unit_trie -Mroot=tools/word_data.zig -Munit_trie=src/unit_trie.zig -- "$D" --d8
zig build -Doptimize=fast
d8 tools/dictionary_shell.js -- "$D" > "$D/ref"
zig-out/bin/bubali --d8 tools/dictionary_shell.js -- "$D" > "$D/zig"
cmp "$D/ref" "$D/zig"
```

[The comparison](../tools/dictionary_shell.js) checks the word boundaries from `Intl.Segmenter` and `Intl.v8BreakIterator`, plus the latter's line boundaries. It runs each entry alone, followed by two other words, and in a three-word string with one code unit replaced. All 92,493 cases matched d8 16.2.68 on x86-64.

## Independent comparisons

On x86-64 Linux, the reference run used [ICU4C 79.1 for Ubuntu 24.04](https://github.com/unicode-org/icu/releases/download/release-79.1/icu4c-79.1-Ubuntu24.04-x64.tgz), SHA-256 `9ceb5bd2f8f876972ac2a48f6471ab10be45cf98d7d5db6d9fce055f4840e47f`. Extract the archive under `$REFERENCE`. The library version in the optional drivers' extern declarations must match the reference build.

```sh
ICULIB="$REFERENCE/icu/usr/local/lib"
export LD_LIBRARY_PATH="$ICULIB"
zig build-exe -OReleaseSafe -lc -L"$ICULIB" -licuuc \
  --dep segmentation -Mroot=tools/dictionary_diff.zig \
  -Msegmentation=src/segmentation.zig -femit-bin=/tmp/bubali-words
/tmp/bubali-words "$EXPORT/segmenter/dictionary"
/tmp/bubali-words "$EXPORT/segmenter/dictionary" --mutate

zig build-exe -OReleaseSafe -lc -L"$ICULIB" -licui18n -licuuc \
  --dep collation -Mroot=tools/collation_diff.zig \
  -Mcollation=src/collation.zig -femit-bin=/tmp/bubali-order
/tmp/bubali-order --all --options --nfd
/tmp/bubali-order --all --options
```

| Check | Cases | Differences |
| --- | ---: | ---: |
| Dictionary entries alone and as the first of three words | 990,090 | 0 |
| Three-word runs with one character replaced | 495,045 | 0 |
| Collation of canonically decomposed input | 26,327,090 | 0 |
| Collation of the original input | 26,327,090 | 1,003 |

Both dictionary checks compare UTF-16 boundaries and rule status. The second draws a replacement character from another dictionary entry. These generated examples do not measure natural-language accuracy.

The collation check sorts a corpus by ICU sort keys and compares adjacent items, including ties, at eight settings per table. The final command exits with a failure status when it finds differences. One example is Swedish `"O\u0344"` and `"Ö\u0301"`. They have identical canonical decompositions. Bubali compares them equal, while ICU and d8 report the first as smaller on the original input. The normalized run checks the same comparison mechanism with both sides already decomposed.


## Shell language inventory

The default date, number, unit and language tables use [CLDR 49](https://cldr.unicode.org/downloads/cldr-49). The opt-in d8 mode selects [CLDR 48](https://cldr.unicode.org/downloads/cldr-48) for supported locales, with separate hour-cycle preferences. The [inventory](../src/unicode/d8_locales.json) records the reference shell version, language coverage by Intl service and the languages with root-only calendar bundles. It contains no test output or preformatted dates. Both versions share identical strings and resource subtrees in the packed pool. The V8 executable is needed only to refresh the inventory.

```sh
/path/to/d8 tools/d8_locales.js -- "$CLDR49/core/availableLocales.json" > /tmp/bubali-d8-languages.json
cmp /tmp/bubali-d8-languages.json src/unicode/d8_locales.json
zig run tools/cldr.zig -O ReleaseFast -- "$CLDR49" "$CLDR48" /tmp/bubali-cldr.bin
cmp /tmp/bubali-cldr.bin src/unicode/cldr.bin
```

The list of [package inputs](testing.md#unicode-tests) also specifies their versions. The default time-zone spelling follows the requested identifier. Shell mode reports stable CLDR names and uses the system TZif data for transitions. The optional `--harmony-intl-best-fit-matcher` enables language distance matching in that mode. Observational Islamic dates are approximated using a tabular calendar. Differences in time-zone data, calendar algorithms, collation, locale coverage and date skeleton selection remain possible.
