// Run in d8 with an external Acorn distribution. Parser corpus inputs
// are read as data. They must never be loaded or evaluated as programs.
(function (files) {
    "use strict";
    function structure(path) {
        const tree = acorn.parse(read(path), {
            ecmaVersion: "latest",
            sourceType: path.endsWith(".module.js") ? "module" : "script"
        });
        return JSON.stringify(tree, (key, value) => {
            if (key === "start" || key === "end" || key === "raw") return undefined;
            if (typeof value === "bigint") return String(value);
            return value;
        });
    }
    print(structure(files[0]) === structure(files[1]) ? "match" : "different");
})(arguments);
