//! Runtime ISA dispatch on x86-64: one build that runs the AVX-512, AVX2,
//! SSE, or generic kernels, whichever the CPU it runs on has.
//!
//! Zig has no per-function target attribute, so build.zig compiles this
//! package once more for each tier above the target's own ISA, as an object
//! for that tier's CPU model, and links the objects into the `utf` module.
//! Each wired public function goes through `call`: in a tier's object, `call`
//! exports the function under a name for that tier through `arch.word`; in
//! the main build, it calls through an arch.word slot to the export for the
//! best tier the CPU has, found through `arch` on its first call, or to the
//! function in place when the target's own ISA is the best. Arguments and
//! results cross as machine words under the C calling convention (`arch` owns
//! that ABI). A call costs a load and an indirect call into the object: a
//! median 0.9 ns over the kernel in place, where simdutf's dispatch costs
//! 2.6 ns (docs/slop/results/calls-20261031.md).
//!
//! build.zig turns this on for generic x86-64 targets (`-Dcpu=baseline`,
//! `x86_64_v2`, `x86_64_v3`, or a cross target with no CPU given) and leaves
//! it off for a named or native CPU, where `simd.isa` chooses at comptime as
//! before; `-Ddispatch` overrides. aarch64 always chooses at comptime.

const std = @import("std");
const assert = std.debug.assert;
const x86 = std.Target.x86;
const builtin = @import("builtin");

const arch = @import("arch");
const options = @import("dispatch_options");

const base64 = @import("base64.zig");
const bmp = @import("bmp.zig");
const convert = @import("convert.zig");
const length = @import("length.zig");
const result = @import("result.zig");
const scalar = @import("scalar.zig");
const scalar_convert = @import("scalar_convert.zig");
const simd = @import("simd.zig");
const above = simd.dispatchAbove;
const Isa = simd.Isa;
const Tier = simd.Tier;
const validate = @import("validate.zig");

/// `off`: no dispatch, `simd.isa` only. `main`: the build consumers call,
/// which dispatches. `kernel`: one tier's object, which exports. `tables`:
/// the object that defines the tables the tiers share (`shared`).
const role = std.meta.stringToEnum(enum { off, main, kernel, tables }, @tagName(options.role)).?;
/// Whether this build is a tier's object, whose kernels are each an entry
/// of their own, called out of line. There a kernel puts its long path out
/// of line too, so that the registers its loops save cost short calls
/// nothing; inline, as elsewhere, the kernel is inlined into its callers,
/// long path and all (docs/slop/results/calls-20261031.md).
pub const exported = role == .kernel;
/// The objects linked into a dispatching build.
const linked = if (role == .main) above(simd.isa) else &[_]Tier{};

/// Runs `f(args)` on the best kernels the CPU has. A public function wires
/// itself up by moving its body into a private `f` and returning
/// `dispatch.call(@src(), f, .{ args })`; `@src()` names the export, so each
/// public function must call it directly. The word ABI is `arch.word`; this
/// wrapper keeps utf's source-named symbols, shared tables, and test pin.
pub inline fn call(
    comptime src: std.lang.SourceLocation,
    comptime f: anytype,
    args: std.meta.ArgsTuple(@TypeOf(f)),
) arch.word.Return(@TypeOf(f)) {
    switch (role) {
        // The result goes through words, so it is built from scalars once:
        // returned as it is, a kernel that returns a struct from more than
        // one place writes each into its own stack slot and the caller
        // copies the chosen one with one 16-byte load, which cannot forward
        // from the narrower stores that wrote it, 5-10 ns a call
        // (docs/slop/results/dispatch-wave3-20261031.md).
        .off => return unpack(
            arch.word.Return(@TypeOf(f)),
            pack(@call(.always_inline, f, args)),
        ),
        // The tables object calls nothing.
        .tables => unreachable,
        .kernel => {
            comptime arch.word.exportEntry(
                f,
                options.prefix,
                @tagName(simd.isa),
                sourceName(src),
            );
            return @call(.always_inline, f, args);
        },
        .main => {
            const S = Slot(src, f);
            // A test that pins another tier sends the call back through
            // `resolve`, which picks the pinned one.
            if (pin and S.isa != pinned) S.slot.entry = &S.resolve;
            // One load and one indirect call, where a cached tier and a
            // jump to its call cost a load, a compare, a table load, an
            // indirect jump, and a direct call
            // (docs/slop/results/calls-20261031.md).
            return S.slot.call(args);
        },
    }
}

/// The slot `call` takes for `src`'s function: a pointer to the best tier's
/// export, which starts as `resolve`. Its first call finds the tier and
/// stores the pointer, as an ELF IFUNC would at load time; a racing first
/// call stores the same pointer. The slot and its word ABI are `arch.word`.
fn Slot(comptime src: std.lang.SourceLocation, comptime f: anytype) type {
    const F = @TypeOf(f);
    return struct {
        var slot: arch.word.Slot(F) = .{ .entry = &resolve };
        /// The tier `slot.entry` was resolved for, in pinned test builds.
        var isa: Isa = if (pin) simd.isa else undefined;

        fn resolve(
            w0: usize,
            w1: usize,
            w2: usize,
            w3: usize,
            w4: usize,
            w5: usize,
        ) callconv(.c) arch.word.Packed(arch.word.Return(F)) {
            @branchHint(.cold);
            const l = level();
            const e = pick(l);
            if (pin) isa = l;
            @atomicStore(*const arch.word.EntryFn(F), &slot.entry, e, .monotonic);
            return e(w0, w1, w2, w3, w4, w5);
        }

        fn pick(l: Isa) *const arch.word.EntryFn(F) {
            inline for (linked) |t| {
                if (l == t.isa) return @extern(*const arch.word.EntryFn(F), .{
                    .name = arch.symbol(@tagName(t.isa), options.prefix, sourceName(src)),
                    .visibility = .hidden,
                });
            }
            return arch.word.localEntry(f);
        }
    };
}

/// Whether a result crossing into a tier's object uses the tight two-word
/// form. A build with no dispatch rebuilds results in three words inside one
/// function; only a dispatched call crosses an object boundary.
const tight = role != .off;

/// utf's word result shape for `R`: `arch.word.PackedAs` with utf's `tight`
/// rule.
pub fn Packed(comptime R: type) type {
    return arch.word.PackedAs(R, tight);
}

/// Packs a result in utf's word shape, for a kernel's out-of-line helpers.
pub inline fn pack(r: anytype) Packed(@TypeOf(r)) {
    return arch.word.packAs(tight, r);
}

/// Unpacks a result in utf's word shape.
pub inline fn unpack(comptime R: type, w: Packed(R)) R {
    return arch.word.unpackAs(R, tight, w);
}

/// `value`, a table the kernels of more than one tier read, once in a
/// program. In a dispatching build the main object exports it as `name`
/// under this build's prefix when its kernels read it, and the tier objects
/// link to that copy, where the SSE and AVX2 objects had one each. The
/// tables object (build.zig) exports every such table too, weakly: the tier
/// objects keep every kernel, and so every reference, until the linker
/// drops the unreached ones, and unoptimized builds drop none, so without
/// that copy a program that reads none of the tables leaves them undefined,
/// which Zig's Mach-O linker rejects. Each copy there has a section of its
/// own, which the linker drops when the main object's copy wins or no
/// kernel reads it. On COFF, where lld-link takes a weak symbol and a
/// definition for duplicates, the tables object's copy is the only one and
/// every reference is a plain one. `value` holds no vectors, which 0.17
/// does not export, and is 16-byte aligned for the kernels' loads.
/// Elsewhere it is `value`.
pub fn shared(comptime name: []const u8, comptime value: anytype) *align(16) const @TypeOf(value) {
    const T = @TypeOf(value);
    const S = struct {
        const v: T align(16) = value;
    };
    if (role == .off) return &S.v;
    const global = options.prefix ++ "_" ++ name;
    const coff = builtin.target.ofmt == .coff;
    if (role == .tables) {
        @export(&S.v, .{ .name = global, .linkage = if (coff) .strong else .weak, .visibility = .hidden });
        return &S.v;
    }
    if (coff) return @extern(*align(16) const T, .{ .name = global, .visibility = .hidden });
    if (role == .main) {
        @export(&S.v, .{ .name = global, .visibility = .hidden });
        return &S.v;
    }
    return @extern(?*align(16) const T, .{ .name = global, .linkage = .weak, .visibility = .hidden }).?;
}

/// The part of an exported symbol that names `src`: its file, sanitized to
/// identifier characters, and its function name. `arch.symbol` adds the
/// prefix and tier id.
fn sourceName(comptime src: std.lang.SourceLocation) [:0]const u8 {
    comptime {
        var file: []const u8 = src.file;
        if (std.mem.endsWith(u8, file, ".zig")) file = file[0 .. file.len - 4];
        var name: [file.len]u8 = undefined;
        for (&name, file) |*c, s| c.* = if (std.ascii.isAlphanumeric(s)) s else '_';
        const n = name;
        return n ++ "_" ++ src.fn_name;
    }
}

// A safety panic in a tier's object goes to the main build's panic handler,
// which is the program's, so the objects carry no panic machinery of their
// own. This file is each object's root. Only modes with safety checks have
// such panics, so only they export the entry: exported, it would link the
// handler, and with it std's stack-trace and DWARF code, into every
// ReleaseFast program, about 170 KB.
pub const panic = std.debug.FullPanic(forwardPanic);

fn forwardPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    const PanicFn = fn ([*]const u8, usize, usize) callconv(.c) noreturn;
    const main = @extern(*const PanicFn, .{ .name = options.prefix ++ "_panic", .visibility = .hidden });
    main(msg.ptr, msg.len, ret_addr orelse @returnAddress());
}

fn panicEntry(ptr: [*]const u8, len: usize, ret_addr: usize) callconv(.c) noreturn {
    std.lang.panic.call(ptr[0..len], ret_addr);
}

comptime {
    switch (role) {
        .off => {},
        .main => if (std.debug.runtime_safety) {
            @export(&panicEntry, .{ .name = options.prefix ++ "_panic", .visibility = .hidden });
        },
        // Every public function, so each `call` in them exports.
        .kernel => {
            referenceAll(base64);
            referenceAll(bmp);
            referenceAll(convert);
            referenceAll(length);
            referenceAll(result.BmpResult);
            referenceAll(result.ConvertResult);
            referenceAll(result.Result);
            referenceAll(scalar);
            referenceAll(scalar_convert);
            referenceAll(validate);
            _ = &kernelIsa;
        },
        .tables => _ = bmp.shared_tables,
    }
}

fn referenceAll(comptime T: type) void {
    inline for (comptime @typeInfo(T).@"struct".decl_names) |name| {
        const x = @field(T, name);
        switch (@typeInfo(@TypeOf(x))) {
            .@"fn" => |info| if (!info.is_generic) {
                _ = &x;
            },
            .type => if (@typeInfo(x) == .@"struct" and x != T) referenceAll(x),
            else => {},
        }
    }
}

/// The best tier this CPU has among the linked ones, found on the first
/// call. Stored as the tag plus one, so zero means not yet.
var cached: std.atomic.Value(u8) = .init(0);

/// In this repository's own test builds (`dispatch_options.pin`), the tier
/// every call takes: the target's own ISA unless a test sets it, so the
/// tests at each `-Dcpu` check that level's kernels, and `forEachLevel`
/// runs a test once per tier.
var pinned: Isa = simd.isa;
const pin = builtin.is_test and options.pin;

/// The ISA calls dispatch to.
pub inline fn level() Isa {
    if (pin) return pinned;
    const c = cached.load(.monotonic);
    if (c != 0) return @fromBackingInt(@intCast(c - 1));
    return init();
}

noinline fn init() Isa {
    @branchHint(.cold);
    const l = best(detect());
    cached.store(@backingInt(l) + 1, .monotonic);
    return l;
}

/// The best linked tier `cpu` supports, else the target's own ISA.
fn best(features: std.Target.Cpu.Feature.Set) Isa {
    inline for (linked) |t| {
        if (supports(features, t)) return t.isa;
    }
    return simd.isa;
}

fn supports(features: std.Target.Cpu.Feature.Set, t: Tier) bool {
    for (t.need) |f| {
        if (!x86.featureSetHas(features, f)) return false;
    }
    return true;
}

/// The features of the CPU this runs on that any tier needs, from arch's
/// cached CPUID and XCR0 facts, with the AVX and AVX-512 ones only where the
/// OS saves their registers.
fn detect() std.Target.Cpu.Feature.Set {
    return if (builtin.cpu.arch == .x86_64) arch.x86_64.detect().features else .empty;
}

/// Runs `f(args)` once for the target's own ISA and once for each linked
/// tier this CPU has, with every dispatched call taking that tier. For tests
/// of wired functions, so one test build checks every kernel through the
/// path consumers call.
pub fn forEachLevel(comptime f: anytype, args: anytype) !void {
    comptime assert(pin);
    defer pinned = simd.isa;
    const cpu = detect();
    pinned = simd.isa;
    try @call(.auto, f, args);
    inline for (linked) |t| {
        if (supports(cpu, t)) {
            pinned = t.isa;
            try @call(.auto, f, args);
        }
    }
}

/// The ISA of the kernels a dispatched call runs, read inside them.
fn kernelIsa() Isa {
    return call(@src(), isaHere, .{});
}

fn isaHere() Isa {
    return simd.isa;
}

const testing = std.testing;

test "detect agrees with std's CPU detection" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const native = (try std.zig.system.resolveTargetQuery(testing.io, .{})).cpu;
    const cpu = detect();
    for (simd.tiers) |t| try testing.expectEqual(supports(native.features, t), supports(cpu, t));
    try testing.expectEqual(best(native.features), best(cpu));
}

test "above lists the tiers better than a build's own ISA" {
    try testing.expectEqual(3, above(.generic).len);
    try testing.expectEqual(2, above(.sse).len);
    try testing.expectEqual(Isa.avx2, above(.sse)[0 + 1].isa);
    try testing.expectEqual(1, above(.avx2).len);
    try testing.expectEqual(0, above(.avx512).len);
    try testing.expectEqual(0, above(.neon).len);
}

var levels_run: usize = 0;

fn checkKernelIsa() !void {
    try testing.expectEqual(level(), kernelIsa());
    levels_run += 1;
}

test "each tier's calls run that tier's kernels" {
    levels_run = 0;
    try forEachLevel(checkKernelIsa, .{});
    const cpu = detect();
    var want: usize = 1;
    for (linked) |t| want += @intFromBool(supports(cpu, t));
    try testing.expectEqual(want, levels_run);
}

fn checkUtf8(bytes: []const u8) !void {
    const want = scalar.validateUtf8(bytes);
    try testing.expectEqual(want, validate.utf8WithErrors(bytes));
    try testing.expectEqual(want.err == .none, validate.utf8(bytes));
}

fn utf8Cases() !void {
    // Each error kind at every position in and across blocks and at the end,
    // after ASCII and after multibyte text.
    const errors = [_][]const u8{
        "\xf8",     "\xc3",         "\xe2\x82",         "\x80",
        "\xc0\x80", "\xe0\x9f\xbf", "\xf4\x90\x80\x80", "\xed\xa0\x80",
    };
    const fill = [_][]const u8{ "a", "\xc3\xa9", "\xe4\xb8\xad", "\xf0\x9f\x98\x80" };
    var buf: [5 * 64 + 20]u8 = undefined;
    for (fill) |text| {
        for (0..buf.len - 8) |len| {
            var j: usize = 0;
            while (j + text.len <= len) : (j += text.len) @memcpy(buf[j..][0..text.len], text);
            @memset(buf[j..len], 'b');
            try checkUtf8(buf[0..len]);
            for (errors) |e| {
                if (len + e.len > buf.len) continue;
                @memcpy(buf[len..][0..e.len], e);
                try checkUtf8(buf[0 .. len + e.len]);
                @memset(buf[len + e.len ..], 'c');
                try checkUtf8(buf[0..@min(buf.len, len + e.len + 70)]);
            }
        }
    }
}

test "validate.utf8 and utf8WithErrors match scalar on every tier" {
    try forEachLevel(utf8Cases, .{});
}
