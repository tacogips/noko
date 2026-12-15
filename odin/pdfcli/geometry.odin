package pdfcli

// Page box choice, rotation and milli-point rounding (design section 8.1).
// Pure arithmetic over raw CoreGraphics rectangles; no framework call here.

import "core:math"

Geometry :: struct {
	width_milli:  u64, // displayed width in 1/1000 point, 1 ..= MAX_DIMENSION_MILLI
	height_milli: u64,
	rotation:     i32, // 0, 90, 180 or 270
}

@(private)
finite :: proc "contextless" (v: f64) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

// Finite origin and size, positive size, finite far corners.
@(private)
rect_usable :: proc "contextless" (r: Rect) -> bool {
	if !finite(r.x) || !finite(r.y) || !finite(r.w) || !finite(r.h) {
		return false
	}
	if !(r.w > 0) || !(r.h > 0) {
		return false
	}
	return finite(r.x + r.w) && finite(r.y + r.h)
}

@(private)
intersect :: proc "contextless" (a, b: Rect) -> (r: Rect, ok: bool) {
	x0 := max(a.x, b.x)
	y0 := max(a.y, b.y)
	x1 := min(a.x + a.w, b.x + b.w)
	y1 := min(a.y + a.h, b.y + b.h)
	if !(x1 > x0) || !(y1 > y0) {
		return {}, false
	}
	out := Rect{x0, y0, x1 - x0, y1 - y0}
	return out, rect_usable(out)
}

// Rotation reduced modulo 360 into [0, 360). The i64 widening keeps min(i32) safe.
@(private)
normalize_rotation :: proc "contextless" (angle: i32) -> (deg: i32, quarter: bool) {
	n := ((i64(angle) % 360) + 360) % 360
	return i32(n), n % 90 == 0
}

// 0 < x <= 1 000 000; milli = floor(x * 1000 + 0.5), at least 1.
@(private)
to_milli :: proc "contextless" (x: f64) -> (m: u64, ok: bool) {
	if !(x > 0) || x > f64(MAX_DIMENSION_MILLI / 1000) {
		return 0, false
	}
	m = u64(math.floor(x * 1000 + 0.5))
	return m, m >= 1 && m <= MAX_DIMENSION_MILLI
}

page_geometry :: proc "contextless" (crop, media: Rect, angle: i32) -> (g: Geometry, ok: bool) {
	if !rect_usable(media) {
		return {}, false
	}
	box := media
	if rect_usable(crop) {
		if overlap, good := intersect(crop, media); good {
			box = overlap
		}
	}
	deg, quarter := normalize_rotation(angle)
	if !quarter {
		return {}, false
	}
	w, h := box.w, box.h
	if deg == 90 || deg == 270 {
		w, h = h, w
	}
	wm, wok := to_milli(w)
	hm, hok := to_milli(h)
	if !wok || !hok {
		return {}, false
	}
	return Geometry{width_milli = wm, height_milli = hm, rotation = deg}, true
}
