// The view on the world: pan in world points, zoom in percent. A view or world
// of 0, below 0 or over MAX_EXTENT, a zoom outside the limits or a map length
// outside 1..2^20 gives 0 for all results.
package flowcanvas

ZOOM_MIN :: 65
ZOOM_MAX :: 150
ZOOM_STEP :: 15

Viewport :: struct {
	pan:  [2]i64,
	zoom: i64,
}

@(private)
MAX_MAP :: i64(1) << 20

@(private)
extent :: proc "contextless" (v: i64) -> bool {
	return v > 0 && v <= MAX_EXTENT
}

@(private)
zoomed :: proc "contextless" (zoom: i64) -> bool {
	return zoom >= ZOOM_MIN && zoom <= ZOOM_MAX
}

@(private)
sizes :: proc "contextless" (view, world: Size) -> bool {
	return extent(view.w) && extent(view.h) && extent(world.w) && extent(world.h)
}

// How much of the world one axis of the view shows.
visible :: proc "contextless" (view, zoom, world: i64) -> i64 {
	if !extent(view) || !extent(world) || !zoomed(zoom) {return 0}
	return min(view * 100 / zoom, world)
}

@(private)
clamp_pan :: proc "contextless" (p, view, zoom, world: i64) -> i64 {
	return clamp(p, 0, world - visible(view, zoom, world))
}

pan_by :: proc "contextless" (v: Viewport, by: [2]i64, view, world: Size) -> Viewport {
	if !zoomed(v.zoom) || !sizes(view, world) {return {}}
	x := clamp(by.x, -MAX_EXTENT, MAX_EXTENT) + clamp(v.pan.x, 0, MAX_EXTENT)
	y := clamp(by.y, -MAX_EXTENT, MAX_EXTENT) + clamp(v.pan.y, 0, MAX_EXTENT)
	return {pan = {clamp_pan(x, view.w, v.zoom, world.w), clamp_pan(y, view.h, v.zoom, world.h)}, zoom = v.zoom}
}

zoom_by :: proc "contextless" (v: Viewport, steps: int, view, world: Size) -> Viewport {
	if !zoomed(v.zoom) || !sizes(view, world) {return {}}
	zoom := clamp(v.zoom + i64(clamp(steps, -10, 10)) * ZOOM_STEP, ZOOM_MIN, ZOOM_MAX)
	return pan_by({pan = v.pan, zoom = zoom}, {}, view, world)
}

center_on :: proc "contextless" (v: Viewport, p: [2]i64, view, world: Size) -> Viewport {
	if !zoomed(v.zoom) || !sizes(view, world) {return {}}
	x := clamp(p.x, -MAX_EXTENT, MAX_EXTENT) - visible(view.w, v.zoom, world.w) / 2
	y := clamp(p.y, -MAX_EXTENT, MAX_EXTENT) - visible(view.h, v.zoom, world.h) / 2
	return {pan = {clamp_pan(x, view.w, v.zoom, world.w), clamp_pan(y, view.h, v.zoom, world.h)}, zoom = v.zoom}
}

// The visible part on a map axis of this length, in the units of length. The
// frame is at least 8 % long and is moved left instead of leaving the map.
map_frame :: proc "contextless" (pan, view, zoom, world, length: i64) -> (start, size: i64) {
	if !extent(view) || !extent(world) || !zoomed(zoom) || length < 1 || length > MAX_MAP {return 0, 0}
	size = max(visible(view, zoom, world) * length / world, length * 8 / 100)
	start = clamp(pan, 0, world) * length / world
	when MUTANT != "frame_free" {
		start = min(start, length - size)
	}
	return
}

// The world coordinate of a position on a map axis. at is limited to 0..length.
map_point :: proc "contextless" (at, length, world: i64) -> i64 {
	if !extent(world) || length < 1 || length > MAX_MAP {return 0}
	return clamp(at, 0, length) * world / length
}
