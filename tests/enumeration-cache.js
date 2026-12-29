// Iterations of the same layout can share a list of names. Their
// cursors, holder paths and deleted properties remain independent.
function collect(receiver, update) {
    var names = [];
    for (var key in receiver) {
        names.push(key);
        if (key === "a" && update) update(receiver);
    }
    return names.join(",");
}

for (var i = 0; i < 250; ++i) collect({a: i, b: 2, c: 3});
var left = {a: 1, b: 2, c: 3}, right = {a: 4, b: 5, c: 6};
var nested;
print(collect(left, function (o) {
    nested = collect(right, function (p) {
        delete p.c;
        delete o.b;
        if (typeof gc === "function") gc();
    });
}), nested);
print(collect({__proto__: null, 4: 5, 1: 2, a: 3}));
try {
    Object.defineProperty(Object.prototype, "inheritedKey", {value: 42, configurable: true});
    print(collect({a: 1, b: 2, c: 3}));
    Object.defineProperty(Object.prototype, "inheritedKey", {enumerable: true});
    print(collect({a: 1, b: 2, c: 3}));
    print(collect({__proto__: null, a: 1, b: 2, c: 3}));
} finally {
    delete Object.prototype.inheritedKey;
}
print(collect({a: 1, b: 2, c: 3}));

// Reassigning the source variable must not redirect a live cursor.
// The writes can change either holder independently, or both when aliased.
function across(first, second, state) {
    var n = 0;
    for (var outer in first) {
        first = second;
        state.outer++;
        for (var inner in second) {
            state.inner++;
            n += outer.length + inner.length;
            second.extra = n;
        }
    }
    return n;
}
function enter(a, b, s) { return 1 + across(a, b, s); }
var state = {outer: 0, inner: 0};
for (var j = 0; j < 500; j++) {
    enter({a: 1, bb: 2, ccc: 3}, {x: 4, extra: 5}, state);
}
var bare = {__proto__: null, a: 1, bb: 2, ccc: 3};
var other = {x: 4, y: 5};
print(enter(bare, other, state), state.outer, state.inner, other.extra);
print(enter(bare, bare, state), state.outer, state.inner, bare.extra);
print(enter({}, other, state), enter(bare, {}, state), state.outer, state.inner);
if (typeof gc === "function") gc();
print(enter(bare, other, state), state.outer, state.inner, other.extra);
