function scaled(factor) {
    return (_, context) => {
        context.metadata[context.name] = factor;
        return value => value * factor;
    };
}

function bound(method, context) {
    context.addInitializer(function () {
        this[context.name] = method.bind(this);
    });
}

class Distance {
    @scaled(1000) meters = 2.5;
    accessor unit = "m";

    @bound
    display() {
        return `${this.meters} ${this.unit}`;
    }
}

const distance = new Distance();
const display = distance.display;
console.log(display(), Distance[Symbol.metadata].meters);
