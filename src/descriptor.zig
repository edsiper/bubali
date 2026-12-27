//! JavaScript property descriptors distinguish absent fields from explicit
//! undefined. Keep that distinction until definition, including across a
//! Proxy defineProperty trap, which must see only the fields supplied.
const diag = @import("diagnostics.zig");
const rt = @import("vm.zig");
const VM = rt.Engine;
const Error = rt.Error;
const V = @import("value.zig").Value;
const Descriptor = @import("heap.zig").Descriptor;
const objects = @import("objects.zig");
const ops = @import("operations.zig");

pub const Partial = struct {
    value: ?V = null,
    writable: ?bool = null,
    get: ?V = null,
    set: ?V = null,
    enumerable: ?bool = null,
    configurable: ?bool = null,

    pub fn parse(vm: *VM, obj: V) Error!Partial {
        if (!obj.isObject()) return vm.typeError("Property description must be an object");
        var d = Partial{};
        if (try objects.has(vm, obj, "enumerable")) d.enumerable = ops.truthy(try vm.get(obj, "enumerable"));
        if (try objects.has(vm, obj, "configurable")) d.configurable = ops.truthy(try vm.get(obj, "configurable"));
        if (try objects.has(vm, obj, "value")) d.value = try vm.get(obj, "value");
        if (try objects.has(vm, obj, "writable")) d.writable = ops.truthy(try vm.get(obj, "writable"));
        if (try objects.has(vm, obj, "get")) {
            const method = try vm.get(obj, "get");
            if (!method.is(V.undef) and !ops.callable(method)) return if (vm.options.dialect.d8) diag.typeError(vm, &.{ "Getter must be a function: ", try diag.valueText(vm, method) }) else vm.typeError("Getter must be a function");
            d.get = method;
        }
        if (try objects.has(vm, obj, "set")) {
            const method = try vm.get(obj, "set");
            if (!method.is(V.undef) and !ops.callable(method)) return if (vm.options.dialect.d8) diag.typeError(vm, &.{ "Setter must be a function: ", try diag.valueText(vm, method) }) else vm.typeError("Setter must be a function");
            d.set = method;
        }
        if (d.isAccessor() and d.isData()) return if (vm.options.dialect.d8) diag.typeError(vm, &.{ "Invalid property descriptor. Cannot both specify accessors and a value or writable attribute, ", try diag.valueText(vm, obj) }) else vm.typeError("Invalid property descriptor");
        return d;
    }
    pub fn from(d: Descriptor) Partial {
        var result = Partial{ .enumerable = d.enumerable, .configurable = d.configurable };
        if (d.accessor) {
            result.get = d.get;
            result.set = d.set;
        } else {
            result.value = d.value;
            result.writable = d.writable;
        }
        return result;
    }
    pub fn isData(d: Partial) bool {
        return d.value != null or d.writable != null;
    }
    pub fn isAccessor(d: Partial) bool {
        return d.get != null or d.set != null;
    }
    pub fn complete(d: Partial, old: ?Descriptor, symbol: V) Descriptor {
        var result = old orelse Descriptor.constant(V.undef);
        result.symbol = symbol;
        if (d.configurable) |v| result.configurable = v;
        if (d.enumerable) |v| result.enumerable = v;
        if (d.isAccessor()) {
            result.accessor = true;
            result.writable = false;
            result.value = V.undef;
            if (d.get) |v| result.get = v;
            if (d.set) |v| result.set = v;
        } else if (d.isData()) {
            result.accessor = false;
            result.get = V.undef;
            result.set = V.undef;
            if (d.writable) |v| result.writable = v;
            if (d.value) |v| result.value = v;
        }
        return result;
    }
    pub fn object(d: Partial, vm: *VM) Error!V {
        const obj = try vm.object(.object, .ordinary);
        if (d.value) |v| try vm.put(obj, "value", v);
        if (d.writable) |v| try vm.put(obj, "writable", V.boolean(v));
        if (d.get) |v| try vm.put(obj, "get", v);
        if (d.set) |v| try vm.put(obj, "set", v);
        if (d.enumerable) |v| try vm.put(obj, "enumerable", V.boolean(v));
        if (d.configurable) |v| try vm.put(obj, "configurable", V.boolean(v));
        return obj;
    }
};

pub fn compatible(old: Descriptor, desc: Descriptor) bool {
    if (old.configurable) return true;
    if (desc.configurable or desc.enumerable != old.enumerable or desc.accessor != old.accessor) return false;
    if (old.accessor) return ops.sameValue(desc.get, old.get) and ops.sameValue(desc.set, old.set);
    return old.writable or (!desc.writable and ops.sameValue(desc.value, old.value));
}
