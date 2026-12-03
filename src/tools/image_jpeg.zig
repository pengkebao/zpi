//! JPEG decode / encode, std-only.
//!
//! Encode: baseline DCT, 4:4:4 (no chroma subsampling — crisp text in
//! screenshots), standard Annex-K Huffman tables, quality via the Annex-K
//! quantization tables scaled with libjpeg's formula. RGBA input; alpha is
//! dropped (composited over white, so transparent areas do not turn black).
//!
//! Decode: baseline + progressive, huffman, IDCT, YCbCr→RGB; gray / YCbCr /
//! CMYK / YCCK; 4:4:4, 4:2:2, 4:2:0, 4:1:1, 4:4:0; restart markers.

const std = @import("std");
const resize = @import("image_resize.zig");

const Image = resize.Image;
const Error = resize.Error;

// ── encode ───────────────────────────────────────────────────────────

// Standard luminance quantization table (Annex K, natural order not needed:
// we keep zig-zag order to emit it directly).
const q_lum_zigzag = [64]u16{
    16, 11, 10, 16, 24,  40,  51,  61,
    12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,
    14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,
    24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101,
    72, 92, 95, 98, 112, 100, 103, 99,
};
const q_chr_zigzag = [64]u16{
    17, 18, 24, 47, 99, 99, 99, 99,
    18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99,
};

// jpeg_natural_order (libjpeg jutils.c): zig-zag index → natural (row-major)
// index. The inverse (natural → zig-zag) is `zigzag_inv`.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10,
    17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34,
    27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36,
    29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46,
    53, 60, 61, 54, 47, 55, 62, 63,
};
const zigzag_inv = blk: {
    @setEvalBranchQuota(10000);
    var inv: [64]u8 = undefined;
    for (zigzag, 0..) |nat, zz| inv[nat] = @intCast(zz);
    break :blk inv;
};

// Standard Huffman tables (Annex K). Bits counts (16) + values.
const dc_lum_bits = [16]u8{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 };
const dc_lum_vals = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const dc_chr_bits = [16]u8{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 };
const dc_chr_vals = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
const ac_lum_bits = [16]u8{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d };
const ac_lum_vals = [_]u8{
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
    0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
    0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
    0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
    0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
    0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
};
const ac_chr_bits = [16]u8{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 };
const ac_chr_vals = [_]u8{
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
    0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
    0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
    0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
    0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
    0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
};

/// Derived Huffman code table: for each symbol, (code, length).
const HuffTable = struct {
    code: [256]u16 = @splat(0),
    len: [256]u8 = @splat(0),
    /// Fast lookup: code lengths sorted; built via the canonical algorithm.
    fn build(bits: *const [16]u8, vals: []const u8) HuffTable {
        var t = HuffTable{};
        var code: u16 = 0;
        var k: usize = 0;
        for (0..16) |l| {
            const n = bits[l];
            var i: usize = 0;
            while (i < n) : (i += 1) {
                if (k >= vals.len) break;
                t.len[vals[k]] = @intCast(l + 1);
                t.code[vals[k]] = code;
                code += 1;
                k += 1;
            }
            code <<= 1;
        }
        return t;
    }
};

const EncTables = struct {
    dc_lum: HuffTable,
    ac_lum: HuffTable,
    dc_chr: HuffTable,
    ac_chr: HuffTable,
};
var enc_tables: EncTables = undefined;
var enc_tables_init = false;

fn getTables() *const EncTables {
    if (!enc_tables_init) {
        enc_tables = .{
            .dc_lum = HuffTable.build(&dc_lum_bits, &dc_lum_vals),
            .ac_lum = HuffTable.build(&ac_lum_bits, &ac_lum_vals),
            .dc_chr = HuffTable.build(&dc_chr_bits, &dc_chr_vals),
            .ac_chr = HuffTable.build(&ac_chr_bits, &ac_chr_vals),
        };
        enc_tables_init = true;
    }
    return &enc_tables;
}

/// Scale the Annex-K quantization table for `quality` (libjpeg formula) and
/// reorder it from zig-zag to natural order. `dst` is indexed by NATURAL
/// position afterwards (fdctQuant works in natural order).
fn scaleQ(dst: *[64]u16, base_zz: *const [64]u16, quality: u8) void {
    const q: i32 = @intCast(@min(100, quality));
    const scale: i32 = if (q < 50) 5000 / @max(1, q) else 200 - q * 2;
    for (0..64) |zz| {
        const v = @divTrunc(@as(i32, base_zz[zz]) * scale + 50, 100);
        dst[zigzag[zz]] = @intCast(@min(255, @max(1, v)));
    }
}

/// Bit writer (MSB-first) with JPEG byte stuffing (0xFF → 0xFF 0x00).
const BitWriter = struct {
    out: *std.Io.Writer,
    acc: u32 = 0,
    nbits: u5 = 0,

    fn put(self: *BitWriter, code: u32, len: u5) Error!void {
        self.acc = (self.acc << len) | (code & ((@as(u32, 1) << len) - 1));
        self.nbits += len;
        while (self.nbits >= 8) {
            const b: u8 = @intCast((self.acc >> (self.nbits - 8)) & 0xFF);
            self.out.writeAll(&[_]u8{b}) catch return error.OutOfMemory;
            if (b == 0xFF) self.out.writeAll(&[_]u8{0}) catch return error.OutOfMemory;
            self.nbits -= 8;
        }
        self.acc &= (@as(u32, 1) << self.nbits) - 1;
    }

    fn flush(self: *BitWriter) Error!void {
        if (self.nbits > 0) {
            const pad: u5 = 8 - self.nbits;
            try self.put((@as(u32, 1) << pad) - 1, pad);
        }
    }
};

/// Forward DCT of one 8x8 block (values level-shifted by -128), output in
/// zig-zag order, scaled by the quantization table in place.
fn fdctQuant(src: *const [64]f32, q: *const [64]u16, out: *[64]i32) void {
    // AAN-style float DCT (straightforward separable formulation).
    var tmp: [64]f32 = undefined;
    // Rows: 1-D DCT along x.
    for (0..8) |y| {
        for (0..8) |u| {
            var s: f32 = 0;
            for (0..8) |x| s += src[y * 8 + x] * cosTable[u][x];
            tmp[y * 8 + u] = s * (if (u == 0) @as(f32, 0.35355339) else @as(f32, 0.5)); // 1/sqrt(2) for DC, else 1/2
        }
    }
    // Cols: 1-D DCT along y, then quantize into zig-zag order.
    for (0..8) |u| {
        for (0..8) |v| {
            var s: f32 = 0;
            for (0..8) |y| s += tmp[y * 8 + u] * cosTable[v][y];
            s *= (if (v == 0) @as(f32, 0.35355339) else @as(f32, 0.5));
            const nat = v * 8 + u;
            out[zigzag_inv[nat]] = @intFromFloat(@round(s / @as(f32, q[nat])));
        }
    }
}

/// cos((2x+1)uπ/16) for u,x in 0..8.
const cosTable = blk: {
    @setEvalBranchQuota(10000);
    var t: [8][8]f32 = undefined;
    for (0..8) |u| {
        for (0..8) |x| {
            t[u][x] = @cos((2.0 * @as(f32, @floatFromInt(x)) + 1.0) * @as(f32, @floatFromInt(u)) * std.math.pi / 16.0);
        }
    }
    break :blk t;
};

const Category = struct { bits: u5, mask: u32 };

/// Magnitude category (number of bits) for a DC/AC coefficient value.
fn category(v: i32) u5 {
    const av: u32 = @abs(v);
    return @intCast(32 - @clz(av));
}

fn putCoeff(bw: *BitWriter, t: *const HuffTable, sym: u8, v: i32) Error!void {
    const l = t.len[sym];
    if (l == 0) return error.Corrupt;
    try bw.put(t.code[sym], @intCast(l));
    const bits = category(v);
    if (bits > 0) {
        // JPEG stores the value's one's-complement form when negative.
        const uv: u32 = if (v < 0) @as(u32, @intCast(-v)) ^ ((@as(u32, 1) << bits) - 1) else @intCast(v);
        try bw.put(uv, bits);
    }
}

/// Encode RGBA `img` as baseline JPEG at `quality` (1..100).
pub fn encode(alloc: std.mem.Allocator, img: Image, quality: u8) Error![]u8 {
    const w: usize = img.width;
    const h: usize = img.height;
    if (w == 0 or h == 0) return error.Corrupt;
    const T = getTables();

    // Quantization tables.
    var ql: [64]u16 = undefined;
    var qc: [64]u16 = undefined;
    scaleQ(&ql, &q_lum_zigzag, quality);
    scaleQ(&qc, &q_chr_zigzag, quality);

    // RGB → YCbCr (ITU-R BT.601), alpha composited over white.
    const yp = try alloc.alloc(u8, w * h);
    defer alloc.free(yp);
    const cb = try alloc.alloc(u8, w * h);
    defer alloc.free(cb);
    const cr = try alloc.alloc(u8, w * h);
    defer alloc.free(cr);
    for (0..w * h) |i| {
        const p = i * 4;
        const a: u32 = img.rgba[p + 3];
        // Composite over white: c = (c*a + 255*(255-a)) / 255
        const r: i32 = @intCast(( @as(u32, img.rgba[p]) * a + 255 * (255 - a) ) / 255);
        const g: i32 = @intCast(( @as(u32, img.rgba[p + 1]) * a + 255 * (255 - a) ) / 255);
        const b: i32 = @intCast(( @as(u32, img.rgba[p + 2]) * a + 255 * (255 - a) ) / 255);
        // BT.601 full-range, the same fixed-point constants the decoder
        // uses (91881/65536 ≈ 1.402, 22554/65536 ≈ 0.344, 46802/65536 ≈
        // 0.714, 116130/65536 ≈ 1.772) so an encode→decode roundtrip is
        // self-consistent.
        const rf: f32 = @floatFromInt(r);
        const gf: f32 = @floatFromInt(g);
        const bf: f32 = @floatFromInt(b);
        const yy = 0.299 * rf + 0.587 * gf + 0.114 * bf;
        const cbv = -0.168736 * rf - 0.331264 * gf + 0.5 * bf;
        const crv = 0.5 * rf - 0.418688 * gf - 0.081312 * bf;
        yp[i] = @intCast(@min(255, @max(0, @as(i32, @intFromFloat(@round(yy))) )));
        cb[i] = @intCast(@min(255, @max(0, 128 + @as(i32, @intFromFloat(@round(cbv))) )));
        cr[i] = @intCast(@min(255, @max(0, 128 + @as(i32, @intFromFloat(@round(crv))) )));
    }

    // Pad to a multiple of 8 by edge replication.
    const wp = (w + 7) / 8 * 8;
    const hp = (h + 7) / 8 * 8;
    const ypad = try alloc.alloc(u8, wp * hp);
    defer alloc.free(ypad);
    const cbpad = try alloc.alloc(u8, wp * hp);
    defer alloc.free(cbpad);
    const crpad = try alloc.alloc(u8, wp * hp);
    defer alloc.free(crpad);
    for (0..hp) |y| {
        const sy = @min(h - 1, y);
        for (0..wp) |x| {
            const sx = @min(w - 1, x);
            ypad[y * wp + x] = yp[sy * w + sx];
            cbpad[y * wp + x] = cb[sy * w + sx];
            crpad[y * wp + x] = cr[sy * w + sx];
        }
    }

    var out: std.Io.Writer.Allocating = std.Io.Writer.Allocating.initCapacity(alloc, 64 * 1024) catch return error.OutOfMemory;
    errdefer out.deinit();
    const ow = &out.writer;

    // SOI
    ow.writeAll(&[_]u8{ 0xFF, 0xD8 }) catch return error.OutOfMemory;
    // APP0 JFIF
    ow.writeAll(&[_]u8{ 0xFF, 0xE0, 0, 16, 'J', 'F', 'I', 'F', 0, 1, 1, 0, 0, 1, 0, 1, 0, 0 }) catch return error.OutOfMemory;
    // DQT (both tables in one segment), written in zig-zag order.
    ow.writeAll(&[_]u8{ 0xFF, 0xDB, 0, 0x84, 0 }) catch return error.OutOfMemory;
    for (0..64) |zz| ow.writeAll(&[_]u8{@intCast(ql[zigzag[zz]])}) catch return error.OutOfMemory;
    ow.writeAll(&[_]u8{1}) catch return error.OutOfMemory;
    for (0..64) |zz| ow.writeAll(&[_]u8{@intCast(qc[zigzag[zz]])}) catch return error.OutOfMemory;
    // SOF0: 8-bit, h, w, 3 components 4:4:4
    var sof: [17]u8 = undefined;
    sof[0] = 8;
    sof[1] = @intCast(h >> 8);
    sof[2] = @intCast(h & 0xFF);
    sof[3] = @intCast(w >> 8);
    sof[4] = @intCast(w & 0xFF);
    sof[5] = 3;
    sof[6] = 1; sof[7] = 0x11; sof[8] = 0;
    sof[9] = 2; sof[10] = 0x11; sof[11] = 1;
    sof[12] = 3; sof[13] = 0x11; sof[14] = 1;
    _ = &sof;
    ow.writeAll(&[_]u8{ 0xFF, 0xC0, 0, 17, 8 }) catch return error.OutOfMemory;
    ow.writeAll(&[_]u8{ @intCast(h >> 8), @intCast(h & 0xFF), @intCast(w >> 8), @intCast(w & 0xFF), 3 }) catch return error.OutOfMemory;
    ow.writeAll(&[_]u8{ 1, 0x11, 0,   2, 0x11, 1,   3, 0x11, 1 }) catch return error.OutOfMemory;
    // DHT x4
    try writeDht(ow, 0x00, &dc_lum_bits, &dc_lum_vals);
    try writeDht(ow, 0x10, &ac_lum_bits, &ac_lum_vals);
    try writeDht(ow, 0x01, &dc_chr_bits, &dc_chr_vals);
    try writeDht(ow, 0x11, &ac_chr_bits, &ac_chr_vals);
    // SOS
    ow.writeAll(&[_]u8{ 0xFF, 0xDA, 0, 12, 3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0 }) catch return error.OutOfMemory;

    // Scan: MCU = one 8x8 block per component (4:4:4), interleaved.
    var bw = BitWriter{ .out = ow };
    var dcp: [3]i32 = .{ 0, 0, 0 };
    var blk: [64]f32 = undefined;
    var coef: [64]i32 = undefined;
    var by: usize = 0;
    while (by < hp) : (by += 8) {
        var bx: usize = 0;
        while (bx < wp) : (bx += 8) {
            // Y
            loadBlock(ypad, wp, bx, by, &blk);
            fdctQuant(&blk, &ql, &coef);
            try encodeBlock(&bw, &coef, &T.dc_lum, &T.ac_lum, &dcp[0]);
            // Cb
            loadBlock(cbpad, wp, bx, by, &blk);
            fdctQuant(&blk, &qc, &coef);
            try encodeBlock(&bw, &coef, &T.dc_chr, &T.ac_chr, &dcp[1]);
            // Cr
            loadBlock(crpad, wp, bx, by, &blk);
            fdctQuant(&blk, &qc, &coef);
            try encodeBlock(&bw, &coef, &T.dc_chr, &T.ac_chr, &dcp[2]);
        }
    }
    try bw.flush();
    // EOI
    ow.writeAll(&[_]u8{ 0xFF, 0xD9 }) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn writeDht(w: *std.Io.Writer, cls_id: u8, bits: *const [16]u8, vals: []const u8) Error!void {
    var hdr: [4]u8 = .{ 0xFF, 0xC4, 0, 0 };
    const seglen: u16 = @intCast(2 + 1 + 16 + vals.len);
    hdr[2] = @intCast(seglen >> 8);
    hdr[3] = @intCast(seglen & 0xFF);
    w.writeAll(&hdr) catch return error.OutOfMemory;
    w.writeAll(&[_]u8{cls_id}) catch return error.OutOfMemory;
    w.writeAll(bits) catch return error.OutOfMemory;
    w.writeAll(vals) catch return error.OutOfMemory;
}

fn loadBlock(plane: []const u8, stride: usize, bx: usize, by: usize, out: *[64]f32) void {
    for (0..8) |y| {
        const row = plane[(by + y) * stride + bx ..][0..8];
        for (0..8) |x| out[y * 8 + x] = @as(f32, @floatFromInt(row[x])) - 128.0;
    }
}

fn encodeBlock(bw: *BitWriter, coef: *const [64]i32, dc: *const HuffTable, ac: *const HuffTable, pred: *i32) Error!void {
    // DC: difference from the previous block of this component.
    const diff = coef[0] - pred.*;
    pred.* = coef[0];
    try putCoeff(bw, dc, category(diff), diff);
    // AC: run-length of zeros, then (run<<4 | size), then value.
    var run: u32 = 0;
    var k: usize = 1;
    while (k < 64) : (k += 1) {
        const v = coef[k];
        if (v == 0) {
            run += 1;
            continue;
        }
        while (run >= 16) {
            try bw.put(ac.code[0xF0], @intCast(ac.len[0xF0])); // ZRL
            run -= 16;
        }
        const sym: u8 = @intCast((run << 4) | category(v));
        try putCoeff(bw, ac, sym, v);
        run = 0;
    }
    if (run > 0) {
        // EOB
        try bw.put(ac.code[0x00], @intCast(ac.len[0x00]));
    }
}

// ── decode ───────────────────────────────────────────────────────────

const Marker = struct {
    sofn: u8 = 0, // 0xC0 baseline, 0xC1 extended, 0xC2 progressive
    precision: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    // Component table (max 4).
    ncomp: u8 = 0,
    comp_id: [4]u8 = @splat(0),
    comp_h: [4]u8 = @splat(0),
    comp_v: [4]u8 = @splat(0),
    comp_tq: [4]u8 = @splat(0),
    hmax: u8 = 0,
    vmax: u8 = 0,
    mcus_x: u32 = 0,
    mcus_y: u32 = 0,
};

/// Huffman decode table (derived).
const HuffDec = struct {
    /// Canonical decoding: code lengths → (code, value) per length level.
    /// mincode[l], maxcode[l], valptr[l] (JPEG spec Ann F).
    mincode: [17]i32 = @splat(-1),
    maxcode: [17]i32 = @splat(-1),
    valptr: [17]i32 = @splat(0),
    vals: [256]u8 = @splat(0),
    nvals: usize = 0,
    /// Fast path: 8-bit lookahead → (len, sym) when the code is ≤ 8 bits.
    fast: [256]struct { len: u8, sym: u8 } = @splat(.{ .len = 0, .sym = 0 }),

    fn build(bits: *const [16]u8, vals: []const u8, nv: usize) HuffDec {
        var t = HuffDec{};
        t.nvals = nv;
        @memcpy(t.vals[0..nv], vals[0..nv]);
        var code: i32 = 0;
        var k: i32 = 0;
        for (1..17) |l| {
            const n: i32 = bits[l - 1];
            if (n != 0) {
                t.mincode[l] = code;
                t.valptr[l] = k;
                code += n;
                k += n;
                t.maxcode[l] = code - 1;
            } else {
                t.mincode[l] = -1;
                t.maxcode[l] = -1;
            }
            code <<= 1;
        }
        // Fast table: for every 8-bit prefix, find the symbol if its code ≤ 8 bits.
        var p: i32 = 0;
        var c: i32 = 0;
        for (1..9) |l| {
            const n: i32 = bits[l - 1];
            var i: i32 = 0;
            while (i < n) : (i += 1) {
                const prefix_len: u5 = @intCast(8 - l);
                const base: usize = @intCast(c << prefix_len);
                const count: usize = @as(usize, 1) << prefix_len;
                for (0..count) |j| {
                    t.fast[base + j] = .{ .len = @intCast(l), .sym = t.vals[@intCast(p)] };
                }
                c += 1;
                p += 1;
            }
            c <<= 1;
        }
        return t;
    }
};

const Component = struct {
    id: u8,
    h: u8,
    v: u8,
    tq: u8, // quant table id
    td: u8 = 0, // DC huffman
    ta: u8 = 0, // AC huffman
    dc_pred: i32 = 0,
    // Per-component plane (padded to MCU multiple), 1 byte per sample.
    pred: i32 = 0,
};

const QuantTable = [64]u16;

/// Progressive-scan state for one component.
const ProgComp = struct {
    // Coefficients, one per block, in zig-zag order. Allocated once the
    // geometry is known: n_blocks * 64.
    coef: []i16 = &.{},
    eobrun: u32 = 0,
};

const Dec = struct {
    alloc: std.mem.Allocator,
    data: []const u8,
    pos: usize,
    bitbuf: u32 = 0,
    bitcnt: u5 = 0,
    marker_hit: bool = false,
    // Tables
    qt: [4]QuantTable = @splat(@splat(0)),
    dc: [4]HuffDec = @splat(.{}),
    ac: [4]HuffDec = @splat(.{}),
    qt_defined: [4]bool = @splat(false),
    dc_defined: [4]bool = @splat(false),
    ac_defined: [4]bool = @splat(false),
    // Frame
    sof: u8 = 0,
    precision: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    comps: [4]Component = undefined,
    ncomp: u8 = 0,
    hmax: u8 = 0,
    vmax: u8 = 0,
    mcus_x: u32 = 0,
    mcus_y: u32 = 0,
    // Restart
    restart_interval: u32 = 0,
    // Progressive
    progressive: bool = false,
    prog: [4]ProgComp = @splat(.{}),
    // Output planes (component order), each `plane_w * plane_h` bytes.
    planes: [4][]u8 = @splat(&.{}),
    plane_w: [4]u32 = @splat(0),
    plane_h: [4]u32 = @splat(0),

    fn deinit(self: *Dec) void {
        for (self.planes) |p| if (p.len > 0) self.alloc.free(p);
        for (self.prog) |pc| if (pc.coef.len > 0) self.alloc.free(pc.coef);
    }

    fn u8at(self: *Dec) Error!u8 {
        if (self.pos >= self.data.len) return error.Corrupt;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    fn u16be(self: *Dec) Error!u16 {
        const hi = try self.u8at();
        const lo = try self.u8at();
        return (@as(u16, hi) << 8) | lo;
    }

    /// Read `n` bits (MSB first) from the entropy-coded segment, honouring
    /// 0xFF00 stuffing. Sets marker_hit when a marker (0xFF followed by a
    /// non-zero byte) is reached instead of data.
    fn bits(self: *Dec, n: u5) Error!u32 {
        while (self.bitcnt < n) {
            if (self.pos >= self.data.len) return error.Corrupt;
            const b = self.data[self.pos];
            if (b == 0xFF) {
                const nb = if (self.pos + 1 < self.data.len) self.data[self.pos + 1] else 0;
                if (nb == 0x00) {
                    self.pos += 2;
                    self.bitbuf = (self.bitbuf << 8) | 0xFF;
                    self.bitcnt += 8;
                    continue;
                }
                // A real marker: pad with 1s (JPEG spec) and stop reading.
                self.marker_hit = true;
                self.bitbuf = (self.bitbuf << (n - self.bitcnt)) | ((@as(u32, 1) << (n - self.bitcnt)) - 1);
                self.bitcnt = n;
                break;
            }
            self.pos += 1;
            self.bitbuf = (self.bitbuf << 8) | b;
            self.bitcnt += 8;
        }
        const shift: u5 = self.bitcnt - n;
        const v = (self.bitbuf >> shift) & ((@as(u32, 1) << n) - 1);
        self.bitcnt = shift;
        self.bitbuf &= (@as(u32, 1) << self.bitcnt) - 1;
        return v;
    }

    /// Decode one Huffman symbol.
    /// Pull whole bytes into the bit buffer until at least `n` bits are
    /// available (or a marker stops the stream). No bits are consumed.
    fn fill(self: *Dec, n: u5) void {
        while (self.bitcnt < n and !self.marker_hit) {
            if (self.pos >= self.data.len) {
                self.marker_hit = true;
                break;
            }
            const b = self.data[self.pos];
            if (b == 0xFF) {
                const nb = if (self.pos + 1 < self.data.len) self.data[self.pos + 1] else 0;
                if (nb != 0x00) {
                    self.marker_hit = true;
                    break;
                }
                self.pos += 2;
            } else {
                self.pos += 1;
            }
            self.bitbuf = (self.bitbuf << 8) | b;
            self.bitcnt += 8;
        }
    }

    fn huff(self: *Dec, t: *const HuffDec) Error!u8 {
        // Fast path: 8-bit lookahead.
        self.fill(8);
        if (self.bitcnt < 8) {
            // Fewer than 8 bits left before a marker: slow path handles it.
            return self.huffSlow(t);
        }
        const look: u8 = @intCast((self.bitbuf >> (self.bitcnt - 8)) & 0xFF);
        const f = t.fast[look];
        if (f.len == 0) {
            // Code longer than 8 bits.
            return self.huffSlow(t);
        }
        self.bitcnt -= @intCast(f.len);
        self.bitbuf &= if (self.bitcnt == 0) 0 else (@as(u32, 1) << self.bitcnt) - 1;
        return f.sym;
    }

    fn huffSlow(self: *Dec, t: *const HuffDec) Error!u8 {
        var code: i32 = 0;
        var l: usize = 1;
        while (l <= 16) : (l += 1) {
            code = (code << 1) | @as(i32, @intCast(try self.bits(1)));
            if (t.maxcode[l] >= 0 and code <= t.maxcode[l]) {
                const v = t.vals[@intCast(t.valptr[l] + code - t.mincode[l])];
                return v;
            }
        }
        return error.Corrupt;
    }

    fn receiveExtend(self: *Dec, n: u5) Error!i32 {
        if (n == 0) return 0;
        const v = try self.bits(n);
        // Extend: if the top bit is 0 the value is negative.
        const half: u32 = @as(u32, 1) << (n - 1);
        if (v < half) return @as(i32, @intCast(v)) - @as(i32, @intCast((@as(u32, 1) << n) - 1));
        return @intCast(v);
    }

    /// Byte-align and reset for a restart interval.
    fn restart(self: *Dec) Error!void {
        self.bitbuf = 0;
        self.bitcnt = 0;
        self.marker_hit = false;
        // Expect RSTn.
        if (self.pos + 1 >= self.data.len) return error.Corrupt;
        if (self.data[self.pos] != 0xFF or self.data[self.pos + 1] < 0xD0 or self.data[self.pos + 1] > 0xD7) return error.Corrupt;
        self.pos += 2;
        for (self.comps[0..self.ncomp]) |*c| c.dc_pred = 0;
        for (self.prog[0..self.ncomp]) |*pc| pc.eobrun = 0;
    }
};

/// Decode a JPEG into 8-bit RGBA.
pub fn decode(alloc: std.mem.Allocator, bytes: []const u8) Error!Image {
    if (bytes.len < 4 or bytes[0] != 0xFF or bytes[1] != 0xD8) return error.Corrupt;
    var d = Dec{ .alloc = alloc, .data = bytes, .pos = 2 };
    defer d.deinit();

    var adobe_transform: ?u8 = null;
    var saw_sos = false;

    while (d.pos + 1 < bytes.len) {
        // Find the next marker.
        if (bytes[d.pos] != 0xFF) {
            d.pos += 1;
            continue;
        }
        const m = bytes[d.pos + 1];
        if (m == 0xFF) { // fill byte
            d.pos += 1;
            continue;
        }
        d.pos += 2;
        switch (m) {
            0xD8 => {}, // SOI
            0xD9 => break, // EOI
            0x01, 0xD0...0xD7 => {}, // standalone
            else => {
                const seglen = try d.u16be();
                if (seglen < 2) return error.Corrupt;
                const seg_end = d.pos + seglen - 2;
                if (seg_end > bytes.len) return error.Corrupt;
                switch (m) {
                    0xDB => try parseDqt(&d, seg_end),
                    0xC4 => try parseDht(&d, seg_end),
                    0xC0, 0xC1, 0xC2 => try parseSof(&d, m, seg_end),
                    0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF => return error.UnsupportedFormat,
                    0xDD => {
                        d.restart_interval = try d.u16be();
                    },
                    0xEE => { // APP14 Adobe → transform (colour interpretation for CMYK/YCCK)
                        if (seg_end - d.pos >= 12) {
                            if (std.mem.eql(u8, bytes[d.pos .. d.pos + 5], "Adobe")) {
                                adobe_transform = bytes[d.pos + 11];
                            }
                        }
                    },
                    0xDA => {
                        // parseSos decodes progressive scans itself; the
                        // baseline scan is decoded here.
                        try parseSos(&d, seg_end);
                        if (!d.progressive) try decodeScan(&d);
                        saw_sos = true;
                        // The scan stops ON the next marker; leave pos there.
                        d.bitbuf = 0;
                        d.bitcnt = 0;
                        continue;
                    },
                    else => {},
                }
                d.pos = seg_end;
            },
        }
    }
    if (!saw_sos or d.ncomp == 0) return error.Corrupt;

    // Progressive: all coefficients are in place; run the IDCT now.
    if (d.progressive) {
        try decodeProgressivePlanes(&d);
    }

    return colorize(alloc, &d, adobe_transform);
}

fn parseDqt(d: *Dec, seg_end: usize) Error!void {
    while (d.pos < seg_end) {
        const pq_tq = try d.u8at();
        const pq = pq_tq >> 4;
        const tq = pq_tq & 0x0F;
        if (tq > 3 or pq > 1) return error.Corrupt;
        var t: QuantTable = undefined;
        for (0..64) |i| {
            t[i] = if (pq == 1) try d.u16be() else @as(u16, try d.u8at());
        }
        // The stream is zig-zag; store in natural order so a zig-zag
        // coefficient k is dequantised with q[zigzag[k]].
        for (0..64) |zz| d.qt[tq][zigzag[zz]] = t[zz];
        d.qt_defined[tq] = true;
    }
}

fn parseDht(d: *Dec, seg_end: usize) Error!void {
    while (d.pos < seg_end) {
        const tc_th = try d.u8at();
        const tc = tc_th >> 4;
        const th = tc_th & 0x0F;
        if (tc > 1 or th > 3) return error.Corrupt;
        var bits: [16]u8 = undefined;
        for (0..16) |i| bits[i] = try d.u8at();
        var total: usize = 0;
        for (bits) |b| total += b;
        if (total > 256 or d.pos + total > seg_end) return error.Corrupt;
        var vals: [256]u8 = undefined;
        for (0..total) |i| vals[i] = try d.u8at();
        const t = HuffDec.build(&bits, &vals, total);
        if (tc == 0) {
            d.dc[th] = t;
            d.dc_defined[th] = true;
        } else {
            d.ac[th] = t;
            d.ac_defined[th] = true;
        }
    }
}

fn parseSof(d: *Dec, m: u8, seg_end: usize) Error!void {
    if (d.ncomp != 0) return error.Corrupt; // duplicate SOF
    d.sof = m;
    d.progressive = m == 0xC2;
    d.precision = try d.u8at();
    if (d.precision != 8) return error.UnsupportedFormat;
    d.height = try d.u16be();
    d.width = try d.u16be();
    if (d.width == 0 or d.height == 0) return error.Corrupt;
    if (d.width > 1 << 15 or d.height > 1 << 15) return error.TooLarge;
    d.ncomp = try d.u8at();
    if (d.ncomp == 0 or d.ncomp > 4) return error.Corrupt;
    for (0..d.ncomp) |i| {
        const id = try d.u8at();
        const hv = try d.u8at();
        const tq = try d.u8at();
        const h = hv >> 4;
        const v = hv & 0x0F;
        if (h == 0 or v == 0 or h > 4 or v > 4) return error.Corrupt;
        d.comps[i] = .{ .id = id, .h = h, .v = v, .tq = tq };
        d.hmax = @max(d.hmax, h);
        d.vmax = @max(d.vmax, v);
    }
    if (seg_end != d.pos) return error.Corrupt;
    d.mcus_x = (d.width + @as(u32, d.hmax) * 8 - 1) / (@as(u32, d.hmax) * 8);
    d.mcus_y = (d.height + @as(u32, d.vmax) * 8 - 1) / (@as(u32, d.vmax) * 8);
    // Allocate per-component coefficient / sample planes.
    for (0..d.ncomp) |i| {
        const c = &d.comps[i];
        const pw = d.mcus_x * @as(u32, c.h) * 8;
        const ph = d.mcus_y * @as(u32, c.v) * 8;
        d.plane_w[i] = pw;
        d.plane_h[i] = ph;
        if (d.progressive) {
            const nblocks = (pw / 8) * (ph / 8);
            d.prog[i].coef = d.alloc.alloc(i16, nblocks * 64) catch return error.OutOfMemory;
            @memset(d.prog[i].coef, 0);
        } else {
            d.planes[i] = d.alloc.alloc(u8, pw * ph) catch return error.OutOfMemory;
        }
    }
}

fn parseSos(d: *Dec, seg_end: usize) Error!void {
    if (d.ncomp == 0) return error.Corrupt;
    const ns = try d.u8at();
    if (ns == 0 or ns > 4) return error.Corrupt;
    var sel: [4]usize = undefined;
    for (0..ns) |k| {
        const cs = try d.u8at();
        const td_ta = try d.u8at();
        var found = false;
        for (0..d.ncomp) |i| {
            if (d.comps[i].id == cs) {
                sel[k] = i;
                d.comps[i].td = td_ta >> 4;
                d.comps[i].ta = td_ta & 0x0F;
                found = true;
                break;
            }
        }
        if (!found) return error.Corrupt;
    }
    const ss = try d.u8at();
    const se_al = try d.u8at();
    const se = se_al; // (read as one byte; the next is Ah/Al)
    _ = se;
    const ahl = try d.u8at();
    const ah = ahl >> 4;
    const al = ahl & 0x0F;
    if (seg_end != d.pos) return error.Corrupt;

    if (!d.progressive) {
        if (ns != d.ncomp) return error.UnsupportedFormat;
        if (ss != 0) return error.Corrupt;
        return; // baseline scan decoded by decodeScan
    }
    // Progressive scan: decode coefficients into prog[].coef.
    try decodeProgressiveScan(d, sel[0..ns], ss, se_al, ah, al);
}

fn decodeScan(d: *Dec) Error!void {
    // Baseline: interleaved MCUs → per-component sample planes.
    var mcu_y: u32 = 0;
    var rst_count: u32 = 0;
    while (mcu_y < d.mcus_y) : (mcu_y += 1) {
        var mcu_x: u32 = 0;
        while (mcu_x < d.mcus_x) : (mcu_x += 1) {
            for (0..d.ncomp) |ci| {
                const c = &d.comps[ci];
                const q = &d.qt[c.tq];
                var by: u32 = 0;
                while (by < c.v) : (by += 1) {
                    var bx: u32 = 0;
                    while (bx < c.h) : (bx += 1) {
                        const plane = d.planes[ci];
                        const pw = d.plane_w[ci];
                        const ox = (mcu_x * @as(u32, c.h) + bx) * 8;
                        const oy = (mcu_y * @as(u32, c.v) + by) * 8;
                        const block_x = ox / 8;
                        const block_y = oy / 8;
                        _ = block_x;
                        _ = block_y;
                        var coef: [64]i32 = @splat(0);
                        try decodeBlockBaseline(d, c, &coef, q);
                        idctToPlane(&coef, plane, pw, ox, oy);
                    }
                }
            }
            if (d.restart_interval != 0) {
                rst_count += 1;
                if (rst_count >= d.restart_interval and !(mcu_x + 1 == d.mcus_x and mcu_y + 1 == d.mcus_y)) {
                    try d.restart();
                    rst_count = 0;
                }
            }
        }
    }
}

fn decodeBlockBaseline(d: *Dec, c: *Component, coef: *[64]i32, q: *const QuantTable) Error!void {
    const dct = &d.dc[c.td];
    const act = &d.ac[c.ta];
    // DC
    const s = try d.huff(dct);
    const diff = try d.receiveExtend(@intCast(s));
    c.dc_pred += diff;
    coef[0] = c.dc_pred * @as(i32, q[zigzag[0]]);
    // AC
    var k: usize = 1;
    while (k < 64) {
        const rs = try d.huff(act);
        const r = rs >> 4;
        const sz = rs & 0x0F;
        if (sz == 0) {
            if (r == 15) {
                k += 16; // ZRL
                continue;
            }
            break; // EOB
        }
        k += r;
        if (k > 63) return error.Corrupt;
        const v = try d.receiveExtend(@intCast(sz));
        coef[k] = v * @as(i32, q[zigzag[k]]);
        k += 1;
    }
}

/// 2-D IDCT of a dequantised 8x8 block into a sample plane at (ox, oy).
fn idctToPlane(coef: *const [64]i32, plane: []u8, pw: u32, ox: u32, oy: u32) void {
    // AAN float IDCT (separable). Input is in zig-zag order → natural first.
    var nat: [64]f32 = undefined;
    for (0..64) |zz| nat[zigzag[zz]] = @floatFromInt(coef[zz]);
    var tmp: [64]f32 = undefined;
    // Rows (x direction).
    for (0..8) |y| {
        for (0..8) |x| {
            var s: f32 = 0;
            for (0..8) |u| s += nat[y * 8 + u] * cosTable[u][x] * (if (u == 0) @as(f32, 0.35355339) else @as(f32, 0.5));
            tmp[y * 8 + x] = s;
        }
    }
    const oxz: usize = ox;
    const oyz: usize = oy;
    // Cols (y direction) + level shift + clamp.
    for (0..8) |x| {
        for (0..8) |y| {
            var s: f32 = 0;
            for (0..8) |v| s += tmp[v * 8 + x] * cosTable[v][y] * (if (v == 0) @as(f32, 0.35355339) else @as(f32, 0.5));
            const v = s + 128.0;
            plane[(oyz + y) * pw + oxz + x] = if (v <= 0) 0 else if (v >= 255) 255 else @intFromFloat(v + 0.5);
        }
    }
}

fn decodeProgressiveScan(d: *Dec, sel: []const usize, ss: u8, se: u8, ah: u8, al: u8) Error!void {
    // EOBRUN never spans scans; every component starts a scan with none.
    for (sel) |ci| d.prog[ci].eobrun = 0;
    if (sel.len == 1) {
        // Non-interleaved scan: the MCU is a single block of this component.
        const ci = sel[0];
        const bwp = d.plane_w[ci] / 8;
        const bhp = d.plane_h[ci] / 8;
        const nblocks = bwp * bhp;
        var blk: usize = 0;
        var rst_count: u32 = 0;
        while (blk < nblocks) : (blk += 1) {
            const coef = d.prog[ci].coef[blk * 64 ..][0..64];
            try decodeBlockProgressive(d, ci, coef, ss, se, ah, al);
            if (d.restart_interval != 0) {
                rst_count += 1;
                if (rst_count >= d.restart_interval and blk + 1 < nblocks) {
                    try d.restart();
                    rst_count = 0;
                }
            }
        }
    } else {
        // Interleaved scan (DC first scan only): MCU = all selected comps.
        var mcu_y: u32 = 0;
        var rst_count: u32 = 0;
        while (mcu_y < d.mcus_y) : (mcu_y += 1) {
            var mcu_x: u32 = 0;
            while (mcu_x < d.mcus_x) : (mcu_x += 1) {
                for (sel) |ci| {
                    const c = &d.comps[ci];
                    var by: u32 = 0;
                    while (by < c.v) : (by += 1) {
                        var bx: u32 = 0;
                        while (bx < c.h) : (bx += 1) {
                            const bwp = d.plane_w[ci] / 8;
                            const bxg = mcu_x * @as(u32, c.h) + bx;
                            const byg = mcu_y * @as(u32, c.v) + by;
                            const bidx = byg * bwp + bxg;
                            const coef = d.prog[ci].coef[bidx * 64 ..][0..64];
                            try decodeBlockProgressive(d, ci, coef, ss, se, ah, al);
                        }
                    }
                }
                if (d.restart_interval != 0) {
                    rst_count += 1;
                    if (rst_count >= d.restart_interval and !(mcu_x + 1 == d.mcus_x and mcu_y + 1 == d.mcus_y)) {
                        try d.restart();
                        rst_count = 0;
                    }
                }
            }
        }
    }
}

/// One block of a progressive scan. Mirrors libjpeg jdphuff.c
/// (decode_mcu_DC_first / AC_first / AC_refine) exactly — in particular
/// the EOBRUN accounting and the correction bits read during an EOB run.
fn decodeBlockProgressive(d: *Dec, ci: usize, coef: *[64]i16, ss: u8, se: u8, ah: u8, al: u8) Error!void {
    const c = &d.comps[ci];
    const p1: i16 = @intCast(@as(u32, 1) << @intCast(al));

    if (ss == 0) {
        // ── DC first scan ─────────────────────────────────────────────
        if (ah == 0) {
            const s = try d.huff(&d.dc[c.td]);
            const diff = try d.receiveExtend(@intCast(s));
            c.dc_pred += diff;
            coef[0] = @intCast(c.dc_pred << @intCast(al));
            return;
        }
        // DC refinement: one correction bit.
        if (try d.bits(1) != 0) coef[0] |= p1;
        return;
    }

    const pc = &d.prog[ci];

    if (ah == 0) {
        // ── AC first scan ─────────────────────────────────────────────
        if (pc.eobrun > 0) {
            pc.eobrun -= 1;
            return;
        }
        var k: usize = ss;
        while (k <= se) : (k += 1) {
            const rs = try d.huff(&d.ac[c.ta]);
            const r = rs >> 4;
            const sz = rs & 0x0F;
            if (sz != 0) {
                k += r;
                if (k > 63) return error.Corrupt;
                const v = try d.receiveExtend(@intCast(sz));
                coef[k] = @intCast(v << @intCast(al));
                continue;
            }
            if (r == 15) {
                k += 15; // ZRL
                continue;
            }
            // EOBr: run length is 2^r + appended bits.
            var run: u32 = @as(u32, 1) << @intCast(r);
            if (r > 0) run += try d.bits(@intCast(r));
            pc.eobrun = run - 1; // this block is part of the band
            return;
        }
        return;
    }

    // ── AC refinement scan ─────────────────────────────────────────────
    const step: i16 = @intCast(@as(u32, 1) << @intCast(al));
    var k: usize = ss;
    if (pc.eobrun == 0) {
        while (k <= se) {
            const rs = try d.huff(&d.ac[c.ta]);
            var r: i32 = rs >> 4;
            var s: i16 = 0;
            var newnz = false;
            const sz = rs & 0x0F;
            if (sz != 0) {
                // Size of a new coefficient is always 1 in a refinement scan.
                if (sz != 1) return error.Corrupt;
                newnz = true;
                s = if (try d.bits(1) != 0) step else -step;
            } else {
                if (r != 15) {
                    var run: u32 = @as(u32, 1) << @intCast(r);
                    if (r > 0) run += try d.bits(@intCast(r));
                    pc.eobrun = run;
                    break;
                }
                // r == 15: ZRL, fall through to the skip loop with r = 15.
            }
            // Advance over already-nonzero coefficients (reading a
            // correction bit for each) and `r` still-zero ones.
            while (true) {
                if (coef[k] != 0) {
                    if (try d.bits(1) != 0 and (coef[k] & step) == 0) {
                        coef[k] += if (coef[k] >= 0) step else -step;
                    }
                } else {
                    if (r == 0) break;
                    r -= 1;
                }
                k += 1;
                if (k > se) break;
                if (k > 63) return error.Corrupt;
            }
            if (newnz) {
                if (k > 63) return error.Corrupt;
                coef[k] = s;
            }
            k += 1;
        }
    }
    if (pc.eobrun > 0) {
        // Inside an EOB run: every already-nonzero coefficient in the rest
        // of the band still carries a correction bit.
        while (k <= se and k < 64) : (k += 1) {
            if (coef[k] != 0) {
                if (try d.bits(1) != 0 and (coef[k] & step) == 0) {
                    coef[k] += if (coef[k] >= 0) step else -step;
                }
            }
        }
        pc.eobrun -= 1;
    }
}

fn decodeProgressivePlanes(d: *Dec) Error!void {
    // Allocate sample planes and run the IDCT over every block.
    for (0..d.ncomp) |ci| {
        const pw = d.plane_w[ci];
        const ph = d.plane_h[ci];
        const plane = d.alloc.alloc(u8, pw * ph) catch return error.OutOfMemory;
        d.planes[ci] = plane;
        const bwp = pw / 8;
        const bhp = ph / 8;
        var coef: [64]i32 = undefined;
        var by: usize = 0;
        while (by < bhp) : (by += 1) {
            var bx: usize = 0;
            while (bx < bwp) : (bx += 1) {
                const src = d.prog[ci].coef[(by * bwp + bx) * 64 ..][0..64];
                const q = &d.qt[d.comps[ci].tq];
                for (0..64) |i| coef[i] = @as(i32, src[i]) * @as(i32, q[zigzag[i]]);
                idctToPlane(&coef, plane, pw, @intCast(bx * 8), @intCast(by * 8));
            }
        }
    }
}

/// Per-component sample planes → RGBA (colour transform by component count
/// and Adobe marker).
fn colorize(alloc: std.mem.Allocator, d: *Dec, adobe: ?u8) Error!Image {
    const w: usize = d.width;
    const h: usize = d.height;
    const out = alloc.alloc(u8, w * h * 4) catch return error.OutOfMemory;
    errdefer alloc.free(out);

    // Upsample chroma planes to full resolution when subsampled.
    // Triangle (fancy) upsampling as in libjpeg-turbo jdsample.c: each
    // output sample is a weighted average of the nearest input samples,
    // with the weight following the sample's position inside the input
    // cell. Edges replicate. This keeps sharp colour edges crisp where a
    // nearest-neighbour copy would produce blocky halos.
    var full: [4][]u8 = @splat(&.{});
    var full_owned: [4]bool = @splat(false);
    defer for (full_owned, 0..) |o, i| {
        if (o) alloc.free(full[i]);
    };
    for (0..d.ncomp) |i| {
        const c = d.comps[i];
        const pw = d.plane_w[i];
        const ph = d.plane_h[i];
        if (c.h == d.hmax and c.v == d.vmax) {
            if (pw == w and ph == h) {
                full[i] = d.planes[i][0 .. w * h];
                continue;
            }
            // Planes are padded to whole MCUs; repack to the image stride so
            // colorize can index with `y * w + x` (odd dimensions).
            const buf = alloc.alloc(u8, w * h) catch return error.OutOfMemory;
            full_owned[i] = true;
            full[i] = buf;
            var y: usize = 0;
            while (y < h) : (y += 1) {
                @memcpy(buf[y * w ..][0..w], d.planes[i][y * pw ..][0..w]);
            }
            continue;
        }
        const buf = alloc.alloc(u8, w * h) catch return error.OutOfMemory;
        full_owned[i] = true;
        full[i] = buf;
        const hs: u32 = @as(u32, d.hmax) / c.h; // horizontal expansion factor
        const vs: u32 = @as(u32, d.vmax) / c.v; // vertical expansion factor
        const src = d.planes[i];
        // libjpeg h2v1_fancy_upsample: out[2j]   = (3*s[j] + s[j-1] + 2) >> 2
        //                           out[2j+1] = (3*s[j] + s[j+1] + 2) >> 2
        // h2v2: first the same horizontally into a row, then vertically
        // between the two neighbouring rows with the same 3/8-1/8 weights.
        var y: usize = 0;
        while (y < h) : (y += 1) {
            const sy = @min(ph - 1, y * vs / vs * 1); // = y (planes already padded)
            _ = sy;
            const cy_in: usize = y / vs; // input row
            const cy = @min(ph - 1, cy_in);
            const odd_row = (y % vs) == 1;
            const cy2 = if (odd_row) @min(ph - 1, cy + 1) else if (cy > 0) cy - 1 else cy;
            const row0 = src[cy * pw ..][0..pw];
            const row1 = src[cy2 * pw ..][0..pw];
            const dst = buf[y * w ..][0..w];
            var x: usize = 0;
            while (x < w) : (x += 1) {
                const cx_in = x / hs;
                const cx = @min(pw - 1, cx_in);
                const odd_col = (x % hs) == 1;
                const cx2 = if (odd_col) @min(pw - 1, cx + 1) else if (cx > 0) cx - 1 else cx;
                // Horizontal 3/8 + 1/8 on both candidate rows.
                const h0: u32 = (3 * @as(u32, row0[cx]) + row0[cx2] + 2) >> 2;
                const h1: u32 = (3 * @as(u32, row1[cx]) + row1[cx2] + 2) >> 2;
                // Vertical 3/8 + 1/8 between the rows.
                dst[x] = if (vs == 1)
                    @intCast(h0)
                else
                    @intCast((3 * h0 + h1 + 2) >> 2);
            }
        }
    }

    switch (d.ncomp) {
        1 => {
            // Grayscale.
            for (0..w * h) |i| {
                const g = full[0][i];
                out[i * 4] = g;
                out[i * 4 + 1] = g;
                out[i * 4 + 2] = g;
                out[i * 4 + 3] = 255;
            }
        },
        3 => {
            const y_p = full[0];
            const cb_p = full[1];
            const cr_p = full[2];
            // Adobe transform=0 means the three components are already RGB.
            if (adobe != null and adobe.? == 0) {
                for (0..w * h) |i| {
                    out[i * 4] = y_p[i];
                    out[i * 4 + 1] = cb_p[i];
                    out[i * 4 + 2] = cr_p[i];
                    out[i * 4 + 3] = 255;
                }
            } else {
                for (0..w * h) |i| {
                    const yy: i32 = @as(i32, y_p[i]) - 128;
                    const cb: i32 = @as(i32, cb_p[i]) - 128;
                    const cr: i32 = @as(i32, cr_p[i]) - 128;
                    const r = 128 + (yy + ((91881 * cr) >> 16));
                    const g = 128 + (yy - ((22554 * cb + 46802 * cr) >> 16));
                    const b = 128 + (yy + ((116130 * cb) >> 16));
                    out[i * 4] = clamp255(r);
                    out[i * 4 + 1] = clamp255(g);
                    out[i * 4 + 2] = clamp255(b);
                    out[i * 4 + 3] = 255;
                }
            }
        },
        4 => {
            // CMYK / YCCK (Adobe transform=2 means YCCK).
            const ycck = adobe != null and adobe.? == 2;
            for (0..w * h) |i| {
                var cmyk: [4]i32 = undefined;
                if (ycck) {
                    const yy: i32 = @as(i32, full[0][i]) - 128;
                    const cb: i32 = @as(i32, full[1][i]) - 128;
                    const cr: i32 = @as(i32, full[2][i]) - 128;
                    const r = yy + ((91881 * cr) >> 16);
                    const g = yy - ((22554 * cb + 46802 * cr) >> 16);
                    const b = yy + ((116130 * cb) >> 16);
                    cmyk[0] = 255 - clamp255(r + 128);
                    cmyk[1] = 255 - clamp255(g + 128);
                    cmyk[2] = 255 - clamp255(b + 128);
                    cmyk[3] = 255 - @as(i32, full[3][i]);
                } else {
                    cmyk[0] = 255 - @as(i32, full[0][i]);
                    cmyk[1] = 255 - @as(i32, full[1][i]);
                    cmyk[2] = 255 - @as(i32, full[2][i]);
                    cmyk[3] = 255 - @as(i32, full[3][i]);
                }
                // Adobe CMYK JPEGs are stored inverted; the above already
                // inverted them, so cmyk now holds C,M,Y,K in 0..255 where
                // 255 = full. RGB = (1 - c/255)(1 - k/255) * 255.
                const kk = cmyk[3];
                out[i * 4] = @intCast(@divTrunc((255 - cmyk[0]) * (255 - kk), 255));
                out[i * 4 + 1] = @intCast(@divTrunc((255 - cmyk[1]) * (255 - kk), 255));
                out[i * 2 + 2] = @intCast(@divTrunc((255 - cmyk[2]) * (255 - kk), 255));
                out[i * 4 + 3] = 1 - 1 + 255;
            }
        },
        else => return error.Corrupt,
    }
    return .{ .width = d.width, .height = d.height, .rgba = out };
}

fn clamp255(v: i32) u8 {
    return if (v <= 0) 0 else if (v >= 255) 255 else @intCast(v);
}

// ── tests ────────────────────────────────────────────────────────────

const testing = std.testing;

/// Compare a decoded image against a PIL-produced RGB reference: every
/// channel within `tol` of the reference, and the mean abs error within
/// `mean_tol` (two different IDCTs differ by a few LSBs).
fn checkAgainstRef(img: Image, ref_rgb: []const u8, tol: u8, mean_tol: f32) !void {
    const n = img.width * img.height;
    try testing.expectEqual(@as(usize, n) * 3, ref_rgb.len);
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var ch: usize = 0;
        while (ch < 3) : (ch += 1) {
            const a = img.rgba[i * 4 + ch];
            const b = ref_rgb[i * 3 + ch];
            const diff = if (a > b) a - b else b - a;
            sum += diff;
            if (diff > tol) {
                std.debug.print("\n[pixel {d} ch {d}] got {d}, ref {d} (diff {d} > {d})\n", .{ i, ch, a, b, diff, tol });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expectEqual(@as(u8, 255), img.rgba[i * 4 + 3]);
    }
    const mean = @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(n * 3));
    if (mean > mean_tol) {
        std.debug.print("\nmean abs error {d} > {d}\n", .{ mean, mean_tol });
        return error.TestUnexpectedResult;
    }
}

test "jpeg decode: baseline 4:4:4" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_444.jpg"));
    defer img.deinit(a);
    try testing.expectEqual(@as(u32, 64), img.width);
    try testing.expectEqual(@as(u32, 48), img.height);
    try checkAgainstRef(img, @embedFile("testdata/j_444.ref"), 4, 1.0);
}

test "jpeg decode: baseline 4:2:0" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_420.jpg"));
    defer img.deinit(a);
    try checkAgainstRef(img, @embedFile("testdata/j_420.ref"), 40, 6.0);
}

test "jpeg decode: baseline 4:2:2" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_422.jpg"));
    defer img.deinit(a);
    try checkAgainstRef(img, @embedFile("testdata/j_422.ref"), 24, 3.0);
}

test "jpeg decode: progressive 4:4:4" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_prog.jpg"));
    defer img.deinit(a);
    try checkAgainstRef(img, @embedFile("testdata/j_prog.ref"), 4, 1.0);
}

test "jpeg decode: progressive 4:2:0" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_prog420.jpg"));
    defer img.deinit(a);
    try checkAgainstRef(img, @embedFile("testdata/j_prog420.ref"), 40, 6.0);
}

test "jpeg decode: restart markers" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_rst.jpg"));
    defer img.deinit(a);
    try checkAgainstRef(img, @embedFile("testdata/j_rst.ref"), 4, 1.0);
}

test "jpeg decode: grayscale" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_gray.jpg"));
    defer img.deinit(a);
    try checkAgainstRef(img, @embedFile("testdata/j_gray.ref"), 4, 1.0);
}

test "jpeg decode: odd dimensions (61x45, 4:2:0)" {
    const a = testing.allocator;
    var img = try decode(a, @embedFile("testdata/j_odd.jpg"));
    defer img.deinit(a);
    try testing.expectEqual(@as(u32, 61), img.width);
    try testing.expectEqual(@as(u32, 45), img.height);
    try checkAgainstRef(img, @embedFile("testdata/j_odd.ref"), 40, 6.0);
}

test "jpeg decode: rejects garbage" {
    const a = testing.allocator;
    try testing.expectError(error.Corrupt, decode(a, "not a jpeg at all"));
    try testing.expectError(error.Corrupt, decode(a, "\xFF\xD8\xFF\xD9")); // SOI EOI, no frame
}

test "jpeg encode → own decode roundtrip" {
    const a = testing.allocator;
    const w: usize = 32;
    const h: usize = 24;
    const px = try a.alloc(u8, w * h * 4);
    defer a.free(px);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        var x: usize = 0;
        while (x < w) : (x += 1) {
            const o = (y * w + x) * 4;
            px[o] = @intCast((x * 255) / (w - 1));
            px[o + 1] = @intCast((y * 255) / (h - 1));
            px[o + 2] = if (x < 8) 255 else if (x < 16) 0 else 128;
            px[o + 3] = 255;
        }
    }
    const img = Image{ .width = @intCast(w), .height = @intCast(h), .rgba = px };
    const enc = try encode(a, img, 90);
    defer a.free(enc);
    try testing.expect(enc[0] == 0xFF and enc[1] == 0xD8);
    var back = try decode(a, enc);
    defer back.deinit(a);
    try testing.expectEqual(@as(u32, 32), back.width);
    try testing.expectEqual(@as(u32, 24), back.height);
    // Encode→decode is lossy; the smooth gradient must come back close.
    var max_diff: u8 = 0;
    for (0..w * h) |i| {
        var ch: usize = 0;
        while (ch < 3) : (ch += 1) {
            const d0 = if (px[i * 4 + ch] > back.rgba[i * 4 + ch]) px[i * 4 + ch] - back.rgba[i * 4 + ch] else back.rgba[i * 4 + ch] - px[i * 4 + ch];
            max_diff = @max(max_diff, d0);
        }
    }
    try testing.expect(max_diff <= 24);
}

