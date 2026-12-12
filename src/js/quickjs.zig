//! Q1 — QuickJS thin wrapper (vendor in src/js/vendor/quickjs, MIT).
//!
//! Scheme A (PLAN.md 2026-12-11): the ONLY vendored C in the project. It
//! powers codemode (Q2/Q3) — a sandboxed JS runtime whose only capability
//! is calling injected tools. The wrapper stays deliberately thin:
//!
//!   * one JSRuntime + JSContext per sandbox
//!   * eval of a source string (script or module)
//!   * promise/job pumping (JS_ExecutePendingJob) so `await` works
//!   * JSValue <-> Zig string/bool/null/number bridges
//!
//! What it does NOT do yet (Q2/Q3): tool injection, the codemode globals
//! (tools/text/image/console/store/api/ALL_TOOLS), the lockdown, and the
//! extension runtime.
const std = @import("std");
const testing = std.testing;

// ---- C ABI (mirrors vendor/quickjs/quickjs.h) -----------------------------
// JSValue is a uint64_t in this QuickJS version (tag in the low/high bits
// depending on NaN-boxing); pass it by value as u64.

const JSRuntime = opaque {};
const JSContext = opaque {};
const JSValue = u64;

    pub extern "c" fn JS_NewRuntime() ?*JSRuntime;
    pub extern "c" fn JS_FreeRuntime(rt: ?*JSRuntime) void;
    pub extern "c" fn JS_NewContext(rt: ?*JSRuntime) ?*JSContext;
    pub extern "c" fn JS_FreeContext(ctx: ?*JSContext) void;
    pub extern "c" fn JS_GetRuntime(ctx: ?*JSContext) ?*JSRuntime;
    pub extern "c" fn JS_Eval(ctx: ?*JSContext, input: [*]const u8, input_len: usize, filename: [*:0]const u8, eval_flags: c_int) JSValue;
    pub extern "c" fn zpi_js_free_value(ctx: ?*JSContext, v: JSValue) void;
    pub extern "c" fn zpi_js_dup_value(ctx: ?*JSContext, v: JSValue) JSValue;
    pub extern "c" fn zpi_js_is_null(v: JSValue) c_int;
    pub extern "c" fn zpi_js_is_undefined(v: JSValue) c_int;
    pub extern "c" fn zpi_js_is_bool(v: JSValue) c_int;
    pub extern "c" fn zpi_js_is_number(v: JSValue) c_int;
    pub extern "c" fn zpi_js_is_string(v: JSValue) c_int;
    pub extern "c" fn zpi_js_is_exception(v: JSValue) c_int;
    pub extern "c" fn zpi_js_is_promise(ctx: ?*JSContext, v: JSValue) c_int;
    pub extern "c" fn zpi_js_promise_state(ctx: ?*JSContext, v: JSValue) c_int;
    pub extern "c" fn JS_IsFunction(ctx: ?*JSContext, v: JSValue) c_int;
    pub extern "c" fn JS_ToBool(ctx: ?*JSContext, v: JSValue) c_int;
    pub extern "c" fn JS_ToInt64(ctx: ?*JSContext, pval: *i64, v: JSValue) c_int;
    pub extern "c" fn JS_ToFloat64(ctx: ?*JSContext, pval: *f64, v: JSValue) c_int;
    pub extern "c" fn JS_ToString(ctx: ?*JSContext, v: JSValue) JSValue;
    pub extern "c" fn JS_GetException(ctx: ?*JSContext) JSValue;
    pub extern "c" fn JS_PromiseResult(ctx: ?*JSContext, promise: JSValue) JSValue;
    pub extern "c" fn JS_ExecutePendingJob(rt: ?*JSRuntime, pctx: ?*?*JSContext) c_int;
    pub extern "c" fn JS_GetGlobalObject(ctx: ?*JSContext) JSValue;
    pub extern "c" fn JS_NewObject(ctx: ?*JSContext) JSValue;
    pub extern "c" fn JS_SetPropertyStr(ctx: ?*JSContext, this_obj: JSValue, prop: [*:0]const u8, v: JSValue) c_int;
    pub extern "c" fn JS_GetPropertyStr(ctx: ?*JSContext, this_obj: JSValue, prop: [*:0]const u8) JSValue;
    pub extern "c" fn zpi_js_new_string(ctx: ?*JSContext, str1: [*:0]const u8) JSValue;
    pub extern "c" fn zpi_js_new_int64(ctx: ?*JSContext, v: i64) JSValue;
    pub extern "c" fn zpi_js_new_float64(ctx: ?*JSContext, d: f64) JSValue;
    pub extern "c" fn zpi_js_new_bool(ctx: ?*JSContext, v: c_int) JSValue;
    pub extern "c" fn zpi_js_to_cstring(ctx: ?*JSContext, v: JSValue) [*c]const u8;
    pub extern "c" fn JS_FreeCString(ctx: ?*JSContext, str: [*c]const u8) void;

// eval_flags (quickjs.h)
pub const JSEvalTypeGlobal: c_int = 0 << 0;
const JS_EVAL_TYPE_MODULE: c_int = 1 << 0;
const JS_EVAL_FLAG_STRICT: c_int = 1 << 3;
// JSPromiseStateEnum (quickjs.h)
const JS_PROMISE_PENDING: c_int = 0;
const JS_PROMISE_FULFILLED: c_int = 1;
const JS_PROMISE_REJECTED: c_int = 2;

pub const Error = error{
    InitFailed,
    EvalError, // compile or runtime (script threw)
    NotAString,
    OutOfMemory,
};

/// One sandbox. Owns a JSRuntime + JSContext; free() releases both.
pub const Sandbox = struct {
    rt: ?*JSRuntime,
    ctx: ?*JSContext,

    pub fn init(alloc: std.mem.Allocator) Error!Sandbox {
        _ = alloc; // result strings are allocated by the caller's allocator
        const rt = JS_NewRuntime() orelse return Error.InitFailed;
        const ctx = JS_NewContext(rt) orelse {
            JS_FreeRuntime(rt);
            return Error.InitFailed;
        };
        return Sandbox{ .rt = rt, .ctx = ctx };
    }

    pub fn deinit(self: Sandbox) void {
        JS_FreeContext(self.ctx);
        JS_FreeRuntime(self.rt);
    }

    /// Evaluate a script (or module) and bridge the result into Zig. If the
    /// result is a promise, pending jobs are pumped until it settles (bounded
    /// by `max_jobs` so a runaway script can't spin the event loop forever —
    /// codemode adds a wall-clock deadline on top in Q2).
    pub fn eval(self: *Sandbox, alloc: std.mem.Allocator, source: []const u8, filename: []const u8, module: bool) Error!Value {
        const ctx = self.ctx.?;
        const fn_name = try self.nul(alloc, filename);
        defer alloc.free(fn_name);
        const flags = if (module) JS_EVAL_TYPE_MODULE | JS_EVAL_FLAG_STRICT else JSEvalTypeGlobal;
        var v = JS_Eval(ctx, source.ptr, source.len, @ptrCast(fn_name.ptr), flags);
        if (zpi_js_is_exception(v) != 0) {
            const ex = JS_GetException(ctx);
            const diag = self.valueToZig(alloc, ex) catch Value{ .undefined = {} };
            if (diag == .str) alloc.free(diag.str);
            zpi_js_free_value(ctx, ex);
            zpi_js_free_value(ctx, v);
            return Error.EvalError;
        }
        if (zpi_js_is_promise(ctx, v) == 1) {
            const rt = self.rt.?;
            var settled: usize = 0;
            while (settled < 100_000) : (settled += 1) {
                var job_ctx: ?*JSContext = null;
                const r = JS_ExecutePendingJob(rt, &job_ctx);
                if (r <= 0) break; // 0: no more jobs; <0: job threw (exception on ctx)
            }
            const state = zpi_js_promise_state(ctx, v);
            const res = JS_PromiseResult(ctx, v);
            zpi_js_free_value(ctx, v);
            if (state == JS_PROMISE_REJECTED or zpi_js_is_exception(res) != 0) {
                // Rejected: the result is the rejection reason (an Error).
                const reason = if (zpi_js_is_exception(res) != 0) JS_GetException(ctx) else res;
                const diag = self.valueToZig(alloc, reason) catch Value{ .undefined = {} };
                if (diag == .str) alloc.free(diag.str);
                if (zpi_js_is_exception(res) != 0) zpi_js_free_value(ctx, reason) else zpi_js_free_value(ctx, res);
                return Error.EvalError;
            }
            v = res;
        }
        const out = try self.valueToZig(alloc, v);
        zpi_js_free_value(ctx, v);
        return out;
    }

    /// Bridge a JSValue into a Zig-owned Value. null/undefined/bool/int/
    /// float/string map 1:1; anything else degrades to its String() form
    /// (Q2 injects a JSON global and prefers it for plain objects).
    fn valueToZig(self: *Sandbox, alloc: std.mem.Allocator, v: JSValue) Error!Value {
        const ctx = self.ctx.?;
        if (zpi_js_is_null(v) != 0) return .{ .null = {} };
        if (zpi_js_is_undefined(v) != 0) return .{ .undefined = {} };
        if (zpi_js_is_bool(v) != 0) return .{ .bool = (JS_ToBool(ctx, v) != 0) };
        if (zpi_js_is_number(v) != 0) {
            var d: f64 = 0;
            if (JS_ToFloat64(ctx, &d, v) == 0) {
                if (d == @floor(d) and @abs(d) <= 9_223_372_036_854_775_808.0) {
                    return .{ .int = @as(i64, @intFromFloat(d)) };
                }
                return .{.float = d};
            }
        }
        if (zpi_js_is_string(v) != 0) {
            const s = try self.zigStringFromJs(alloc, v);
            return .{.str = s};
        }
        const s = JS_ToString(ctx, v);
        if (zpi_js_is_exception(s) != 0) return Error.EvalError;
        defer zpi_js_free_value(ctx, s);
        return .{ .str = try self.zigStringFromJs(alloc, s) };
    }

    fn zigStringFromJs(self: *Sandbox, alloc: std.mem.Allocator, v: JSValue) Error![]u8 {
        const ctx = self.ctx.?;
        const cstr = zpi_js_to_cstring(ctx, v);
        if (cstr == null) return Error.OutOfMemory;
        defer JS_FreeCString(ctx, cstr);
        var len: usize = 0;
        while (cstr[len] != 0) len += 1;
        return alloc.dupe(u8, cstr[0..len]);
    }

    /// Expose a Zig string as a global.
    pub fn setStringGlobal(self: *Sandbox, alloc: std.mem.Allocator, name: []const u8, value: []const u8) Error!void {
        const ctx = self.ctx.?;
        const n = try self.nul(alloc, name);
        defer alloc.free(n);
        const val = try self.nul(alloc, value);
        const v = zpi_js_new_string(ctx, @ptrCast(val.ptr));
        alloc.free(val);
        const g = JS_GetGlobalObject(ctx);
        defer zpi_js_free_value(ctx, g);
        if (JS_SetPropertyStr(ctx, g, @ptrCast(n.ptr), v) < 0) {
            zpi_js_free_value(ctx, v);
            return Error.EvalError;
        }
        // JS_SetPropertyStr takes ownership of v on success.
    }

    /// Expose an i64 as a global.
    pub fn setIntGlobal(self: *Sandbox, alloc: std.mem.Allocator, name: []const u8, value: i64) Error!void {
        const ctx = self.ctx.?;
        const n = try self.nul(alloc, name);
        defer alloc.free(n);
        const v = zpi_js_new_int64(ctx, value);
        const g = JS_GetGlobalObject(ctx);
        defer zpi_js_free_value(ctx, g);
        if (JS_SetPropertyStr(ctx, g, @ptrCast(n.ptr), v) < 0) {
            zpi_js_free_value(ctx, v);
            return Error.EvalError;
        }
        // JS_SetPropertyStr takes ownership of v on success.
    }

    /// NUL-terminated copy of `s` (the C API requires it). Caller frees.
    fn nul(self: *Sandbox, alloc: std.mem.Allocator, s: []const u8) Error![]u8 {
        _ = self;
        var out = try alloc.alloc(u8, s.len + 1);
        @memcpy(out, s);
        out[s.len] = 0;
        return out;
    }
};

/// A JS value bridged into Zig memory. Strings are alloc-owned (free with the
/// same allocator); scalars are not.
pub const Value = union(enum) {
    null,
    undefined,
    bool: bool,
    int: i64,
    float: f64,
    str: []u8,

    pub fn isNull(self: Value) bool {
        return switch (self) {
            .null, .undefined => true,
            else => false,
        };
    }

    /// Plain rendering for diagnostics (not full JSON; Q2 gets real JSON
    /// from the engine).
    pub fn render(self: Value, alloc: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .null => try alloc.dupe(u8, "null"),
            .undefined => try alloc.dupe(u8, "undefined"),
            .bool => |b| if (b) try alloc.dupe(u8, "true") else try alloc.dupe(u8, "false"),
            .int => |i| try std.fmt.allocPrint(alloc, "{d}", .{i}),
            .float => |f| try std.fmt.allocPrint(alloc, "{d}", .{f}),
            .str => |s| try alloc.dupe(u8, s),
        };
    }
};

test "eval arithmetic" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    const v = try sb.eval(testing.allocator, "1 + 2 * 3", "<test>", false);
    try testing.expectEqual(Value{ .int = 7 }, v);
}

test "eval string" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    const v = try sb.eval(testing.allocator, "\"a\" + \"b\"", "<test>", false);
    defer if (v == .str) testing.allocator.free(v.str);
    try testing.expectEqualStrings("ab", v.str);
}

test "eval null / bool / float" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    try testing.expectEqual(Value{ .null = {} }, try sb.eval(testing.allocator, "null", "<t>", false));
    try testing.expectEqual(Value{ .bool = true }, try sb.eval(testing.allocator, "1 < 2", "<t>", false));
    try testing.expectEqual(Value{ .float = 1.5 }, try sb.eval(testing.allocator, "1.5", "<t>", false));
}

test "eval object degrades to string form" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    const v = try sb.eval(testing.allocator, "({x: 1})", "<t>", false);
    defer if (v == .str) testing.allocator.free(v.str);
    try testing.expectEqualStrings("[object Object]", v.str);
}

test "eval throw is an error" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    try testing.expectError(Error.EvalError, sb.eval(testing.allocator, "throw new Error('boom')", "<t>", false));
}

test "eval syntax error is an error" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    try testing.expectError(Error.EvalError, sb.eval(testing.allocator, "let = ", "<t>", false));
}

test "async promise resolves via job pump" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    const v = try sb.eval(testing.allocator,
        \\(async () => {
        \\  const x = await Promise.resolve(41);
        \\  return x + 1;
        \\})()
    , "<t>", false);
    try testing.expectEqual(Value{ .int = 42 }, v);
}

test "async rejection is an error" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    try testing.expectError(Error.EvalError, sb.eval(testing.allocator,
        \\(async () => {
        \\  await Promise.reject(new Error('nope'));
        \\})()
    , "<t>", false));
}

test "globals can be set from Zig" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    try sb.setStringGlobal(testing.allocator, "hello", "world");
    try sb.setIntGlobal(testing.allocator, "n", 99);
    const v = try sb.eval(testing.allocator, "hello + '-' + n", "<t>", false);
    defer if (v == .str) testing.allocator.free(v.str);
    try testing.expectEqualStrings("world-99", v.str);
}

test "module eval" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    // ES modules have no completion value; verify the body ran by side effect.
    const init_val = try sb.eval(testing.allocator, "globalThis.fromModule = 21 * 2;", "<t.mjs>", true);
    if (init_val == .str) testing.allocator.free(init_val.str);
    const v = try sb.eval(testing.allocator, "fromModule", "<t>", false);
    try testing.expectEqual(Value{ .int = 42 }, v);
}

test "sandbox isolation: two sandboxes don't share globals" {
    var a = try Sandbox.init(testing.allocator);
    defer a.deinit();
    var b = try Sandbox.init(testing.allocator);
    defer b.deinit();
    try a.setStringGlobal(testing.allocator, "secret", "a-only");
    const va = try a.eval(testing.allocator, "typeof secret", "<t>", false);
    defer if (va == .str) testing.allocator.free(va.str);
    try testing.expectEqualStrings("string", va.str);
    const vb = try b.eval(testing.allocator, "typeof secret", "<t>", false);
    defer if (vb == .str) testing.allocator.free(vb.str);
    try testing.expectEqualStrings("undefined", vb.str);
}

test "large int64 round-trip" {
    var sb = try Sandbox.init(testing.allocator);
    defer sb.deinit();
    try sb.setIntGlobal(testing.allocator, "big", 4_000_000_000);
    const v = try sb.eval(testing.allocator, "big", "<t>", false);
    try testing.expectEqual(Value{ .int = 4_000_000_000 }, v);
}

test "value render" {
    const a = testing.allocator;
    var r: []u8 = try (Value{ .null = {} }).render(a);
    try testing.expectEqualStrings("null", r);
    a.free(r);
    r = try (Value{ .bool = true }).render(a);
    try testing.expectEqualStrings("true", r);
    a.free(r);
    r = try (Value{ .int = 42 }).render(a);
    try testing.expectEqualStrings("42", r);
    a.free(r);
}
