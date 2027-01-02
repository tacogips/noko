#+test
package flowcanvas

import "core:testing"

@(private = "file")
Built :: struct {
	edges:  [MAX_EDGES]Edge,
	places: [MAX_STEPS]Place,
	n:      int,
	world:  Size,
}

@(private = "file")
build :: proc(t: ^testing.T, b: ^Built, steps, entry: int, pairs: [][2]u16, loc := #caller_location) -> []Edge {
	b.n = len(pairs)
	for p, i in pairs {b.edges[i] = {from = p.x, to = p.y}}
	ok: bool
	b.world, ok = layout(steps, entry, b.edges[:b.n], b.places[:])
	testing.expect(t, ok, loc = loc)
	return b.edges[:b.n]
}

@(private = "file")
demo :: proc(t: ^testing.T, b: ^Built) -> []Edge {
	return build(t, b, 7, 0, {{0, 1}, {1, 2}, {1, 3}, {1, 4}, {2, 5}, {3, 5}, {4, 5}, {5, 6}})
}

@(test)
longest_path :: proc(t: ^testing.T) {
	b := new(Built, context.temp_allocator)
	edges := build(t, b, 3, 0, {{0, 2}, {0, 1}, {1, 2}})
	for want, i in ([]u16{0, 1, 2}) {testing.expect_value(t, b.places[i].layer, want)}
	for e in edges {testing.expect(t, !e.back)}
}

// The longest path of forward edges into v, by recursion over predecessors.
@(private = "file")
longest :: proc(v: int, edges: []Edge) -> u16 {
	best := u16(0)
	for e in edges {
		if int(e.to) == v {best = max(best, longest(int(e.from), edges) + 1)}
	}
	return best
}

@(test)
layers_match_scan :: proc(t: ^testing.T) {
	pairs := [6][2]u16{{0, 1}, {0, 2}, {0, 3}, {1, 2}, {1, 3}, {2, 3}}
	b := new(Built, context.temp_allocator)
	for mask in 0 ..< 64 {
		chosen: [6][2]u16
		n := 0
		for p, i in pairs {
			if mask & (1 << uint(i)) != 0 {
				chosen[n] = p
				n += 1
			}
		}
		edges := build(t, b, 4, 0, chosen[:n])
		for v in 0 ..< 4 {
			testing.expectf(t, b.places[v].layer == longest(v, edges), "mask %d step %d: %d", mask, v, b.places[v].layer)
		}
		for e in edges {testing.expectf(t, !e.back, "mask %d", mask)}
	}
}

@(test)
loops_go_back :: proc(t: ^testing.T) {
	b := new(Built, context.temp_allocator)
	for mask in 0 ..< 512 {
		chosen: [9][2]u16
		n := 0
		for i in 0 ..< 9 {
			if mask & (1 << uint(i)) != 0 {
				chosen[n] = {u16(i / 3), u16(i % 3)}
				n += 1
			}
		}
		edges := build(t, b, 3, 0, chosen[:n])
		// reach[u][v]: a path u to v, the empty one included.
		reach: [3][3]bool
		for i in 0 ..< 3 {reach[i][i] = true}
		for _ in 0 ..< 3 {
			for e in edges {
				for s in 0 ..< 3 {
					if reach[s][e.from] {reach[s][e.to] = true}
				}
			}
		}
		cyclic := false
		for e in edges {
			if reach[e.to][e.from] {cyclic = true}
		}
		for e in edges {
			if e.back {
				testing.expectf(t, reach[e.to][e.from], "mask %d: back edge %d-%d closes no loop", mask, e.from, e.to)
				testing.expectf(t, cyclic, "mask %d: back edge without a cycle", mask)
			} else {
				testing.expectf(t, b.places[e.to].layer > b.places[e.from].layer, "mask %d: edge %d-%d", mask, e.from, e.to)
			}
		}
	}
}

@(test)
demo_positions :: proc(t: ^testing.T) {
	b := new(Built, context.temp_allocator)
	demo(t, b)
	testing.expect_value(t, b.world, Size{1344, 352})
	xs := [7]i64{40, 312, 584, 584, 584, 856, 1128}
	ys := [7]i64{144, 144, 40, 144, 248, 144, 144}
	for i in 0 ..< 7 {
		testing.expect_value(t, b.places[i].x, xs[i])
		testing.expect_value(t, b.places[i].y, ys[i])
	}
}

@(test)
boxes_apart :: proc(t: ^testing.T) {
	b := new(Built, context.temp_allocator)
	seed := u64(0x9E3779B97F4A7C15)
	next :: proc(seed: ^u64, limit: int) -> int {
		seed^ ~= seed^ << 13
		seed^ ~= seed^ >> 7
		seed^ ~= seed^ << 17
		return int(seed^ % u64(limit))
	}
	for round in 0 ..< 200 {
		steps := 1 + next(&seed, 24)
		count := next(&seed, 48)
		chosen: [48][2]u16
		for i in 0 ..< count {chosen[i] = {u16(next(&seed, steps)), u16(next(&seed, steps))}}
		build(t, b, steps, next(&seed, steps), chosen[:count])
		for i in 0 ..< steps {
			p := b.places[i]
			testing.expectf(t, p.x >= 40 && p.y >= 40 && p.x + 176 + 40 <= b.world.w && p.y + 64 + 40 <= b.world.h, "round %d step %d leaves the world", round, i)
			for j in 0 ..< i {
				q := b.places[j]
				apart := p.x + 176 <= q.x || q.x + 176 <= p.x || p.y + 64 <= q.y || q.y + 64 <= p.y
				testing.expectf(t, apart, "round %d: steps %d and %d meet", round, j, i)
			}
		}
	}
}

@(private = "file")
expect_path :: proc(t: ^testing.T, got: [6][2]i64, n: int, want: [][2]i64, loc := #caller_location) {
	testing.expect_value(t, n, len(want), loc = loc)
	for p, i in want {testing.expect_value(t, got[i], p, loc = loc)}
}

@(test)
edge_paths :: proc(t: ^testing.T) {
	b := new(Built, context.temp_allocator)
	edges := demo(t, b)
	out: [6][2]i64
	n := edge_path(b.places[1], b.places[2], edges[1].back, &out)
	expect_path(t, out, n, {{488, 176}, {536, 176}, {536, 72}, {584, 72}})
	loop := build(t, b, 2, 0, {{0, 1}, {1, 0}})
	testing.expect(t, !loop[0].back && loop[1].back)
	n = edge_path(b.places[1], b.places[0], loop[1].back, &out)
	expect_path(t, out, n, {{488, 72}, {512, 72}, {512, 124}, {16, 124}, {16, 72}, {40, 72}})
}

@(test)
zoom_steps :: proc(t: ^testing.T) {
	view, world := Size{859, 530}, Size{1344, 352}
	v := Viewport{zoom = 100}
	for want in ([]i64{85, 70, 65, 65}) {
		v = zoom_by(v, -1, view, world)
		testing.expect_value(t, v.zoom, want)
	}
	for want in ([]i64{80, 95, 110, 125, 140, 150, 150}) {
		v = zoom_by(v, 1, view, world)
		testing.expect_value(t, v.zoom, want)
	}
}

@(test)
pan_and_jump :: proc(t: ^testing.T) {
	view, world := Size{859, 530}, Size{1344, 352}
	v := Viewport{zoom = 100}
	for want in ([]i64{120, 240, 360, 480, 485}) {
		v = pan_by(v, {120, 0}, view, world)
		testing.expect_value(t, v.pan.x, want)
	}
	v = pan_by(v, {0, 90}, view, world)
	testing.expect_value(t, v.pan.y, i64(0))
	testing.expect_value(t, pan_by({pan = {1000, 0}, zoom = 65}, {}, view, world).pan.x, i64(23))
	testing.expect_value(t, pan_by({pan = {1000, 0}, zoom = 150}, {}, view, world).pan.x, i64(772))
	testing.expect_value(t, center_on({zoom = 100}, {672, 176}, view, world).pan, [2]i64{243, 0})
}

@(private = "file")
expect_frame :: proc(t: ^testing.T, pan, world, start, size: i64, loc := #caller_location) {
	s, z := map_frame(pan, 800, 100, world, 12544)
	testing.expect_value(t, s, start, loc = loc)
	testing.expect_value(t, z, size, loc = loc)
}

@(test)
map_frame_values :: proc(t: ^testing.T) {
	expect_frame(t, 544, 1344, 5077, 7466)
	expect_frame(t, 0, 1344, 0, 7466)
	expect_frame(t, 34000, 34800, 11541, 1003)
	expect_frame(t, 17000, 34800, 6127, 1003)
}

@(test)
refuses :: proc(t: ^testing.T) {
	places: [MAX_STEPS]Place
	_, ok := layout(0, 0, nil, places[:])
	testing.expect(t, !ok)
	_, ok = layout(129, 0, nil, places[:])
	testing.expect(t, !ok)
	edges: [MAX_EDGES + 1]Edge
	_, ok = layout(2, 0, edges[:], places[:])
	testing.expect(t, !ok)
	bad := []Edge{{from = 0, to = 2}}
	_, ok = layout(2, 0, bad, places[:])
	testing.expect(t, !ok)
	_, ok = layout(2, 2, nil, places[:])
	testing.expect(t, !ok)
	_, ok = layout(2, 0, nil, places[:1])
	testing.expect(t, !ok)
	world := Size{1344, 352}
	testing.expect_value(t, visible(0, 100, 1344), i64(0))
	testing.expect_value(t, visible(800, 100, 0), i64(0))
	testing.expect_value(t, visible(800, 64, 1344), i64(0))
	testing.expect_value(t, pan_by({zoom = 100}, {1, 1}, {0, 530}, world), Viewport{})
	testing.expect_value(t, zoom_by({zoom = 64}, 1, {859, 530}, world), Viewport{})
	testing.expect_value(t, center_on({zoom = 100}, {1, 1}, {859, 530}, {0, 0}), Viewport{})
	s, z := map_frame(0, 800, 100, 1344, 0)
	testing.expect(t, s == 0 && z == 0)
	testing.expect_value(t, map_point(5, 0, 1344), i64(0))
	testing.expect_value(t, map_point(300, 196, 1344), i64(1344))
}
