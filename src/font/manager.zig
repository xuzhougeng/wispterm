//! Font loading, glyph caching, and atlas management for AppWindow.
//!
//! Owns all font state: FreeType faces, glyph caches, font atlases,
//! HarfBuzz shaping, fallback font discovery, and cell metrics.
//! Uses AppWindow's GPU context for texture operations.

const std = @import("std");
const builtin = @import("builtin");
const freetype = @import("freetype");
const harfbuzz = @import("harfbuzz");
const sprite = @import("sprite.zig");
const fallback_cache = @import("fallback_cache.zig");
const platform_display = @import("../platform/display.zig");
const font_backend = @import("../platform/font_backend.zig");
const embedded = @import("embedded.zig");
const Config = @import("../config.zig");
const AppWindow = @import("../AppWindow.zig");
const render_diagnostics = @import("../render_diagnostics.zig");

const gpu = AppWindow.gpu;

/// Hard ceiling on a single glyph bitmap dimension (in pixels).
///
/// Real glyphs at any sane font size and DPI stay far below this. A value
/// above it means the face is in a degenerate state — most commonly a bogus
/// DPI computed during a startup resize on some multi-monitor / HiDPI setups
/// (see issue #90) — which would make the size arithmetic below
/// (`width * height [* depth]`, all `u32`) overflow. In a ReleaseFast build
/// that overflow silently wraps to a tiny value, the destination buffer is
/// under-allocated, and the per-row `@memcpy` scribbles past it, corrupting
/// the heap. The corruption later surfaces as an unrelated crash (e.g. deep
/// inside FreeType's autofitter). Rejecting the glyph here keeps that wrapping
/// from ever happening and turns a silent heap smash into a skipped glyph plus
/// a diagnostic log line.
pub const MAX_GLYPH_DIM: u32 = 4096;

pub const FontAtlas = @import("Atlas.zig");

const Theme = Config.Theme;

// ============================================================================
// Types
// ============================================================================

pub const Character = struct {
    // Atlas region (UV coordinates derived from this + atlas size)
    region: FontAtlas.Region,
    size_x: i32,
    size_y: i32,
    bearing_x: i32,
    bearing_y: i32,
    advance: i64,
    valid: bool = false,
    is_color: bool = false, // true if stored in BGRA color atlas (emoji)
};

pub const GlyphUV = struct { u0: f32, v0: f32, u1: f32, v1: f32 };

/// Cached bell emoji glyph (loaded once from color emoji font)
pub const BellCache = struct {
    region: FontAtlas.Region,
    bmp_w: f32,
    bmp_h: f32,
};

// ============================================================================
// Constants
// ============================================================================

pub const DEFAULT_FONT_SIZE: u32 = 14;
pub const MAX_GRAPHEME: usize = 8; // Max codepoints per grapheme cluster (covers flags, ZWJ sequences, etc.)

// ============================================================================
// Globals — threadlocal font state
// ============================================================================

// Cell dimensions (set by preloadCharacters from font metrics)
pub threadlocal var cell_width: f32 = 10;
pub threadlocal var cell_height: f32 = 20;
pub threadlocal var cell_baseline: f32 = 4; // Distance from bottom of cell to baseline
pub threadlocal var cursor_height: f32 = 16; // Height of cursor (ascender portion)
pub threadlocal var box_thickness: u32 = 1; // Thickness for box drawing characters

// Glyph cache using a hashmap for Unicode support
pub threadlocal var glyph_cache: std.AutoHashMapUnmanaged(u32, Character) = .empty;
// Grapheme cluster cache — keyed by hash of full codepoint sequence
pub threadlocal var grapheme_cache: std.AutoHashMapUnmanaged(u64, Character) = .empty;
pub threadlocal var glyph_face: ?freetype.Face = null;
pub threadlocal var icon_face: ?freetype.Face = null; // Platform caption button icon font
pub threadlocal var icon_cache: std.AutoHashMapUnmanaged(u32, Character) = .empty;

// Font atlas — single texture for all glyphs (replaces per-glyph textures)
pub threadlocal var g_atlas: ?FontAtlas = null;
pub threadlocal var g_atlas_texture: gpu.Texture = gpu.Texture.invalid();
pub threadlocal var g_atlas_modified: usize = 0; // Last synced modified counter

// Color atlas — BGRA texture for color emoji (like Ghostty's separate color atlas)
pub threadlocal var g_color_atlas: ?FontAtlas = null;
pub threadlocal var g_color_atlas_texture: gpu.Texture = gpu.Texture.invalid();
pub threadlocal var g_color_atlas_modified: usize = 0;

// Icon atlas — separate atlas for caption button icons
pub threadlocal var g_icon_atlas: ?FontAtlas = null;
pub threadlocal var g_icon_atlas_texture: gpu.Texture = gpu.Texture.invalid();
pub threadlocal var g_icon_atlas_modified: usize = 0;

// UI font — separate face/cache/atlas derived from the terminal font size.
// Avoids scaling artifacts while keeping sidebars and overlays in step with zoom.
pub threadlocal var g_titlebar_face: ?freetype.Face = null;
pub threadlocal var g_titlebar_cache: std.AutoHashMapUnmanaged(u32, Character) = .empty;
pub threadlocal var g_titlebar_atlas: ?FontAtlas = null;
pub threadlocal var g_titlebar_atlas_texture: gpu.Texture = gpu.Texture.invalid();
pub threadlocal var g_titlebar_atlas_modified: usize = 0;
pub threadlocal var g_titlebar_cell_width: f32 = 8;
pub threadlocal var g_titlebar_cell_height: f32 = 14;
pub threadlocal var g_titlebar_baseline: f32 = 3;
/// Bumped by `resetTitlebarGlyphCache`, i.e. whenever titlebar glyph advances
/// may change (UI font family/size/DPI reload). Layout caches built from
/// `loadTitlebarGlyph` advances key on it to invalidate.
pub threadlocal var g_titlebar_generation: u32 = 0;

/// Drop every cached titlebar glyph. The caller owns the face/atlas lifecycle.
pub fn resetTitlebarGlyphCache(allocator: std.mem.Allocator) void {
    g_titlebar_cache.deinit(allocator);
    g_titlebar_cache = .empty;
    g_titlebar_generation +%= 1;
}

// Font fallback system
pub threadlocal var g_ft_lib: ?freetype.Library = null;
pub threadlocal var g_font_discovery: ?*font_backend.FontDiscovery = null;
/// Fallback fonts, each loaded once, plus the codepoint -> font index map and
/// the negative cache. See fallback_cache.zig.
pub threadlocal var g_fallback_fonts: fallback_cache.FallbackCache(LoadedFallback) = .{};
pub threadlocal var g_font_size: u32 = DEFAULT_FONT_SIZE;
pub threadlocal var g_dpi: u32 = platform_display.default_dpi;
pub threadlocal var g_cjk_font_family: ?[]const u8 = null;
pub threadlocal var g_fallback_font_families: ?[]const u8 = null;

// The globals above must never alias config-owned memory: the config that
// carries these strings is deinit'd right after a reload is applied, and the
// globals are read lazily on the next fallback-face lookup. Set them only
// through these setters, which copy into the thread's own buffers.
threadlocal var g_cjk_font_family_buf: [256]u8 = undefined;
threadlocal var g_fallback_font_families_buf: [1024]u8 = undefined;

pub fn setCjkFontFamily(family: ?[]const u8) void {
    const value = family orelse {
        g_cjk_font_family = null;
        return;
    };
    const n = @min(value.len, g_cjk_font_family_buf.len);
    @memcpy(g_cjk_font_family_buf[0..n], value[0..n]);
    g_cjk_font_family = g_cjk_font_family_buf[0..n];
}

pub fn setFallbackFontFamilies(csv: ?[]const u8) void {
    const value = csv orelse {
        g_fallback_font_families = null;
        return;
    };
    const n = @min(value.len, g_fallback_font_families_buf.len);
    @memcpy(g_fallback_font_families_buf[0..n], value[0..n]);
    g_fallback_font_families = g_fallback_font_families_buf[0..n];
}

test "fallback family setters keep a private copy of config-owned strings" {
    // Regression: config reload assigned cfg-owned slices directly to the
    // globals, which dangled once the reloaded Config was deinit'd. The
    // setters must copy, so clobbering the source must not change the values.
    var src: [16]u8 = undefined;
    @memcpy(src[0..6], "Sarasa");
    setCjkFontFamily(src[0..6]);
    @memset(&src, 'x');
    try std.testing.expectEqualStrings("Sarasa", g_cjk_font_family.?);

    @memcpy(src[0..8], "AA, B, C");
    setFallbackFontFamilies(src[0..8]);
    @memset(&src, 'y');
    try std.testing.expectEqualStrings("AA, B, C", g_fallback_font_families.?);

    setCjkFontFamily(null);
    try std.testing.expect(g_cjk_font_family == null);
    setFallbackFontFamilies(null);
    try std.testing.expect(g_fallback_font_families == null);
}

test "fallback family setters truncate values longer than their buffers" {
    const long = @import("../test_data.zig").repeat("x", 2000);
    setCjkFontFamily(long);
    try std.testing.expect(g_cjk_font_family.?.len < long.len);
    setFallbackFontFamilies(long);
    try std.testing.expect(g_fallback_font_families.?.len < long.len);
    setCjkFontFamily(null);
    setFallbackFontFamilies(null);
}

// HarfBuzz shaping state
pub threadlocal var g_hb_buf: ?harfbuzz.Buffer = null;
pub threadlocal var g_hb_font: ?harfbuzz.Font = null; // HB font for primary face

// Bell emoji
pub threadlocal var g_bell_cache: ?BellCache = null;
pub threadlocal var g_bell_emoji_face: ?freetype.Face = null;

// ============================================================================
// Helper functions
// ============================================================================

/// Set a FreeType face to a point size using the current window DPI.
/// High-DPI monitors need a higher-resolution glyph atlas instead of relying on
/// platform display scaling from the baseline DPI.
pub fn setFacePointSize(face: freetype.Face, font_size: u32) !void {
    face.setCharSize(
        0,
        @as(i32, @intCast(font_size)) * 64,
        @intCast(g_dpi),
        @intCast(g_dpi),
    ) catch |err| {
        // Bitmap-only fonts (Apple Color Emoji's sbix strikes etc.) reject
        // FT_Set_Char_Size because they aren't scalable; we have to pick the
        // best matching fixed strike via FT_Select_Size instead. Without this
        // emoji fallback faces fail to load and the cells render blank.
        if (!face.hasFixedSizes()) return err;
        try selectClosestFixedStrike(face, font_size);
    };
}

fn selectClosestFixedStrike(face: freetype.Face, font_size: u32) !void {
    const num = face.handle.*.num_fixed_sizes;
    if (num <= 0) return error.NoFixedSizes;

    // Target pixel-per-em from the requested point size at the active DPI.
    const target_ppem: i32 = @intCast(@divTrunc(font_size * g_dpi + 36, 72));

    var best_idx: i32 = 0;
    var best_diff: i32 = std.math.maxInt(i32);
    var i: i32 = 0;
    while (i < num) : (i += 1) {
        const bs = face.handle.*.available_sizes[@intCast(i)];
        // y_ppem is in 26.6 fixed-point pixels; >>6 gives integer ppem.
        const ppem: i32 = @intCast(bs.y_ppem >> 6);
        const diff: i32 = if (ppem >= target_ppem) ppem - target_ppem else target_ppem - ppem;
        if (diff < best_diff) {
            best_diff = diff;
            best_idx = i;
        }
    }
    try face.selectSize(best_idx);
}

/// Convert FreeType 26.6 fixed-point to f64 (like Ghostty)
fn f26dot6ToF64(v: anytype) f64 {
    return @as(f64, @floatFromInt(v)) / 64.0;
}

const MeasuredFaceMetrics = struct {
    cell_width: f64,
    ascent: f64,
    descent: f64,
    line_gap: f64,
    cap_height: f64,
    ex_height: f64,
    ascii_height: f64,
    ic_width: f64,

    fn lineHeight(self: MeasuredFaceMetrics) f64 {
        return self.ascent - self.descent + self.line_gap;
    }
};

fn glyphBitmapHeight(face: freetype.Face, codepoint: u32) ?f64 {
    const glyph_index = face.getCharIndex(codepoint) orelse return null;
    face.loadGlyph(glyph_index, .{ .target = .normal, .no_autohint = true }) catch return null;
    face.renderGlyph(.normal) catch return null;
    return @floatFromInt(face.handle.*.glyph.*.bitmap.rows);
}

fn measureAsciiHeight(face: freetype.Face) f64 {
    var top: i32 = std.math.maxInt(i32);
    var bottom: i32 = std.math.minInt(i32);
    var found = false;

    for (32..127) |cp| {
        const glyph_index = face.getCharIndex(@intCast(cp)) orelse continue;
        face.loadGlyph(glyph_index, .{ .target = .normal, .no_autohint = true }) catch continue;
        face.renderGlyph(.normal) catch continue;

        const glyph = face.handle.*.glyph;
        const glyph_top = glyph.*.bitmap_top;
        const glyph_bottom = glyph_top - @as(i32, @intCast(glyph.*.bitmap.rows));
        top = @min(top, glyph_top);
        bottom = @max(bottom, glyph_bottom);
        found = true;
    }

    if (!found) return 0;
    return @floatFromInt(top - bottom);
}

fn measureFaceMetrics(face: freetype.Face) MeasuredFaceMetrics {
    const size_metrics = face.handle.*.size.*.metrics;
    const px_per_em: f64 = @floatFromInt(size_metrics.y_ppem);
    const units_per_em: f64 = blk: {
        if (face.getSfntTable(.head)) |head| break :blk @floatFromInt(head.Units_Per_EM);
        if (face.handle.*.face_flags & freetype.c.FT_FACE_FLAG_SCALABLE != 0) {
            break :blk @floatFromInt(face.handle.*.units_per_EM);
        }
        break :blk @floatFromInt(size_metrics.y_ppem);
    };
    const px_per_unit = px_per_em / units_per_em;

    const ascent: f64, const descent: f64, const line_gap: f64 = vertical_metrics: {
        const hhea_ = face.getSfntTable(.hhea);
        const os2_ = face.getSfntTable(.os2);

        const hhea = hhea_ orelse {
            const ft_ascender = f26dot6ToF64(size_metrics.ascender);
            const ft_descender = f26dot6ToF64(size_metrics.descender);
            const ft_height = f26dot6ToF64(size_metrics.height);
            break :vertical_metrics .{
                ft_ascender,
                ft_descender,
                ft_height + ft_descender - ft_ascender,
            };
        };

        const hhea_ascent: f64 = @floatFromInt(hhea.Ascender);
        const hhea_descent: f64 = @floatFromInt(hhea.Descender);
        const hhea_line_gap: f64 = @floatFromInt(hhea.Line_Gap);

        const os2 = os2_ orelse break :vertical_metrics .{
            hhea_ascent * px_per_unit,
            hhea_descent * px_per_unit,
            hhea_line_gap * px_per_unit,
        };

        if (os2.version == 0xFFFF) break :vertical_metrics .{
            hhea_ascent * px_per_unit,
            hhea_descent * px_per_unit,
            hhea_line_gap * px_per_unit,
        };

        const os2_ascent: f64 = @floatFromInt(os2.sTypoAscender);
        const os2_descent: f64 = @floatFromInt(os2.sTypoDescender);
        const os2_line_gap: f64 = @floatFromInt(os2.sTypoLineGap);

        if (os2.fsSelection & (1 << 7) != 0) break :vertical_metrics .{
            os2_ascent * px_per_unit,
            os2_descent * px_per_unit,
            os2_line_gap * px_per_unit,
        };

        if (hhea.Ascender != 0 or hhea.Descender != 0) break :vertical_metrics .{
            hhea_ascent * px_per_unit,
            hhea_descent * px_per_unit,
            hhea_line_gap * px_per_unit,
        };

        if (os2_ascent != 0 or os2_descent != 0) break :vertical_metrics .{
            os2_ascent * px_per_unit,
            os2_descent * px_per_unit,
            os2_line_gap * px_per_unit,
        };

        const win_ascent: f64 = @floatFromInt(os2.usWinAscent);
        const win_descent: f64 = @floatFromInt(os2.usWinDescent);
        break :vertical_metrics .{
            win_ascent * px_per_unit,
            -win_descent * px_per_unit,
            0.0,
        };
    };

    var max_advance: f64 = 0;
    for (32..127) |cp| {
        const glyph_index = face.getCharIndex(@intCast(cp)) orelse continue;
        face.loadGlyph(glyph_index, .{ .target = .normal, .no_autohint = true }) catch continue;
        const advance = f26dot6ToF64(face.handle.*.glyph.*.advance.x);
        max_advance = @max(max_advance, advance);
    }

    const cap_height = glyphBitmapHeight(face, 'H') orelse (0.75 * ascent);
    const ex_height = glyphBitmapHeight(face, 'x') orelse (0.75 * cap_height);
    const ascii_height = blk: {
        const measured = measureAsciiHeight(face);
        break :blk if (measured > 0) measured else 1.5 * cap_height;
    };
    const ic_width = blk: {
        const glyph_index = face.getCharIndex(0x6C34) orelse break :blk @min(ascii_height, 2.0 * max_advance);
        face.loadGlyph(glyph_index, .{ .target = .normal, .no_autohint = true }) catch break :blk @min(ascii_height, 2.0 * max_advance);
        break :blk f26dot6ToF64(face.handle.*.glyph.*.advance.x);
    };

    return .{
        .cell_width = max_advance,
        .ascent = ascent,
        .descent = descent,
        .line_gap = line_gap,
        .cap_height = cap_height,
        .ex_height = ex_height,
        .ascii_height = ascii_height,
        .ic_width = ic_width,
    };
}

fn isCjkCodepoint(codepoint: u32) bool {
    return (codepoint >= 0x2E80 and codepoint <= 0x2FDF) or
        (codepoint >= 0x3000 and codepoint <= 0x30FF) or
        (codepoint >= 0x31C0 and codepoint <= 0x31EF) or
        (codepoint >= 0x3400 and codepoint <= 0x4DBF) or
        (codepoint >= 0x4E00 and codepoint <= 0x9FFF) or
        (codepoint >= 0xAC00 and codepoint <= 0xD7AF) or
        (codepoint >= 0xF900 and codepoint <= 0xFAFF) or
        (codepoint >= 0xFE30 and codepoint <= 0xFE6F) or
        (codepoint >= 0xFF00 and codepoint <= 0xFFEF) or
        (codepoint >= 0x20000 and codepoint <= 0x2FA1F);
}

fn preferredFallbackFamilies(codepoint: u32) []const []const u8 {
    if (isCjkCodepoint(codepoint)) {
        if (builtin.os.tag == .macos) {
            // PingFang is the only CJK font guaranteed present on a stock macOS,
            // but macOS 26 relocated it under PrivateFrameworks/.../Reserved as a
            // .ttc whose path FreeType cannot open (FT_New_Face fails) — which is
            // why CJK rendered as tofu. openFallbackFreetypeFace now loads such
            // fonts from CoreText-extracted sfnt bytes, so list PingFang first
            // (it resolves on every machine). Public optional families and
            // third-party installs follow as nicer monospace alternatives.
            return &.{
                "PingFang SC",
                "PingFang TC",
                "PingFang HK",
                "Hiragino Sans GB",
                "Songti SC",
                "Heiti SC",
                "STHeiti",
                "Hiragino Sans",
                "Apple SD Gothic Neo",
                "Sarasa Mono SC",
                "Noto Sans CJK SC",
            };
        }
        return &.{
            "Maple Mono NF CN",
            "Sarasa Mono SC",
            "Sarasa Fixed SC",
            "LXGW WenKai Mono",
            "Noto Sans Mono CJK SC",
            "Noto Sans CJK SC",
            "Microsoft YaHei UI",
            "Microsoft YaHei",
            "DengXian",
            "NSimSun",
            "SimSun",
        };
    }

    return &.{};
}

fn trimAsciiSpaces(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, " \t\r");
}

fn findConfiguredFallbackFont(discovery: *font_backend.FontDiscovery, codepoint: u32) ?*font_backend.FallbackFont {
    if (isCjkCodepoint(codepoint)) {
        if (g_cjk_font_family) |family_name| {
            const trimmed = trimAsciiSpaces(family_name);
            if (trimmed.len > 0) {
                const maybe_font = discovery.findFont(trimmed, .NORMAL, .NORMAL) catch null;
                if (maybe_font) |font| {
                    if (font.hasCharacter(codepoint)) return font;
                    font.release();
                }
            }
        }
    }

    if (g_fallback_font_families) |csv| {
        var it = std.mem.splitScalar(u8, csv, ',');
        while (it.next()) |family_name| {
            const trimmed = trimAsciiSpaces(family_name);
            if (trimmed.len == 0) continue;
            const maybe_font = discovery.findFont(trimmed, .NORMAL, .NORMAL) catch null;
            if (maybe_font) |font| {
                if (font.hasCharacter(codepoint)) return font;
                font.release();
            }
        }
    }

    return null;
}

/// Size adjustment for a whole fallback face (Ghostty's default `ic_width`
/// fallback adjustment): computed from face metrics only, since one face now
/// serves every codepoint it covers.
fn fallbackScaleFactor(primary: freetype.Face, fallback: freetype.Face) f64 {
    const primary_metrics = measureFaceMetrics(primary);
    const fallback_metrics = measureFaceMetrics(fallback);
    const fallback_has_ideograph = (fallback.getCharIndex(0x6C34) orelse 0) != 0;
    return fallback_cache.sizeAdjustRatio(
        primary_metrics.ic_width,
        primary_metrics.ex_height,
        fallback_metrics.ic_width,
        fallback_metrics.ex_height,
        fallback_has_ideograph,
    );
}

fn glyphTargetForCodepoint(codepoint: u32) freetype.LoadFlags.Target {
    return if (isCjkCodepoint(codepoint)) .normal else .light;
}

/// Returns true if the codepoint is a Regional Indicator Symbol (used for flag emoji).
pub fn isRegionalIndicator(cp: u21) bool {
    return cp >= 0x1F1E6 and cp <= 0x1F1FF;
}

/// Hash a grapheme cluster (base codepoint + extra codepoints) for cache lookup.
pub fn graphemeHash(base_cp: u21, extra: []const u21) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(std.mem.asBytes(&base_cp));
    for (extra) |cp| {
        h.update(std.mem.asBytes(&cp));
    }
    return h.final();
}

/// Compute UV coordinates from an atlas region and atlas size.
pub fn glyphUV(region: FontAtlas.Region, atlas_size: f32) GlyphUV {
    return .{
        .u0 = @as(f32, @floatFromInt(region.x)) / atlas_size,
        .v0 = @as(f32, @floatFromInt(region.y)) / atlas_size,
        .u1 = @as(f32, @floatFromInt(region.x + region.width)) / atlas_size,
        .v1 = @as(f32, @floatFromInt(region.y + region.height)) / atlas_size,
    };
}

pub fn getGlyphInfo(codepoint: u32) ?Character {
    return glyph_cache.get(codepoint);
}

pub fn indexToRgb(color_idx: u8) [3]f32 {
    // Use theme palette for colors 0-15
    if (color_idx < 16) {
        return AppWindow.g_theme.palette[color_idx];
    } else if (color_idx < 232) {
        // 216 color cube (6x6x6): indices 16-231
        const idx = color_idx - 16;
        const r = idx / 36;
        const g = (idx / 6) % 6;
        const b = idx % 6;
        return .{
            if (r == 0) 0.0 else (@as(f32, @floatFromInt(r)) * 40.0 + 55.0) / 255.0,
            if (g == 0) 0.0 else (@as(f32, @floatFromInt(g)) * 40.0 + 55.0) / 255.0,
            if (b == 0) 0.0 else (@as(f32, @floatFromInt(b)) * 40.0 + 55.0) / 255.0,
        };
    } else {
        // Grayscale: indices 232-255 (24 shades)
        const gray = (@as(f32, @floatFromInt(color_idx - 232)) * 10.0 + 8.0) / 255.0;
        return .{ gray, gray, gray };
    }
}

// ============================================================================
// Atlas management
// ============================================================================

/// Pack a bitmap into an atlas (growing if necessary), returning the region.
/// `src_buffer` may be null for zero-size bitmaps (returns a zero-size region).
/// `src_pitch` is the stride of the source bitmap in bytes (may differ from width).
/// `mono` marks a 1-bit-per-pixel source (FT_PIXEL_MODE_MONO), e.g. the embedded
/// bitmap strikes SimSun/NSimSun carry at 12-17 ppem (#647).
pub fn packBitmapIntoAtlas(
    atlas_ptr: *?FontAtlas,
    alloc: std.mem.Allocator,
    width: u32,
    height: u32,
    src_buffer: ?[*]const u8,
    src_pitch: u32,
    mono: bool,
) ?FontAtlas.Region {
    // Zero-size glyph (e.g., space) — return a trivial region
    if (width == 0 or height == 0) {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }

    // Reject degenerate bitmap sizes before any size arithmetic (see #90).
    if (width > MAX_GLYPH_DIM or height > MAX_GLYPH_DIM) {
        render_diagnostics.log(
            "atlas-pack reject oversized glyph {}x{} (max={}) dpi={} font_size={}",
            .{ width, height, MAX_GLYPH_DIM, g_dpi, g_font_size },
        );
        return null;
    }

    // Ensure atlas exists
    if (atlas_ptr.* == null) {
        atlas_ptr.* = FontAtlas.init(alloc, 512, .grayscale) catch return null;
    }
    var atlas = &atlas_ptr.*.?;

    // Copy source bitmap to tightly-packed buffer (FreeType pitch may != width).
    // `width`/`height` are bounded by MAX_GLYPH_DIM above, so the usize product
    // cannot overflow.
    const tight = alloc.alloc(u8, @as(usize, width) * height) catch return null;
    defer alloc.free(tight);
    const src = src_buffer orelse return null;
    copyGlyphRows(tight, src, width, height, src_pitch, mono);

    // Try to reserve space; grow atlas if full (up to reasonable max)
    var region = atlas.reserve(alloc, width, height) catch |err| switch (err) {
        error.AtlasFull => blk: {
            const new_size = atlas.size * 2;
            if (new_size > 8192) return null; // Safety cap
            std.debug.print("Atlas full ({0}x{0}), growing to {1}x{1}\n", .{ atlas.size, new_size });
            atlas.grow(alloc, new_size) catch return null;
            break :blk atlas.reserve(alloc, width, height) catch return null;
        },
        else => return null,
    };

    // Copy pixels into atlas
    atlas.set(region, tight);

    // Ensure region dimensions match what we asked for
    region.width = width;
    region.height = height;

    return region;
}

/// Copy a FreeType bitmap into a tight 8-bit coverage buffer. A 1bpp (mono)
/// source is expanded to 0/255 per pixel; copying its packed bytes as gray
/// coverage is what drew SimSun CJK as hatched garbage.
fn copyGlyphRows(dst: []u8, src: [*]const u8, width: u32, height: u32, src_pitch: u32, mono: bool) void {
    for (0..height) |row| {
        const line = src[row * src_pitch ..];
        const out = dst[row * width ..][0..width];
        if (!mono) {
            @memcpy(out, line[0..width]);
            continue;
        }
        for (out, 0..) |*px, x| {
            const bit = (line[x / 8] >> @intCast(7 - x % 8)) & 1;
            px.* = if (bit != 0) 255 else 0;
        }
    }
}

test "copyGlyphRows expands 1bpp mono bitmaps and copies gray rows by pitch" {
    var out: [2 * 10]u8 = undefined;
    // Two 10px mono rows, pitch 2: 0b1010_0000 0b01xx_xxxx, then 0b0000_0001 0b10xx_xxxx.
    const mono_src = [_]u8{ 0b1010_0000, 0b0100_0000, 0b0000_0001, 0b1000_0000 };
    copyGlyphRows(&out, &mono_src, 10, 2, 2, true);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 255, 0, 0, 0, 0, 0, 0, 255 }, out[0..10]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 255, 255, 0 }, out[10..20]);

    var gray: [2 * 2]u8 = undefined;
    const gray_src = [_]u8{ 1, 2, 99, 3, 4, 99 }; // pitch 3 > width 2
    copyGlyphRows(&gray, &gray_src, 2, 2, 3, false);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, &gray);
}

/// Pack a tightly-packed pixel buffer into an atlas (no pitch conversion needed).
pub fn packPixelsIntoAtlas(
    atlas_ptr: *?FontAtlas,
    alloc: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: []const u8,
) ?FontAtlas.Region {
    if (width == 0 or height == 0) {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }

    // Reject degenerate sizes before any atlas arithmetic (see #90).
    if (width > MAX_GLYPH_DIM or height > MAX_GLYPH_DIM) {
        render_diagnostics.log(
            "atlas-pack-pixels reject oversized {}x{} (max={}) dpi={} font_size={}",
            .{ width, height, MAX_GLYPH_DIM, g_dpi, g_font_size },
        );
        return null;
    }

    if (atlas_ptr.* == null) {
        atlas_ptr.* = FontAtlas.init(alloc, 512, .grayscale) catch return null;
    }
    var atlas = &atlas_ptr.*.?;

    var region = atlas.reserve(alloc, width, height) catch |err| switch (err) {
        error.AtlasFull => blk: {
            const new_size = atlas.size * 2;
            if (new_size > 8192) return null;
            std.debug.print("Atlas full ({0}x{0}), growing to {1}x{1}\n", .{ atlas.size, new_size });
            atlas.grow(alloc, new_size) catch return null;
            break :blk atlas.reserve(alloc, width, height) catch return null;
        },
        else => return null,
    };

    atlas.set(region, pixels);
    region.width = width;
    region.height = height;

    return region;
}

/// Pack a BGRA color bitmap into the color emoji atlas.
/// Handles pitch != width*4 (FreeType BGRA bitmaps may have padding).
pub fn packColorBitmapIntoAtlas(
    alloc: std.mem.Allocator,
    width: u32,
    height: u32,
    src_buffer: ?[*]const u8,
    src_pitch: u32,
) ?FontAtlas.Region {
    if (width == 0 or height == 0) {
        return .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    }

    // Reject degenerate bitmap sizes before any size arithmetic (see #90).
    if (width > MAX_GLYPH_DIM or height > MAX_GLYPH_DIM) {
        render_diagnostics.log(
            "atlas-pack-color reject oversized {}x{} (max={}) dpi={} font_size={}",
            .{ width, height, MAX_GLYPH_DIM, g_dpi, g_font_size },
        );
        return null;
    }

    if (g_color_atlas == null) {
        g_color_atlas = FontAtlas.init(alloc, 512, .bgra) catch return null;
    }
    var atlas = &g_color_atlas.?;

    // Copy source bitmap to tightly-packed BGRA buffer. `width`/`height` are
    // bounded by MAX_GLYPH_DIM above, so the usize product cannot overflow.
    const depth: u32 = 4; // BGRA
    const tight = alloc.alloc(u8, @as(usize, width) * height * depth) catch return null;
    defer alloc.free(tight);
    const src = src_buffer orelse return null;
    for (0..height) |row| {
        const src_offset = row * src_pitch;
        const dst_offset = row * width * depth;
        @memcpy(tight[dst_offset..][0 .. width * depth], src[src_offset..][0 .. width * depth]);
    }

    var region = atlas.reserve(alloc, width, height) catch |err| switch (err) {
        error.AtlasFull => blk: {
            const new_size = atlas.size * 2;
            if (new_size > 8192) return null;
            std.debug.print("Color atlas full ({0}x{0}), growing to {1}x{1}\n", .{ atlas.size, new_size });
            atlas.grow(alloc, new_size) catch return null;
            break :blk atlas.reserve(alloc, width, height) catch return null;
        },
        else => return null,
    };

    atlas.set(region, tight);
    region.width = width;
    region.height = height;

    return region;
}

/// True when any of this thread's atlases has CPU pixel writes the GPU
/// texture has not seen yet (mirrors syncAtlasTexture's modified check).
/// Glyphs are rasterized lazily DURING a frame's cell rebuild and overlay
/// draws — after that frame's top-of-frame syncAtlasTexture already ran — so
/// the presented frame sampled stale textures. The render gate uses this to
/// schedule one follow-up frame; without it the event-driven idle loop can
/// freeze the garbled frame on screen (e.g. the first emoji a window shows).
pub fn atlasSyncPending() bool {
    if (g_atlas) |a| {
        if (a.modified.load(.monotonic) > g_atlas_modified) return true;
    }
    if (g_color_atlas) |a| {
        if (a.modified.load(.monotonic) > g_color_atlas_modified) return true;
    }
    if (g_icon_atlas) |a| {
        if (a.modified.load(.monotonic) > g_icon_atlas_modified) return true;
    }
    if (g_titlebar_atlas) |a| {
        if (a.modified.load(.monotonic) > g_titlebar_atlas_modified) return true;
    }
    return false;
}

/// Sync the font atlas CPU data to the GPU texture.
/// Called once per frame before rendering. Only uploads if the atlas was modified.
/// Supports both grayscale and BGRA atlas formats.
pub fn syncAtlasTexture(atlas_ptr: *?FontAtlas, texture_ptr: *gpu.Texture, modified_ptr: *usize) void {
    const atlas = atlas_ptr.*.?;
    const modified = atlas.modified.load(.monotonic);
    if (modified <= modified_ptr.*) return;

    const size: c_int = @intCast(atlas.size);

    // FreeType color emoji bitmaps are BGRA byte order; the active backend
    // maps that source layout to its native texture upload path.
    const texture_format: gpu.TextureFormat = if (atlas.format == .bgra) .bgra8 else .r8;
    const upload_opts = gpu.Texture.Upload{
        .format = texture_format,
        .sampler = .linear_clamp,
        .unpack_alignment = 1,
    };

    if (!texture_ptr.*.isValid()) {
        const tex = gpu.Texture.create();
        texture_ptr.* = tex;
        tex.upload2D(size, size, atlas.data.ptr, upload_opts);
    } else {
        const tex = texture_ptr.*;
        if (tex.levelWidth() < size) {
            texture_ptr.*.destroy();
            const new_tex = gpu.Texture.create();
            texture_ptr.* = new_tex;
            new_tex.upload2D(size, size, atlas.data.ptr, upload_opts);
        } else {
            tex.subImage2D(0, 0, size, size, atlas.data.ptr, upload_opts);
        }
    }

    modified_ptr.* = modified;
}

// ============================================================================
// Glyph loading
// ============================================================================

pub fn loadGlyph(codepoint: u32) ?Character {
    // Check if already cached
    if (glyph_cache.get(codepoint)) |ch| {
        return ch;
    }

    const alloc = AppWindow.g_allocator orelse return null;

    // Try sprite rendering first for special characters
    if (sprite.isSprite(codepoint)) {
        if (loadSpriteGlyph(codepoint, alloc)) |char_data| {
            glyph_cache.put(alloc, codepoint, char_data) catch return null;
            return char_data;
        }
    }

    // Fall back to FreeType font rendering
    const primary_face = glyph_face orelse return null;

    // Get glyph index for this codepoint from primary font
    var glyph_index = primary_face.getCharIndex(codepoint) orelse 0;
    var face_to_use = primary_face;

    // If glyph is missing (index 0), try to find a fallback font
    if (glyph_index == 0) {
        if (findOrLoadFallbackFace(codepoint, alloc)) |fallback| {
            const fallback_index = fallback.getCharIndex(codepoint) orelse 0;
            if (fallback_index != 0) {
                glyph_index = fallback_index;
                face_to_use = fallback;
            }
        }
    }

    // If still no glyph found, don't render the .notdef tofu box
    if (glyph_index == 0) return null;

    // Detect if this face has color glyphs (emoji fonts like Segoe UI Emoji, Noto Color Emoji).
    // Like Ghostty, we set FT_LOAD_COLOR so FreeType renders BGRA bitmaps for color glyphs.
    const is_color_face = face_to_use.hasColor();
    const target = glyphTargetForCodepoint(codepoint);
    face_to_use.loadGlyph(@intCast(glyph_index), .{
        .target = target,
        .color = is_color_face,
        .no_autohint = true,
    }) catch return null;
    face_to_use.renderGlyph(if (isCjkCodepoint(codepoint)) .normal else .light) catch return null;

    const glyph = face_to_use.handle.*.glyph;
    const bitmap = glyph.*.bitmap;

    // Check if this glyph actually rendered as BGRA (color emoji)
    const is_color_glyph = bitmap.pixel_mode == freetype.c.FT_PIXEL_MODE_BGRA;

    if (is_color_glyph) {
        // Color emoji — pack into BGRA atlas
        const region = packColorBitmapIntoAtlas(
            alloc,
            bitmap.width,
            bitmap.rows,
            bitmap.buffer,
            @intCast(@as(c_uint, @intCast(@abs(bitmap.pitch)))),
        ) orelse return null;

        // Scale color emoji to fit cell height (like Ghostty's constraint system)
        // Color emoji bitmaps are often much larger than the cell, so we record
        // the original bitmap size and let the renderer scale them.
        const char_data = Character{
            .region = region,
            .size_x = @intCast(bitmap.width),
            .size_y = @intCast(bitmap.rows),
            .bearing_x = glyph.*.bitmap_left,
            .bearing_y = glyph.*.bitmap_top,
            .advance = glyph.*.advance.x,
            .valid = true,
            .is_color = true,
        };

        glyph_cache.put(alloc, codepoint, char_data) catch return null;
        return char_data;
    }

    // Grayscale glyph — pack into grayscale atlas
    const region = packBitmapIntoAtlas(
        &g_atlas,
        alloc,
        bitmap.width,
        bitmap.rows,
        bitmap.buffer,
        @intCast(bitmap.pitch),
        bitmap.pixel_mode == freetype.c.FT_PIXEL_MODE_MONO,
    ) orelse return null;

    const char_data = Character{
        .region = region,
        .size_x = @intCast(bitmap.width),
        .size_y = @intCast(bitmap.rows),
        .bearing_x = glyph.*.bitmap_left,
        .bearing_y = glyph.*.bitmap_top,
        .advance = glyph.*.advance.x,
        .valid = true,
    };

    // Store in cache
    glyph_cache.put(alloc, codepoint, char_data) catch return null;

    return char_data;
}

/// Load a glyph for a grapheme cluster (multi-codepoint emoji) using HarfBuzz shaping.
/// The cluster is: base_cp followed by extra_cps[0..extra_len].
/// HarfBuzz shapes the sequence into the correct glyph (flags, skin tones, ZWJ, VS16, etc.)
pub fn loadGraphemeGlyph(base_cp: u21, extra_cps: []const u21) ?Character {
    const hash = graphemeHash(base_cp, extra_cps);

    // Check grapheme cache first
    if (grapheme_cache.get(hash)) |ch| {
        return ch;
    }

    const alloc = AppWindow.g_allocator orelse {
        return null;
    };
    var hb_buf = g_hb_buf orelse {
        return null;
    };

    // Build the full codepoint sequence: base + extras
    var codepoints: [1 + MAX_GRAPHEME]u32 = undefined;
    codepoints[0] = @intCast(base_cp);
    for (extra_cps, 0..) |cp, i| {
        codepoints[1 + i] = @intCast(cp);
    }
    const total_len = 1 + extra_cps.len;

    // Try primary face first, then fallback
    const primary_face = glyph_face orelse return null;
    var face_to_use = primary_face;
    var hb_font = g_hb_font orelse return null;

    // For multi-codepoint grapheme clusters (emoji sequences), we try the fallback
    // font (typically an emoji font like Segoe UI Emoji) FIRST, because the primary
    // monospace font will shape regional indicators / skin tones as separate glyphs
    // (not composed), and we'd never fall back. The emoji font has GSUB ligatures
    // that compose these sequences into single glyphs.
    var glyph_infos: []harfbuzz.GlyphInfo = &.{};
    var tried_fallback = false;

    if (findOrLoadFallback(@intCast(base_cp), alloc)) |fallback_index| {
        const fallback_face = g_fallback_fonts.at(fallback_index).font.face;
        if (fallback_face.hasColor()) {
            // Emoji/color font — try this first for grapheme clusters
            const fb_hb_font = fallbackHbFont(fallback_index);

            if (fb_hb_font) |fb_font| {
                hb_buf.reset();
                hb_buf.addCodepoints(codepoints[0..total_len]);
                hb_buf.guessSegmentProperties();
                harfbuzz.shape(fb_font, hb_buf, &.{});

                glyph_infos = hb_buf.getGlyphInfos();
                tried_fallback = true;

                // Check if the emoji font successfully composed the sequence
                // (produced a non-.notdef glyph)
                if (glyph_infos.len > 0 and glyph_infos[0].codepoint != 0) {
                    face_to_use = fallback_face;
                    hb_font = fb_font;
                } else {
                    // Emoji font didn't help, will try primary below
                    glyph_infos = &.{};
                }
            }
        }
    } else {}

    // If fallback didn't produce a result, try primary font
    if (glyph_infos.len == 0) {
        hb_buf.reset();
        hb_buf.addCodepoints(codepoints[0..total_len]);
        hb_buf.guessSegmentProperties();
        harfbuzz.shape(hb_font, hb_buf, &.{});
        glyph_infos = hb_buf.getGlyphInfos();

        // If primary also failed, try non-color fallback
        if (!tried_fallback and (glyph_infos.len == 0 or glyph_infos[0].codepoint == 0)) {
            if (findOrLoadFallback(@intCast(base_cp), alloc)) |fallback_index| {
                const fallback_face = g_fallback_fonts.at(fallback_index).font.face;
                const fb_hb_font = fallbackHbFont(fallback_index);

                if (fb_hb_font) |fb_font| {
                    hb_buf.reset();
                    hb_buf.addCodepoints(codepoints[0..total_len]);
                    hb_buf.guessSegmentProperties();
                    harfbuzz.shape(fb_font, hb_buf, &.{});

                    glyph_infos = hb_buf.getGlyphInfos();
                    if (glyph_infos.len > 0 and glyph_infos[0].codepoint != 0) {
                        face_to_use = fallback_face;
                        hb_font = fb_font;
                    }
                }
            }
        }
    }

    if (glyph_infos.len == 0 or glyph_infos[0].codepoint == 0) {
        return null;
    }

    // Use the first shaped glyph (HarfBuzz composes the sequence into one glyph for emoji)
    const shaped_glyph_index = glyph_infos[0].codepoint;

    // Render the glyph via FreeType using the glyph index from HarfBuzz
    const is_color_face = face_to_use.hasColor();
    const target = glyphTargetForCodepoint(@intCast(base_cp));
    face_to_use.loadGlyph(@intCast(shaped_glyph_index), .{
        .target = target,
        .color = is_color_face,
        .no_autohint = true,
    }) catch return null;
    face_to_use.renderGlyph(if (isCjkCodepoint(@intCast(base_cp))) .normal else .light) catch return null;

    const glyph = face_to_use.handle.*.glyph;
    const bitmap = glyph.*.bitmap;

    const is_color_glyph = bitmap.pixel_mode == freetype.c.FT_PIXEL_MODE_BGRA;

    if (is_color_glyph) {
        const region = packColorBitmapIntoAtlas(
            alloc,
            bitmap.width,
            bitmap.rows,
            bitmap.buffer,
            @intCast(@as(c_uint, @intCast(@abs(bitmap.pitch)))),
        ) orelse return null;

        const char_data = Character{
            .region = region,
            .size_x = @intCast(bitmap.width),
            .size_y = @intCast(bitmap.rows),
            .bearing_x = glyph.*.bitmap_left,
            .bearing_y = glyph.*.bitmap_top,
            .advance = glyph.*.advance.x,
            .valid = true,
            .is_color = true,
        };
        grapheme_cache.put(alloc, hash, char_data) catch return null;
        return char_data;
    }

    // Grayscale glyph
    const region = packBitmapIntoAtlas(
        &g_atlas,
        alloc,
        bitmap.width,
        bitmap.rows,
        bitmap.buffer,
        @intCast(bitmap.pitch),
        bitmap.pixel_mode == freetype.c.FT_PIXEL_MODE_MONO,
    ) orelse return null;

    const char_data = Character{
        .region = region,
        .size_x = @intCast(bitmap.width),
        .size_y = @intCast(bitmap.rows),
        .bearing_x = glyph.*.bitmap_left,
        .bearing_y = glyph.*.bitmap_top,
        .advance = glyph.*.advance.x,
        .valid = true,
    };
    grapheme_cache.put(alloc, hash, char_data) catch return null;
    return char_data;
}

pub fn loadSpriteGlyph(codepoint: u32, alloc: std.mem.Allocator) ?Character {
    const metrics = sprite.Metrics{
        .cell_width = @intFromFloat(cell_width),
        .cell_height = @intFromFloat(cell_height),
        .box_thickness = box_thickness,
    };

    var result = sprite.renderSprite(alloc, codepoint, metrics) catch return null;
    if (result == null) return null;

    defer result.?.deinit();

    const r = result.?;

    // Extract only the trimmed region for the texture (like Ghostty's writeAtlas)
    // We need to copy row by row since the trimmed region is smaller than the surface
    var trimmed_data = alloc.alloc(u8, r.width * r.height) catch return null;
    defer alloc.free(trimmed_data);

    const src_stride = r.surface_width;
    for (0..r.height) |y| {
        const src_y = y + r.clip_top;
        const src_start = src_y * src_stride + r.clip_left;
        const dst_start = y * r.width;
        @memcpy(trimmed_data[dst_start..][0..r.width], r.data[src_start..][0..r.width]);
    }

    // Pack into font atlas
    const region = packPixelsIntoAtlas(&g_atlas, alloc, @intCast(r.width), @intCast(r.height), trimmed_data) orelse return null;

    // Calculate glyph offsets like Ghostty does:
    // Ghostty: offset_x = clip_left - padding_x
    // Ghostty: offset_y = region.height + clip_bottom - padding_y
    //
    // Ghostty's offset_y is the distance from cell BOTTOM to glyph TOP.
    //
    // Our renderChar formula: y0 = y + cell_baseline - (size_y - bearing_y)
    //                         glyph_top = y0 + size_y = y + cell_baseline + bearing_y
    //
    // We want glyph_top = y + offset_y (cell bottom + distance to glyph top)
    // So: y + cell_baseline + bearing_y = y + offset_y
    // Thus: bearing_y = offset_y - cell_baseline
    const offset_x: i32 = @as(i32, @intCast(r.clip_left)) - @as(i32, @intCast(r.padding_x));
    var offset_y: i32 = @as(i32, @intCast(r.height + r.clip_bottom)) - @as(i32, @intCast(r.padding_y));
    const baseline_i: i32 = @intFromFloat(cell_baseline);

    // For braille (no trim, no padding), offset_y = cell_height, meaning glyph top = cell top.
    // But braille should sit ON the baseline like text, not fill from cell top.
    // Experimentally: subtracting full baseline (6) is too low, 0 is too high.
    // Try half the baseline as a compromise.
    if (codepoint >= 0x2800 and codepoint <= 0x28FF) {
        offset_y -= @divFloor(baseline_i, 2);
    }

    const bearing_y = offset_y - baseline_i;

    return Character{
        .region = region,
        .size_x = @intCast(r.width),
        .size_y = @intCast(r.height),
        .bearing_x = offset_x,
        .bearing_y = bearing_y,
        .advance = @as(i64, @intCast(r.cell_width)) << 6, // Cell width in 26.6 fixed point
        .valid = true,
    };
}

/// Load a glyph for the titlebar (14pt, separate cache/atlas).
pub fn loadTitlebarGlyph(codepoint: u32) ?Character {
    if (g_titlebar_cache.get(codepoint)) |ch| return ch;

    const alloc = AppWindow.g_allocator orelse return null;
    const face = g_titlebar_face orelse return null;

    var glyph_index = face.getCharIndex(codepoint) orelse 0;
    var face_to_use = face;

    // Try fallback for missing glyphs
    if (glyph_index == 0) {
        if (findOrLoadFallbackFace(codepoint, alloc)) |fallback| {
            const fi = fallback.getCharIndex(codepoint) orelse 0;
            if (fi != 0) {
                glyph_index = fi;
                face_to_use = fallback;
            }
        }
    }

    const target = glyphTargetForCodepoint(codepoint);
    face_to_use.loadGlyph(@intCast(glyph_index), .{ .target = target, .no_autohint = true }) catch return null;
    face_to_use.renderGlyph(if (isCjkCodepoint(codepoint)) .normal else .light) catch return null;

    const glyph = face_to_use.handle.*.glyph;
    const bitmap = glyph.*.bitmap;
    const region = packBitmapIntoAtlas(
        &g_titlebar_atlas,
        alloc,
        bitmap.width,
        bitmap.rows,
        bitmap.buffer,
        @intCast(bitmap.pitch),
        bitmap.pixel_mode == freetype.c.FT_PIXEL_MODE_MONO,
    ) orelse return null;

    const ch = Character{
        .region = region,
        .size_x = @intCast(bitmap.width),
        .size_y = @intCast(bitmap.rows),
        .bearing_x = glyph.*.bitmap_left,
        .bearing_y = glyph.*.bitmap_top,
        .advance = glyph.*.advance.x,
        .valid = true,
    };

    g_titlebar_cache.put(alloc, codepoint, ch) catch return null;
    return ch;
}

/// Load a glyph from the platform caption icon font.
pub fn loadIconGlyph(codepoint: u32) ?Character {
    if (icon_cache.get(codepoint)) |ch| return ch;

    const face = icon_face orelse return null;
    const alloc = AppWindow.g_allocator orelse return null;

    const glyph_index = face.getCharIndex(codepoint) orelse return null;
    if (glyph_index == 0) return null;

    // Native (non-autofit) hinting for the icon font. no_autohint avoids the
    // FreeType autofitter, which faults (af_*_metrics_init) on macOS x86_64.
    face.loadGlyph(@intCast(glyph_index), .{ .target = .normal, .no_autohint = true }) catch return null;
    face.renderGlyph(.normal) catch return null;

    const glyph = face.handle.*.glyph;
    const bitmap = glyph.*.bitmap;

    // Pack into icon atlas
    const region = packBitmapIntoAtlas(
        &g_icon_atlas,
        alloc,
        bitmap.width,
        bitmap.rows,
        bitmap.buffer,
        @intCast(bitmap.pitch),
        bitmap.pixel_mode == freetype.c.FT_PIXEL_MODE_MONO,
    ) orelse return null;

    const ch = Character{
        .region = region,
        .size_x = @intCast(bitmap.width),
        .size_y = @intCast(bitmap.rows),
        .bearing_x = @intCast(glyph.*.bitmap_left),
        .bearing_y = @intCast(glyph.*.bitmap_top),
        .advance = @intCast(glyph.*.advance.x),
    };

    icon_cache.put(alloc, codepoint, ch) catch return null;
    return ch;
}

pub fn loadBellEmoji() ?BellCache {
    if (g_bell_cache) |cached| return cached;

    const alloc = AppWindow.g_allocator orelse return null;
    const ft_lib = g_ft_lib orelse return null;
    const bell_cp: u32 = 0x1F514;

    // Load a color emoji font face if we haven't yet
    if (g_bell_emoji_face == null) {
        const discovery = g_font_discovery orelse return null;
        // Try well-known color emoji fonts
        const emoji_fonts = [_][]const u8{ "Segoe UI Emoji", "Noto Color Emoji" };
        for (emoji_fonts) |font_name| {
            if (discovery.findFontFilePath(alloc, font_name, .NORMAL, .NORMAL) catch null) |result| {
                defer alloc.free(result.path);
                const emoji_face = ft_lib.initFace(result.path, @intCast(result.face_index)) catch continue;
                // Set a large size for crisp color emoji bitmaps
                emoji_face.setCharSize(0, 12 * 64, @intCast(g_dpi), @intCast(g_dpi)) catch {
                    emoji_face.deinit();
                    continue;
                };
                if (emoji_face.hasColor()) {
                    g_bell_emoji_face = emoji_face;
                    break;
                }
                emoji_face.deinit();
            }
        }
    }

    const face = g_bell_emoji_face orelse return null;
    const glyph_index = face.getCharIndex(bell_cp) orelse return null;
    if (glyph_index == 0) return null;

    face.loadGlyph(@intCast(glyph_index), .{ .target = .light, .color = true, .no_autohint = true }) catch return null;
    face.renderGlyph(.light) catch return null;

    const glyph = face.handle.*.glyph;
    const bitmap = glyph.*.bitmap;
    if (bitmap.pixel_mode != freetype.c.FT_PIXEL_MODE_BGRA) return null;

    const region = packColorBitmapIntoAtlas(
        alloc,
        bitmap.width,
        bitmap.rows,
        bitmap.buffer,
        @intCast(@as(c_uint, @intCast(@abs(bitmap.pitch)))),
    ) orelse return null;

    g_bell_cache = .{
        .region = region,
        .bmp_w = @floatFromInt(bitmap.width),
        .bmp_h = @floatFromInt(bitmap.rows),
    };
    return g_bell_cache;
}

// ============================================================================
// Font fallback
// ============================================================================

/// A loaded fallback font: one FreeType face (sized once for the whole face),
/// its lazily created HarfBuzz font, and — for memory-loaded faces — the sfnt
/// bytes FreeType borrows, which must outlive the face.
pub const LoadedFallback = struct {
    face: freetype.Face,
    hb_font: ?harfbuzz.Font = null,
    data: ?[]u8 = null,

    pub fn hasCodepoint(self: *const LoadedFallback, codepoint: u32) bool {
        return (self.face.getCharIndex(codepoint) orelse 0) != 0;
    }

    pub fn deinit(self: *LoadedFallback, allocator: std.mem.Allocator) void {
        // The HarfBuzz font references the FreeType face, and FreeType
        // borrows the sfnt buffer: release in that order.
        if (self.hb_font) |*hf| hf.destroy();
        self.face.deinit();
        if (self.data) |data| allocator.free(data);
        self.* = undefined;
    }
};

const OpenedFallbackFace = struct {
    face: freetype.Face,
    /// Owned sfnt copy backing a memory-loaded face; null for path loads.
    data: ?[]u8 = null,
};

/// Resolve a FallbackFont to a FreeType face, verifying FreeType can actually
/// load it AND that the face contains `codepoint`. Returns null (after cleaning
/// up) if either check fails, so callers can try the next candidate.
///
/// This is the crux of the macOS CJK fix. CoreText happily resolves CJK to the
/// reserved PingFang.ttc, whose file path FreeType's FT_New_Face cannot open
/// (macOS 26 relocated it under PrivateFrameworks/.../Reserved). We first try
/// the cheap path-based load, then — when that fails — pull the font's sfnt
/// bytes straight from the backend (CoreText tables) and load them from memory,
/// which works regardless of file accessibility. The memory buffer must outlive
/// the face, so it is returned to the caller and kept on the LoadedFallback.
fn openFallbackFreetypeFace(
    ft_lib: freetype.Library,
    font: *font_backend.FallbackFont,
    codepoint: u32,
    alloc: std.mem.Allocator,
) ?OpenedFallbackFace {
    // 1. Cheap path: open by file path (no data copy). Works for ordinary
    //    user/system fonts that resolve to a readable file.
    if (font_backend.fontFilePathAlloc(alloc, font)) |path_result| {
        var font_path = path_result;
        defer font_path.deinit();
        if (ft_lib.initFace(font_path.path, @intCast(font_path.face_index))) |ft_face| {
            if ((ft_face.getCharIndex(codepoint) orelse 0) != 0) return .{ .face = ft_face };
            ft_face.deinit();
        } else |_| {}
    }

    // 2. Memory path: for fonts FreeType cannot open by path (reserved system
    //    .ttc files), reconstruct the sfnt from the backend and load it from
    //    memory. The buffer is borrowed by FreeType, so retain it.
    const data = font_backend.fontDataAlloc(alloc, font) orelse return null;
    const ft_face = ft_lib.initMemoryFace(data, 0) catch {
        alloc.free(data);
        return null;
    };
    if ((ft_face.getCharIndex(codepoint) orelse 0) == 0) {
        ft_face.deinit();
        alloc.free(data);
        return null;
    }
    return .{ .face = ft_face, .data = data };
}

/// Identity of a discovered font, used to never load the same font twice.
/// Computed without opening the font (no sfnt copy). Caller owns the result.
fn fallbackFontIdentityAlloc(alloc: std.mem.Allocator, font: *font_backend.FallbackFont) ?[]u8 {
    if (font_backend.fontPostScriptNameAlloc(alloc, font)) |name| {
        defer alloc.free(name);
        if (fallback_cache.formatIdentity(alloc, name, null, 0)) |id| return id;
    }
    var path = font_backend.fontFilePathAlloc(alloc, font) orelse return null;
    defer path.deinit();
    return fallback_cache.formatIdentity(alloc, null, path.path, path.face_index);
}

/// Set a freshly opened fallback face's size, once for the whole face.
/// Returns false if the face can't be sized (caller releases it).
fn sizeFallbackFace(ft_face: freetype.Face) bool {
    // Start from the primary point size, then normalize fallback metrics to
    // the active terminal face. This follows Ghostty's overall approach of
    // making fallback fonts interchangeable rather than same-point-size only.
    setFacePointSize(ft_face, g_font_size) catch return false;

    if (ft_face.hasColor() and ft_face.hasFixedSizes()) {
        // Color bitmap fonts (Apple Color Emoji's sbix strikes, Noto CBDT,
        // etc.): pin a fixed strike explicitly. On these faces FT_Set_Char_Size
        // can *succeed* without selecting a strike (e.g. Apple Color Emoji at
        // Retina DPI), leaving the face in scalable mode — FT_LOAD_COLOR then
        // renders a tiny gray outline instead of the color bitmap, so the cell
        // appears blank. We must also skip the metric rescale below: its
        // FT_Set_Char_Size would unpin the strike again. The renderer scales
        // the BGRA bitmap down to cell height at draw time.
        selectClosestFixedStrike(ft_face, g_font_size) catch return false;
    } else if (glyph_face) |primary_face| {
        const scale = fallbackScaleFactor(primary_face, ft_face);
        if (@abs(scale - 1.0) > 0.01) {
            const scaled_size = @max(8.0, @round(@as(f64, @floatFromInt(g_font_size)) * scale));
            ft_face.setCharSize(0, @intFromFloat(scaled_size * 64.0), @intCast(g_dpi), @intCast(g_dpi)) catch {
                // Non-color bitmap-only fallbacks can't be rescaled here; the
                // strike already chosen in setFacePointSize stays in effect.
                if (!ft_face.hasFixedSizes()) return false;
            };
        }
    }
    return true;
}

/// Turn a discovered candidate into a fallback-cache index: reuse the
/// already-loaded copy when its identity matches (never open a second copy of
/// a font), otherwise open, size and append it. Returns null when the
/// candidate can't serve `codepoint`, so the caller tries the next one.
fn useFallbackCandidate(
    ft_lib: freetype.Library,
    font: *font_backend.FallbackFont,
    codepoint: u32,
    configured: bool,
    alloc: std.mem.Allocator,
) ?fallback_cache.Index {
    const identity = fallbackFontIdentityAlloc(alloc, font);
    defer if (identity) |id| alloc.free(id);

    if (identity) |id| {
        if (g_fallback_fonts.findByIdentity(id)) |index| {
            const entry = g_fallback_fonts.at(index);
            if (!entry.font.hasCodepoint(codepoint)) return null;
            if (configured) entry.configured = true;
            return index;
        }
    }

    const opened = openFallbackFreetypeFace(ft_lib, font, codepoint, alloc) orelse return null;
    var loaded: LoadedFallback = .{ .face = opened.face, .data = opened.data };
    if (!sizeFallbackFace(loaded.face)) {
        loaded.deinit(alloc);
        return null;
    }
    return g_fallback_fonts.add(alloc, loaded, identity, configured) catch {
        loaded.deinit(alloc);
        return null;
    };
}

/// Whether the user configured fallback families that apply to `codepoint`
/// (cjk-font for CJK, or the fallback family CSV).
fn hasConfiguredFallbackFamilies(codepoint: u32) bool {
    if (isCjkCodepoint(codepoint)) {
        if (g_cjk_font_family) |family| {
            if (trimAsciiSpaces(family).len > 0) return true;
        }
    }
    if (g_fallback_font_families) |csv| {
        return std.mem.trim(u8, csv, " \t\r,").len > 0;
    }
    return false;
}

/// Pick the fallback font for `codepoint`, preferring fonts already loaded
/// (like Ghostty's CodepointResolver: collection.getIndex before discovery).
fn resolveFallback(
    discovery: *font_backend.FontDiscovery,
    ft_lib: freetype.Library,
    codepoint: u32,
    alloc: std.mem.Allocator,
) ?fallback_cache.Index {
    // 1. Explicit user configuration (cjk-font / fallback CSV) outranks any
    //    other loaded fallback, so check configured fonts first.
    if (hasConfiguredFallbackFamilies(codepoint)) {
        if (g_fallback_fonts.findLoaded(codepoint, true)) |index| return index;
        if (findConfiguredFallbackFont(discovery, codepoint)) |font| {
            defer font.release();
            if (useFallbackCandidate(ft_lib, font, codepoint, true, alloc)) |index| return index;
        }
    }

    // 2. Any already-loaded fallback font that covers the codepoint.
    if (g_fallback_fonts.findLoaded(codepoint, false)) |index| return index;

    // 3. Platform preferred families (FreeType-loadable system fonts). Each
    //    candidate is validated by actually opening it with FreeType (see
    //    openFallbackFreetypeFace) so an unloadable system-reserved font does
    //    not abort the whole lookup.
    for (preferredFallbackFamilies(codepoint)) |family_name| {
        const font = (discovery.findFont(family_name, .NORMAL, .NORMAL) catch null) orelse continue;
        defer font.release();
        if (!font.hasCharacter(codepoint)) continue;
        if (useFallbackCandidate(ft_lib, font, codepoint, false, alloc)) |index| return index;
    }

    // 4. CoreText / platform default cascade as a last resort.
    if (discovery.findFallbackFont(codepoint) catch null) |font| {
        defer font.release();
        if (useFallbackCandidate(ft_lib, font, codepoint, false, alloc)) |index| return index;
    }

    return null;
}

/// Find or load the fallback font for `codepoint`; returns its index in
/// g_fallback_fonts. Each fallback font is loaded at most once and shared by
/// every codepoint it covers.
pub fn findOrLoadFallback(codepoint: u32, alloc: std.mem.Allocator) ?fallback_cache.Index {
    if (g_fallback_fonts.lookup(codepoint)) |index| return index;

    // Negative cache - if we already know there's no fallback, skip lookup.
    if (g_fallback_fonts.isMissing(codepoint)) return null;

    // Need system font discovery and FreeType library to find fallbacks
    const discovery = g_font_discovery orelse return null;
    const ft_lib = g_ft_lib orelse return null;

    const index = resolveFallback(discovery, ft_lib, codepoint, alloc) orelse {
        // Nothing usable — cache the negative result to avoid repeated queries.
        g_fallback_fonts.markMissing(alloc, codepoint);
        return null;
    };
    g_fallback_fonts.assign(alloc, codepoint, index) catch {};
    return index;
}

pub fn findOrLoadFallbackFace(codepoint: u32, alloc: std.mem.Allocator) ?freetype.Face {
    const index = findOrLoadFallback(codepoint, alloc) orelse return null;
    return g_fallback_fonts.at(index).font.face;
}

/// HarfBuzz font for a fallback font, created on first use and kept with it.
fn fallbackHbFont(index: fallback_cache.Index) ?harfbuzz.Font {
    const loaded = &g_fallback_fonts.at(index).font;
    if (loaded.hb_font == null) {
        loaded.hb_font = harfbuzz.freetype.createFont(loaded.face.handle) catch null;
    }
    return loaded.hb_font;
}

fn hbFallbackFontCount() usize {
    var count: usize = 0;
    for (g_fallback_fonts.entries.items) |entry| {
        if (entry.font.hb_font != null) count += 1;
    }
    return count;
}

// ============================================================================
// Font init / cleanup
// ============================================================================

/// Preload common character ranges
pub fn preloadCharacters(face: freetype.Face) void {
    // Store face for later on-demand loading
    glyph_face = face;

    // Create HarfBuzz font from primary FreeType face for grapheme cluster shaping
    if (g_hb_font) |*hf| hf.destroy();
    g_hb_font = harfbuzz.freetype.createFont(face.handle) catch null;
    if (g_hb_buf == null) {
        g_hb_buf = harfbuzz.Buffer.create() catch null;
    }

    std.debug.print("Starting glyph preload, g_allocator set: {}\n", .{AppWindow.g_allocator != null});

    // Calculate cell dimensions FIRST from font metrics (like Ghostty)
    // This must happen before loading sprites so they use correct dimensions
    //
    // Cell width is the maximum advance of all visible ASCII characters (like Ghostty)
    // This ensures proper spacing for monospace fonts
    {
        var max_advance: f64 = 0;
        var ascii_char: u8 = ' ';
        while (ascii_char < 127) : (ascii_char += 1) {
            if (loadGlyph(ascii_char)) |char| {
                const advance = @as(f64, @floatFromInt(char.advance)) / 64.0; // 26.6 fixed point
                max_advance = @max(max_advance, advance);
            }
        }
        if (max_advance > 0) {
            cell_width = @floatCast(max_advance);
        }
    }

    if (loadGlyph('M')) |_| {
        const metrics = measureFaceMetrics(face);
        const face_height = metrics.lineHeight();
        cell_height = @floatCast(@round(face_height));

        // Split line gap in half for top/bottom padding (like Ghostty)
        const half_line_gap = metrics.line_gap / 2.0;

        // Calculate baseline from bottom of cell (like Ghostty)
        // face_baseline = half_line_gap - descent (descent is negative, so this adds)
        const face_baseline = half_line_gap - metrics.descent;
        // Center the baseline by accounting for rounding difference
        const baseline_centered = face_baseline - (cell_height - face_height) / 2.0;
        cell_baseline = @floatCast(@round(baseline_centered));

        // Cursor height is the ascender
        cursor_height = @floatCast(@round(metrics.ascent));

        // Get underline thickness from post table for box drawing (like Ghostty)
        const underline_thickness: f64 = ul_thick: {
            const size_metrics = face.handle.*.size.*.metrics;
            const px_per_em: f64 = @floatFromInt(size_metrics.y_ppem);
            const units_per_em: f64 = blk: {
                if (face.getSfntTable(.head)) |head| break :blk @floatFromInt(head.Units_Per_EM);
                if (face.handle.*.face_flags & freetype.c.FT_FACE_FLAG_SCALABLE != 0) {
                    break :blk @floatFromInt(face.handle.*.units_per_EM);
                }
                break :blk @floatFromInt(size_metrics.y_ppem);
            };
            const px_per_unit = px_per_em / units_per_em;
            if (face.getSfntTable(.post)) |post| {
                if (post.underlineThickness != 0) {
                    break :ul_thick @as(f64, @floatFromInt(post.underlineThickness)) * px_per_unit;
                }
            }
            // Fallback: use a reasonable default based on cell height
            break :ul_thick @max(1.0, @round(cell_height / 16.0));
        };
        // Use ceiling like Ghostty
        box_thickness = @max(1, @as(u32, @intFromFloat(@ceil(underline_thickness))));

        std.debug.print("Cell dimensions: {d:.0}x{d:.0} (ascent={d:.1}, descent={d:.1}, line_gap={d:.1}, baseline={d:.0}, box_thick={})\n", .{
            cell_width, cell_height, metrics.ascent, metrics.descent, metrics.line_gap, cell_baseline, box_thickness,
        });
    } else {
        std.debug.print("ERROR: Could not load 'M' glyph!\n", .{});
    }

    // Preload ASCII printable characters (32-126)
    var ascii_loaded: u32 = 0;
    for (32..127) |char| {
        if (loadGlyph(@intCast(char)) != null) {
            ascii_loaded += 1;
        }
    }
    std.debug.print("ASCII glyphs loaded: {}\n", .{ascii_loaded});

    // Preload box drawing characters (U+2500 - U+257F)
    var box_loaded: u32 = 0;
    for (0x2500..0x2580) |char| {
        if (loadGlyph(@intCast(char)) != null) {
            box_loaded += 1;
        }
    }
    std.debug.print("Box drawing glyphs loaded: {}\n", .{box_loaded});

    // Preload block elements (U+2580 - U+259F)
    for (0x2580..0x25A0) |char| {
        _ = loadGlyph(@intCast(char));
    }

    std.debug.print("Total glyphs in cache: {}\n", .{glyph_cache.count()});
}

pub const MemoryStats = struct {
    glyphs: usize = 0,
    graphemes: usize = 0,
    icons: usize = 0,
    titlebar_glyphs: usize = 0,
    fallback_faces: usize = 0,
    fallback_codepoints: usize = 0,
    no_fallback_entries: usize = 0,
    hb_fallback_fonts: usize = 0,
    atlas_cpu_bytes: usize = 0,
    atlas_gpu_bytes: usize = 0,
    atlas_size: u32 = 0,
    color_atlas_cpu_bytes: usize = 0,
    color_atlas_gpu_bytes: usize = 0,
    color_atlas_size: u32 = 0,
    icon_atlas_cpu_bytes: usize = 0,
    icon_atlas_gpu_bytes: usize = 0,
    icon_atlas_size: u32 = 0,
    titlebar_atlas_cpu_bytes: usize = 0,
    titlebar_atlas_gpu_bytes: usize = 0,
    titlebar_atlas_size: u32 = 0,
};

fn atlasCpuBytes(atlas: ?FontAtlas) usize {
    return if (atlas) |a| a.data.len else 0;
}

fn atlasGpuBytes(atlas: ?FontAtlas, texture: gpu.Texture) usize {
    if (!texture.isValid()) return 0;
    return atlasCpuBytes(atlas);
}

fn atlasSize(atlas: ?FontAtlas) u32 {
    return if (atlas) |a| a.size else 0;
}

pub fn memoryStats() MemoryStats {
    return .{
        .glyphs = glyph_cache.count(),
        .graphemes = grapheme_cache.count(),
        .icons = icon_cache.count(),
        .titlebar_glyphs = g_titlebar_cache.count(),
        .fallback_faces = g_fallback_fonts.fontCount(),
        .fallback_codepoints = g_fallback_fonts.codepointCount(),
        .no_fallback_entries = g_fallback_fonts.missingCount(),
        .hb_fallback_fonts = hbFallbackFontCount(),
        .atlas_cpu_bytes = atlasCpuBytes(g_atlas),
        .atlas_gpu_bytes = atlasGpuBytes(g_atlas, g_atlas_texture),
        .atlas_size = atlasSize(g_atlas),
        .color_atlas_cpu_bytes = atlasCpuBytes(g_color_atlas),
        .color_atlas_gpu_bytes = atlasGpuBytes(g_color_atlas, g_color_atlas_texture),
        .color_atlas_size = atlasSize(g_color_atlas),
        .icon_atlas_cpu_bytes = atlasCpuBytes(g_icon_atlas),
        .icon_atlas_gpu_bytes = atlasGpuBytes(g_icon_atlas, g_icon_atlas_texture),
        .icon_atlas_size = atlasSize(g_icon_atlas),
        .titlebar_atlas_cpu_bytes = atlasCpuBytes(g_titlebar_atlas),
        .titlebar_atlas_gpu_bytes = atlasGpuBytes(g_titlebar_atlas, g_titlebar_atlas_texture),
        .titlebar_atlas_size = atlasSize(g_titlebar_atlas),
    };
}

/// Clear all GPU textures from the glyph cache and reset it.
pub fn clearGlyphCache(allocator: std.mem.Allocator) void {
    glyph_cache.deinit(allocator);
    glyph_cache = .empty;
    grapheme_cache.deinit(allocator);
    grapheme_cache = .empty;

    // Reset grayscale atlas — destroy GPU texture and CPU data, recreate fresh
    if (g_atlas) |*a| {
        a.deinit(allocator);
        g_atlas = null;
    }
    if (g_atlas_texture.isValid()) {
        g_atlas_texture.destroy();
        g_atlas_texture = gpu.Texture.invalid();
        g_atlas_modified = 0;
    }

    // Reset color atlas (BGRA emoji)
    if (g_color_atlas) |*a| {
        a.deinit(allocator);
        g_color_atlas = null;
    }
    if (g_color_atlas_texture.isValid()) {
        g_color_atlas_texture.destroy();
        g_color_atlas_texture = gpu.Texture.invalid();
        g_color_atlas_modified = 0;
    }

    // The bell glyph is cached as coordinates into the color atlas that was
    // just destroyed; drop it so it is rasterized again on next use.
    g_bell_cache = null;
}

pub const AtlasGpuTextureRelease = struct {
    glyph: bool = false,
    color: bool = false,
    icon: bool = false,
    titlebar: bool = false,

    pub fn anyReleased(self: AtlasGpuTextureRelease) bool {
        return self.glyph or self.color or self.icon or self.titlebar;
    }
};

fn releaseAtlasGpuTexture(atlas: anytype, texture: *gpu.Texture, modified: *usize) bool {
    const released = texture.isValid();
    if (released) {
        texture.destroy();
        texture.* = gpu.Texture.invalid();
    }
    if (atlas != null) modified.* = 0;
    return released;
}

/// Release only GPU atlas textures while keeping CPU atlas/cache state intact.
/// Used before a D3D11 device recreate so the next context can re-upload the
/// existing CPU atlas data instead of forcing a full glyph re-rasterization.
pub fn releaseAtlasGpuTexturesForDeviceRecreate() AtlasGpuTextureRelease {
    return .{
        .glyph = releaseAtlasGpuTexture(g_atlas, &g_atlas_texture, &g_atlas_modified),
        .color = releaseAtlasGpuTexture(g_color_atlas, &g_color_atlas_texture, &g_color_atlas_modified),
        .icon = releaseAtlasGpuTexture(g_icon_atlas, &g_icon_atlas_texture, &g_icon_atlas_modified),
        .titlebar = releaseAtlasGpuTexture(g_titlebar_atlas, &g_titlebar_atlas_texture, &g_titlebar_atlas_modified),
    };
}

/// Clear fallback font faces.
pub fn clearFallbackFaces(allocator: std.mem.Allocator) void {
    // Releases each fallback font's HarfBuzz font, FreeType face and backing
    // sfnt buffer (in that order), the codepoint map and the negative cache.
    g_fallback_fonts.deinit(allocator);

    if (g_hb_font) |*hf| {
        hf.destroy();
        g_hb_font = null;
    }
    if (g_hb_buf) |*hb| {
        hb.destroy();
        g_hb_buf = null;
    }
}

/// Try to load a font face from config, returning the face or null on failure.
pub fn loadFontFromConfig(
    allocator: std.mem.Allocator,
    font_family: []const u8,
    weight: font_backend.FontWeight,
    font_size: u32,
    ft_lib: freetype.Library,
) ?freetype.Face {
    // Try system font via the system font backend
    if (font_family.len > 0) {
        if (g_font_discovery) |discovery| {
            if (discovery.findFontFilePath(allocator, font_family, weight, .NORMAL) catch null) |result| {
                var r = result;
                defer r.deinit();
                if (ft_lib.initFace(r.path, @intCast(r.face_index))) |face| {
                    setFacePointSize(face, font_size) catch {
                        face.deinit();
                        return null;
                    };
                    std.debug.print("Reload: loaded system font '{s}'\n", .{font_family});
                    return face;
                } else |_| {}
            }
        }
        std.debug.print("Reload: font '{s}' not found, using embedded fallback\n", .{font_family});
    }

    // Fall back to embedded font
    const face = ft_lib.initMemoryFace(embedded.regular, 0) catch return null;
    setFacePointSize(face, font_size) catch {
        face.deinit();
        return null;
    };
    return face;
}
