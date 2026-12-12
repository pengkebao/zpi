/*
 * QuickJS C shim for the Zig wrapper (src/js/quickjs.zig).
 *
 * quickjs.h defines a number of small helpers as `static inline` or macros
 * (the JS_Is* type checks, JS_NewString/Int64/Float64/Bool, JS_FreeValue,
 * JS_DupValue, JS_ToCString), so they are not linkable symbols. This file
 * re-exposes the ones the Zig wrapper uses as plain C functions. Part of the
 * Q1 vendor (MIT, same terms as quickjs itself).
 */
#include "quickjs.h"

int zpi_js_is_null(JSValue v) { return JS_IsNull(v); }
int zpi_js_is_undefined(JSValue v) { return JS_IsUndefined(v); }
int zpi_js_is_bool(JSValue v) { return JS_IsBool(v); }
int zpi_js_is_number(JSValue v) { return JS_IsNumber(v); }
int zpi_js_is_string(JSValue v) { return JS_IsString(v); }
int zpi_js_is_exception(JSValue v) { return JS_IsException(v); }
int zpi_js_is_promise(JSContext *ctx, JSValue v) { return (int)JS_PromiseState(ctx, v) >= 0; }
int zpi_js_promise_state(JSContext *ctx, JSValue v) { return (int)JS_PromiseState(ctx, v); }
int zpi_js_is_object(JSValue v) { return JS_IsObject(v); }

void zpi_js_free_value(JSContext *ctx, JSValue v) { JS_FreeValue(ctx, v); }
JSValue zpi_js_dup_value(JSContext *ctx, JSValue v) { return JS_DupValue(ctx, v); }
JSValue zpi_js_new_string(JSContext *ctx, const char *s) { return JS_NewString(ctx, s); }
JSValue zpi_js_new_int64(JSContext *ctx, int64_t v) { return JS_NewInt64(ctx, v); }
JSValue zpi_js_new_float64(JSContext *ctx, double d) { return JS_NewFloat64(ctx, d); }
JSValue zpi_js_new_bool(JSContext *ctx, int v) { return JS_NewBool(ctx, v); }
const char *zpi_js_to_cstring(JSContext *ctx, JSValue v) { return JS_ToCString(ctx, v); }
