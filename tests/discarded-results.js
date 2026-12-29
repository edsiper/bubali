// A rejected result can hide two constructions. Changing either
// prototype must make the original fresh identities visible again.
function Badge(x, y) { this.x = x; this.y = y; }
function Quote() { this.initialize.apply(this, arguments); }
Quote.prototype = {
    initialize: function () { this.details = new Badge(0, 0); },
    ok: false, actor: null, price: 0
};
function Tier(weight) { this.weight = weight; }
Tier.prototype.offer = function (k) {
    const q = new Quote();
    q.actor = this;
    const amount = this.weight * k + 3;
    if (amount > 0) {
        q.ok = true;
        q.price = amount;
        q.details = new Badge(amount, -amount);
    } else q.ok = false;
    return q;
};
function Fixed(price) { this.price = price; }
Fixed.prototype.offer = function () {
    const q = new Quote();
    q.actor = this;
    q.ok = true;
    q.price = this.price;
    return q;
};
function choose(items, k) {
    let best = new Quote();
    best.price = 50000;
    for (let i = 0; i < items.length; ++i) {
        const q = items[i].offer(k);
        if (q.ok && q.price < best.price) best = q;
    }
    return best;
}
const options = [];
for (let i = -10; i <= 5; ++i) options.push(new Tier(i));
options[1] = new Fixed(20);
function sample(items, rounds) {
    let total = 0;
    for (let i = 0; i < rounds; ++i) total += choose(items, i % 3 + 4).price;
    return total;
}
print(sample(options, 1200));

const children = [];
Object.defineProperty(Badge.prototype, "y", {
    configurable: true,
    set(y) {
        children.push(this);
        Object.defineProperty(this, "y", { value: y });
    }
});
print(sample(options, 2), children.length, children[0] === children[1], children[0].x);
delete Badge.prototype.y;
print(sample(options, 300));

const discarded = [];
Object.defineProperty(Quote.prototype, "actor", {
    configurable: true,
    set(actor) {
        discarded.push(this);
        Object.defineProperty(this, "actor", { value: actor });
    }
});
print(sample(options, 2), discarded.length, discarded[0].ok,
      discarded[0].actor === options[0], discarded[0].details === discarded[16].details);

// A throwing setter precedes any read used to compute its flag.
let reads = 0, writes = 0;
Object.defineProperty(options[0], "weight", {
    get() { ++reads; return -10; }
});
Object.defineProperty(Quote.prototype, "actor", {
    set(actor) {
        if (++writes === 1) throw "first";
        Object.defineProperty(this, "actor", { value: actor });
    }
});
try { choose(options, 4); } catch (e) { print(e, reads, writes); }
print(sample(options, 2), reads, writes);
