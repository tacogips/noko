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
		// The second topic carries populated settings, so every image test covers them.
		settings: tp.Policy
		if n == 1 {
			settings.restrict_nodes = true
			testing.expect(t, tp.list_add(&settings.tags, "sample"))
			testing.expect(t, tp.list_add(&settings.nodes, "node-z"))
			testing.expect(t, tp.list_add(&settings.workflows, "wf-z"))
		}
		r := tp.apply(s, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, 0}, order = s.order, op = tp.Create{title = title, policy = settings}})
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
	c[8] = u8(VERSION) + 1
	_, why = decode(c, context.allocator)
	testing.expect_value(t, why, tp.Reason.Unsupported)
}

// Frozen version 1 payload written field by field, independent of the encoder:
// bot 7, order 1, one active topic "topic:alpha" titled "first" at revision 1
// with a Created and an Admitted event, and the receipt of request 41.
LEGACY_PAYLOAD :: "\x07\x00\x00\x00\x00\x00\x00\x00" +
	"\x01\x00\x00\x00\x00\x00\x00\x00" +
	"\x01" + "\x01\x00\x00\x00" +
	"\x0btopic:alpha" + "\x05\x00\x00\x00first" + "\x00\x00" +
	"\x01\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x00\x00\x00\x00\x00\x00\x00\x00" + "\x00" +
	"\x03\x00\x00\x00\x00\x00\x00\x00" + "\x02" +
	"\x01\x00\x00\x00\x00\x00\x00\x00" + "\x00" + "\x01\x00\x00\x00\x00\x00\x00\x00" + "\x00\x00\x00\x00\x00\x00\x00\x00" +
	"\x02\x00\x00\x00\x00\x00\x00\x00" + "\x0a" + "\x01\x00\x00\x00\x00\x00\x00\x00" + "\x29\x00\x00\x00\x00\x00\x00\x00" +
	"\x29\x00\x00\x00\x00\x00\x00\x00" + "\x0btopic:alpha" + "\x01\x00\x00\x00\x00\x00\x00\x00"

legacy_image :: proc() -> []u8 {
	img := make([]u8, HEADER + len(LEGACY_PAYLOAD))
	copy(img, MAGIC)
	img[8] = u8(VERSION_LEGACY)
	n := u32(len(LEGACY_PAYLOAD))
	for i in 0 ..< 4 {img[12 + i] = u8(n >> (8 * u32(i)))}
	copy(img[HEADER:], LEGACY_PAYLOAD)
	reseal(img)
	return img
}

@(test)
legacy_image_reads_defaults_and_migrates_on_edit :: proc(t: ^testing.T) {
	img := legacy_image()
	defer delete(img)
	s, why := decode(img, context.allocator)
	testing.expect_value(t, why, tp.Reason.None)
	if why != .None {return}
	defer tp.state_free(s)
	id := topic("topic:alpha")
	v, _ := tp.get(s, BOT, id)
	testing.expect_value(t, v.revision, tp.Revision(1))
	testing.expect(t, v.policy == {}, "legacy settings are not the defaults")
	st, _ := tp.receipt_lookup(s, BOT, id, tp.Key{BOT, id, 1}, 41)
	testing.expect_value(t, st, tp.Receipt_State.Current)

	next: tp.Policy
	next.restrict_nodes = true
	r := tp.apply(s, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, 1}, op = tp.Set_Policy{policy = next}})
	testing.expect_value(t, r.reason, tp.Reason.None)
	out, ew := encode(s, context.allocator)
	testing.expect_value(t, ew, tp.Reason.None)
	defer delete(out)
	testing.expect_value(t, out[8], u8(VERSION))
	back, bw := decode(out, context.allocator)
	testing.expect_value(t, bw, tp.Reason.None)
	if bw != .None {return}
	defer tp.state_free(back)
	v, _ = tp.get(back, BOT, id)
	testing.expect(t, v.policy == next, "local only did not survive")
	st, _ = tp.receipt_lookup(back, BOT, id, tp.Key{BOT, id, 1}, 41)
	testing.expect_value(t, st, tp.Receipt_State.Revoked)
}

// A version 1 header cannot carry the newer event kind.
@(test)
legacy_image_refuses_the_new_event_kind :: proc(t: ^testing.T) {
	img := legacy_image()
	defer delete(img)
	// The kind byte of the second event, before its revision, arg and the receipt.
	receipt_bytes := 8 + 1 + len("topic:alpha") + 8
	at := len(img) - receipt_bytes - 8 - 8 - 1
	testing.expect_value(t, img[at], u8(tp.Event_Kind.Admitted))
	img[at] = u8(tp.Event_Kind.Policy_Set)
	reseal(img)
	_, why := decode(img, context.allocator)
	testing.expect_value(t, why, tp.Reason.Corrupt)
}

@(test)
settings_round_trip_canonically_and_reject_forged_bytes :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	defer tp.state_free(s)
	id := topic("topic:beta")
	next: tp.Policy
	testing.expect(t, tp.list_add(&next.tags, "Rust"))
	testing.expect(t, tp.list_add(&next.tags, "ops"))
	testing.expect(t, tp.list_add(&next.nodes, "node-a"))
	testing.expect(t, tp.list_add(&next.workflows, "wf/one"))
	next.restrict_nodes = true
	r := tp.apply(s, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, 1}, op = tp.Set_Policy{policy = next}})
	testing.expect_value(t, r.reason, tp.Reason.None)
	img, why := encode(s, context.allocator)
	testing.expect_value(t, why, tp.Reason.None)
	defer delete(img)
	back, bw := decode(img, context.allocator)
	testing.expect_value(t, bw, tp.Reason.None)
	if bw != .None {return}
	v, _ := tp.get(back, BOT, id)
	testing.expect(t, v.policy == next, "settings changed in the image")
	tp.state_free(back)
	// "ops" becomes a duplicate of nothing but a malformed entry.
	at := -1
	for i in HEADER ..< len(img) - 3 {
		if string(img[i:i + 3]) == "ops" {at = i}
	}
	testing.expect(t, at >= 0)
	if at < 0 {return}
	img[at] = '-'
	reseal(img)
	_, bw = decode(img, context.allocator)
	testing.expect_value(t, bw, tp.Reason.Corrupt)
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
typed_rows_use_version_four_and_reject_noncanonical_metadata :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	defer tp.state_free(s)
	plain, _ := encode(s, context.allocator)
	defer delete(plain)
	testing.expect_value(t, plain[8], u8(VERSION))

	root, ok := tp.root_make("/synthetic/repo")
	testing.expect(t, ok)
	id := topic("topic:repo")
	create := tp.Create{title = "repo", repository = {kind = .Git_Repo, root = root, sync = .Presynced}}
	r := tp.apply(s, tp.Command{bot = BOT, target = id, key = tp.Key{BOT, id, 0}, order = s.order, op = create})
	testing.expect_value(t, r.reason, tp.Reason.None)
	img, why := encode(s, context.allocator)
	testing.expect_value(t, why, tp.Reason.None)
	defer delete(img)
	testing.expect_value(t, img[8], u8(VERSION_TYPED))
	back, bw := decode(img, context.allocator)
	testing.expect_value(t, bw, tp.Reason.None)
	if bw != .None {return}
	v, _ := tp.get(back, BOT, id)
	testing.expect(t, v.repository == r.view.repository, "metadata changed in the image")
	old, _ := tp.get(back, BOT, topic("topic:beta"))
	testing.expect(t, old.repository == {}, "a legacy row gained metadata")
	tp.state_free(back)

	// The repository row is the last one, so the image ends with its mode byte
	// followed only by the receipt. The mode sits just after the root bytes.
	at := -1
	text := "/synthetic/repo"
	for i in HEADER ..< len(img) - len(text) {
		if string(img[i:i + len(text)]) == text {at = i}
	}
	testing.expect(t, at >= 0)
	if at < 0 {return}
	kind_at := at - 3
	mode_at := at + len(text)
	Forgery :: struct {
		index: int,
		value: u8,
	}
	for f in ([]Forgery{{mode_at, 0}, {mode_at, 3}, {kind_at, 4}, {kind_at, u8(tp.Topic_Kind.General)}, {at, 'r'}, {at, 0}}) {
		c := make([]u8, len(img))
		defer delete(c)
		copy(c, img)
		c[f.index] = f.value
		reseal(c)
		_, forged := decode(c, context.allocator)
		testing.expect_value(t, forged, tp.Reason.Corrupt)
	}
	// Neither a typed header over plain rows nor a plain header over typed rows.
	crossed := make([]u8, len(plain))
	defer delete(crossed)
	copy(crossed, plain)
	crossed[8] = u8(VERSION_TYPED)
	_, pw := decode(crossed, context.allocator)
	testing.expect_value(t, pw, tp.Reason.Corrupt)
	downgraded := make([]u8, len(img))
	defer delete(downgraded)
	copy(downgraded, img)
	downgraded[8] = u8(VERSION)
	_, dw := decode(downgraded, context.allocator)
	testing.expect_value(t, dw, tp.Reason.Corrupt)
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

permission_pin_sample :: proc(s: ^tp.State, run_id: u64) -> (pin: tp.Permission_Pin) {
	id := topic("topic:alpha")
	pin.scope = {
		device = 1, inode = 2, key = {BOT, id, s.topics[0].revision},
		generation = 1, run_id = run_id, park = 6,
	}
	pin.scope.task_n = u8(copy(pin.scope.task[:], "t-a"))
	for &c in pin.scope.question {c = '0'}
	pin.scope.question[len(pin.scope.question) - 15] = '6'
	for &c in pin.scope.digest {c = 'a'}
	pin.packet.digest = pin.scope.digest
	copy(pin.packet.handover[:], "h-00000000000000000000000000000001")
	copy(pin.packet.request[:], "x-00000000000000000000000000000001")
	pin.packet.instance[0], pin.packet.park_chain[0], pin.binding[0] = 1, 1, 1
	pin.version, pin.fence, pin.task_revision = 3, 1, 3
	return
}

@(test)
version_five_round_trip_and_reject_invalid_registrations :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	if s == nil {return}
	defer tp.state_free(s)
	pin := permission_pin_sample(s, 1)
	request, fresh, registered := tp.permission_register(s, pin)
	testing.expect_value(t, registered, tp.Reason.None)
	testing.expect(t, fresh)
	resolution, projected, resolved := tp.permission_project(s, pin, {7, true})
	testing.expect_value(t, resolved, tp.Reason.None)
	testing.expect(t, projected && resolution == request + 1)
	img, why := encode(s, context.allocator)
	testing.expect_value(t, why, tp.Reason.None)
	if why != .None {return}
	defer delete(img)
	testing.expect_value(t, img[8], u8(VERSION_PERMISSIONS))
	back, decoded := decode(img, context.allocator)
	testing.expect_value(t, decoded, tp.Reason.None)
	if decoded != .None {return}
	defer tp.state_free(back)
	again, encoded := encode(back, context.allocator)
	testing.expect_value(t, encoded, tp.Reason.None)
	if encoded != .None {return}
	defer delete(again)
	testing.expect(t, string(again) == string(img))
	page := tp.history(back, pin.scope.key.topic, {BOT, pin.scope.key.topic, request - 1}, 2)
	testing.expect(t, page.n == 2 && page.events[0].kind == .Permission_Requested &&
	                  page.permissions[0].answer == {} && page.permissions[1].answer.value)
	// Forge a retained event's one-based registration reference.
	row := &s.topics[0]
	body := HEADER + 21 + 1 + int(row.id.n) + 4 + int(row.title_n) + 36
	arg := body + 25 * int(request - row.events[0].seq) + 17
	testing.expect_value(t, img[arg], u8(1))
	img[arg] = 0
	reseal(img)
	_, decoded = decode(img, context.allocator)
	testing.expect_value(t, decoded, tp.Reason.Corrupt)
	img[arg] = 1
	reseal(img)
	// Downgrade and a forged Boolean with a valid checksum.
	img[8] = u8(VERSION_TYPED)
	_, decoded = decode(img, context.allocator)
	testing.expect_value(t, decoded, tp.Reason.Corrupt)
	img[8], img[len(img) - 1] = u8(VERSION_PERMISSIONS), 2
	reseal(img)
	_, decoded = decode(img, context.allocator)
	testing.expect_value(t, decoded, tp.Reason.Corrupt)
	back.permissions[0].resolution = request
	_, encoded = encode(back, context.allocator)
	testing.expect_value(t, encoded, tp.Reason.Corrupt)
}

@(test)
permission_registry_outlives_ring_and_does_not_use_admission_capacity :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	if s == nil {return}
	defer tp.state_free(s)
	first := permission_pin_sample(s, 1)
	for n in 1 ..= tp.MAX_PERMISSIONS {
		_, fresh, why := tp.permission_register(s, permission_pin_sample(s, u64(n)))
		testing.expect(t, fresh && why == .None)
	}
	_, fresh, why := tp.permission_register(s, permission_pin_sample(s, tp.MAX_PERMISSIONS + 1))
	testing.expect(t, !fresh && why == .Limit)
	request, again, registered := tp.permission_register(s, first)
	testing.expect(t, !again && registered == .None && request < s.topics[0].events[0].seq)
	seq, projected, resolved := tp.permission_project(s, first, {7, false})
	testing.expect(t, projected && resolved == .None)
	for n in 0 ..< tp.MAX_RECEIPTS - 1 {
		r := tp.admit(s, BOT, first.scope.key.topic, first.scope.key, tp.Request_ID(100 + n))
		testing.expect(t, r.fresh && r.reason == .None)
	}
	repeat, duplicate, answer := tp.permission_project(s, first, {7, false})
	testing.expect(t, !duplicate && answer == .None && repeat == seq && repeat < s.topics[0].events[0].seq)
	testing.expect(t, tp.state_valid(s))
}

@(test)
protect_reserved_permission_sequence_from_other_appends :: proc(t: ^testing.T) {
	s := sample(t, context.allocator)
	if s == nil {return}
	defer tp.state_free(s)
	pin := permission_pin_sample(s, 1)
	row := &s.topics[0]
	row.next_seq = max(tp.Sequence) - 1
	_, _, why := tp.permission_register(s, pin)
	testing.expect_value(t, why, tp.Reason.Overflow)
	row.next_seq -= 1
	_, fresh, registered := tp.permission_register(s, pin)
	testing.expect(t, fresh && registered == .None)
	ad := tp.admit(s, BOT, pin.scope.key.topic, pin.scope.key, 11)
	testing.expect_value(t, ad.reason, tp.Reason.Overflow)
	result := tp.apply(s, {bot = BOT, target = pin.scope.key.topic, key = pin.scope.key, op = tp.Pause{}})
	testing.expect_value(t, result.reason, tp.Reason.Overflow)
	_, projected, resolved := tp.permission_project(s, pin, {7, false})
	testing.expect(t, projected && resolved == .None && row.next_seq == max(tp.Sequence))
}
