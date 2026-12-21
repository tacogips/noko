#+test
package topicstore

import tp ".."
import wb "../../workboard"
import "core:mem"
import "core:testing"

BOT :: tp.MainBot_ID(7)

topic :: proc(s: string) -> tp.Topic_ID {
	id, _ := wb.topic_make(s)
	return id
}

// Two topics, a Japanese title and one admission receipt.
sample :: proc(t: ^testing.T, a: mem.Allocator) -> ^tp.State {
	s, ok := tp.state_new(a)
	testing.expect(t, ok)
	if !ok {return nil}
	for name, n in ([]string{"topic:alpha", "topic:beta"}) {
		id := topic(name)
		title := n == 0 ? "first" : "second"
		r := tp.apply(s, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, 0}, order = s.order, op = tp.Create{title}})
		testing.expect_value(t, r.reason, tp.Reason.None)
	}
	id := topic("topic:alpha")
	v, _ := tp.get(s, BOT, id)
	r := tp.apply(s, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, v.revision}, order = s.order, op = tp.Rename{"日本語のトピック 🗂"}})
	testing.expect_value(t, r.reason, tp.Reason.None)
	v, _ = tp.get(s, BOT, id)
	ad := tp.admit(s, BOT, id, tp.Key{BOT, id, v.revision}, tp.Request_ID(41))
	testing.expect_value(t, ad.reason, tp.Reason.None)
	return s
}

reseal :: proc(img: []u8) {
	sum := checksum(img[HEADER:])
	for i in 0 ..< 8 {img[16 + i] = u8(sum >> (8 * u64(i)))}
}

@(test)
image_round_trips_exact_bytes_without_leaks :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	s := sample(t, a)
	img, why := encode(s, a)
	testing.expect_value(t, why, tp.Reason.None)
	back, why2 := decode(img, a)
	testing.expect_value(t, why2, tp.Reason.None)
	again, why3 := encode(back, a)
	testing.expect_value(t, why3, tp.Reason.None)
	testing.expect(t, string(img) == string(again), "re-encoding is not byte-identical")
	v, _ := tp.get(back, BOT, topic("topic:alpha"))
	testing.expect_value(t, tp.view_title(&v), "日本語のトピック 🗂")
	testing.expect_value(t, back.n_receipts, s.n_receipts)
	st, _ := tp.receipt_lookup(back, BOT, topic("topic:alpha"), tp.Key{BOT, topic("topic:alpha"), v.revision}, tp.Request_ID(41))
	testing.expect_value(t, st, tp.Receipt_State.Current)
	delete(img, a)
	delete(again, a)
	tp.state_free(s)
	tp.state_free(back)
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
every_truncation_and_header_flip_is_rejected :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	defer tp.state_free(s)
	img, _ := encode(s, context.allocator)
	defer delete(img)
	for n in 0 ..< len(img) {
		_, cut_why := decode(img[:n], context.allocator)
		testing.expect_value(t, cut_why, tp.Reason.Corrupt)
	}
	extra := make([]u8, len(img) + 1)
	defer delete(extra)
	copy(extra, img)
	_, why := decode(extra, context.allocator)
	testing.expect_value(t, why, tp.Reason.Corrupt)
	// A flip anywhere without resealing is caught by magic, length or checksum.
	for i in 0 ..< len(img) {
		if i >= 8 && i < 12 {continue} // version is judged separately below
		c := make([]u8, len(img))
		defer delete(c)
		copy(c, img)
		c[i] ~= 0x40
		_, flip_why := decode(c, context.allocator)
		testing.expect_value(t, flip_why, tp.Reason.Corrupt)
	}
	c := make([]u8, len(img))
	defer delete(c)
	copy(c, img)
	c[8] = 2
	_, why = decode(c, context.allocator)
	testing.expect_value(t, why, tp.Reason.Unsupported)
}

// With the checksum repaired, any mutation must either fail closed or yield a
// valid state whose canonical re-encoding is exactly the mutated image.
@(test)
resealed_mutations_fail_closed_or_stay_canonical :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)

	s := sample(t, context.allocator)
	defer tp.state_free(s)
	img, _ := encode(s, context.allocator)
	defer delete(img)
	rejected := 0
	for i in HEADER ..< len(img) {
		for flip in ([]u8{0x01, 0x80, 0xff}) {
			c := make([]u8, len(img))
			copy(c, img)
			c[i] ~= flip
			reseal(c)
			st, why := decode(c, a)
			if why != .None {
				testing.expect_value(t, st == nil, true)
				rejected += 1
			} else {
				out, ew := encode(st, a)
				testing.expect_value(t, ew, tp.Reason.None)
				testing.expect(t, string(out) == string(c), "accepted a non-canonical image")
				delete(out, a)
				tp.state_free(st)
			}
			delete(c)
		}
	}
	testing.expect(t, rejected > 0, "no mutation was ever rejected")
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}

@(test)
allocator_failure_is_typed_and_retains_nothing :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	defer tp.state_free(s)
	img, _ := encode(s, context.allocator)
	defer delete(img)

	tiny: [64]u8
	arena: mem.Arena
	mem.arena_init(&arena, tiny[:])
	small := mem.arena_allocator(&arena)
	_, why := decode(img, small)
	testing.expect_value(t, why, tp.Reason.Out_Of_Memory)
	out, ew := encode(s, small)
	testing.expect_value(t, ew, tp.Reason.Out_Of_Memory)
	testing.expect_value(t, out == nil, true)
}

@(test)
oversize_input_is_refused_before_allocation :: proc(t: ^testing.T) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	a := mem.tracking_allocator(&track)
	big := make([]u8, MAX_IMAGE + 1)
	defer delete(big)
	_, why := decode(big, a)
	testing.expect_value(t, why, tp.Reason.Corrupt)
	testing.expect_value(t, track.total_allocation_count, i64(0))
}
