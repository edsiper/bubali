// Warm up reads of forwarded fields and one inherited method. Changing
// the method must supply a fresh object with the original evaluated args.
function Point(x, y) { this.x = x; this.y = y }
Point.prototype.sum = function () { return this.x + this.y };
function map(s, x) { return new Point(x, ++s.n).sum() }
function repeat(s, n) {
    let value;
    for (let i = 0; i < n; i++) value = map(s, i);
    return value;
}
const s = {n: 0}, seen = [];
print(repeat(s, 600), s.n);
const old = Point.prototype;
Object.defineProperty(old, "sum", {
    get() {
        seen.push(this);
        return function () { return [this === seen.at(-1), this.x, this.y] };
    }
});
print(repeat(s, 2), s.n, seen.length, seen[0] !== seen[1]);
Point.prototype = {
    set y(value) { seen.push(this); this.z = value },
    sum() { return this.z - this.x }
};
print(repeat(s, 3), s.n, seen.length, seen[0] instanceof Point, seen.at(-1) instanceof Point);

// Two consecutive instances can share a constructor check. A setter on
// the new prototype can expose the first identity before the second new.
function Box(v) { this.v = v }
function add(x) { const a = new Box(x); return new Box(a.v + 1) }
function batch(n) {
    let x;
    for (let i = 0; i < n; i++) x = add(i);
    return x;
}
const first = batch(700), boxes = [];
Box.prototype = {
    set v(value) { boxes.push(this); this.raw = value * 2 },
    get v() { return this.raw }
};
const last = batch(2);
print(first.v, last.v, boxes.length, boxes[2] !== boxes[3], boxes[3] === last);

// An object still live across a store must survive a guard failure. Its
// identity must be shared by the return value and the exact stored value.
function Cell(v) { this.v = v }
function publish(dst, value, src) {
    const cell = new Cell(value);
    dst.cell = cell;
    const x = src.x;
    cell.v += x;
    return cell;
}
function run(dst, src) { return publish(dst, 4, src) }
const dst = {cell: null}, src = {x: 1};
for (let i = 0; i < 500; i++) run(dst, src);
let captured;
Object.defineProperty(src, "x", {get() { captured = dst.cell; return 3 }});
const result = run(dst, src);
print(captured === result, result === dst.cell, result.v);
