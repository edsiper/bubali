// Capture the language inventory of a particular d8/ICU build.
// Pass CLDR's core/availableLocales.json. Store language tags only, never
// formatted numbers, translations or dates. Formatting uses our CLDR pool.
const candidates = JSON.parse(read(arguments[0])).availableLocales.full
    .filter(name => !name.includes("-") && name !== "und");
const profile = {version:version()};
function emit(key, languages) {
    profile[key] = Object.fromEntries(languages.map(id => [id,"1"]));
}
for (const type of ["NumberFormat", "DateTimeFormat", "DisplayNames", "DurationFormat",
                    "RelativeTimeFormat", "PluralRules", "ListFormat", "Collator",
                    "Segmenter", "v8BreakIterator"]) {
    emit(type, Intl[type].supportedLocalesOf(candidates, {localeMatcher:"lookup"}).sort());
}
// Empty bundles resolve to the CLDR root calendar. Match its placeholder
// months over the whole year to distinguish it from regional calendars.
const roots = Intl.DateTimeFormat.supportedLocalesOf(candidates, {localeMatcher:"lookup"}).filter(id => {
    const fmt = new Intl.DateTimeFormat(id,{month:"long",calendar:"gregory",timeZone:"UTC"});
    for (let i=1;i<=12;i++) {
        if (fmt.format(Date.UTC(2000,i-1,10)) !== "M"+String(i).padStart(2,"0")) return false;
    }
    return true;
});
emit("root", roots.sort());
print(JSON.stringify(profile, null, 2));
