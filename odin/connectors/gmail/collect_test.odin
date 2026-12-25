#+test
package gmail

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// An allocator that fails the fail_at-th request and every later one, or with
// once that request alone. Zero never fails. Frees always pass, so a rollback can
// release what it holds.
@(private)
Flaky :: struct {
	backing: mem.Allocator,
	calls:   int,
	fail_at: int,
	once:    bool,
	refused: int, // bytes asked for by the last refused request
	only:    int, // when set, refuse just the first request of this many bytes
}

@(private)
flaky_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Flaky)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.calls += 1
		if f.only > 0 && size == f.only && f.refused == 0 {
			f.refused = size
			return nil, .Out_Of_Memory
		}
		if f.fail_at > 0 && (f.calls == f.fail_at || (!f.once && f.calls > f.fail_at)) {
			f.refused = size
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
flaky_allocator :: proc(f: ^Flaky) -> mem.Allocator {
	return mem.Allocator{procedure = flaky_proc, data = f}
}

@(private)
item_of :: proc(id, thread: string) -> Item {
	return Item{id, thread, strings.concatenate({"s-", id}, context.temp_allocator)}
}

@(private)
att_of :: proc(message, key, part: string) -> Attachment {
	return Attachment {
		message = message,
		key = key,
		part = part,
		filename = strings.concatenate({key, ".txt"}, context.temp_allocator),
		mime = "text/plain",
		size = 3,
		status = .Extracted,
		category = "text_attachment",
		summary = "abc",
	}
}

// commit_only applies one page at the current head with no admission, so a
// refused page changes nothing, not even the admitted read count.
@(private)
commit_only :: proc(c: ^Collection, rows: []Item, next: string, atts: []Attachment) -> Status {
	return page_commit(c, Page{gen = c.gen, cursor = c.cursor, items = rows, next = next, attachments = atts}, .Granted, false)
}

// commit_with admits one read and then applies the page.
@(private)
commit_with :: proc(c: ^Collection, rows: []Item, next: string, atts: []Attachment) -> Status {
	if st := page_admit(c, .Granted, false); st != .Ok {return st}
	return commit_only(c, rows, next, atts)
}

// Everything a refusal must leave alone, as one comparable text.
@(private)
snapshot :: proc(c: ^Collection) -> string {
	return fmt.tprintf(
		"%s|gen=%d|cursor=%s|consumed=%s|calls=%d|done=%v",
		digest(c, context.temp_allocator),
		c.gen,
		c.cursor,
		strings.join(c.cursors[:], ",", context.temp_allocator),
		c.calls,
		c.done,
	)
}

@(test)
repeated_pages_and_messages_commit_once_and_same_thread_ids_stay :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	// Two different messages of one thread are both kept.
	testing.expect_value(t, commit_with(&c, {item_of("A", "t1"), item_of("B", "t1")}, "p2", nil), Status.Ok)
	testing.expect_value(t, len(c.rows), 2)
	// A message repeated across pages and inside a page is stored once, and the
	// first committed projection stays even when a later page words it again.
	later := Item{"B", "t1", "later"}
	testing.expect_value(t, commit_with(&c, {later, item_of("C", "t2"), item_of("C", "t2")}, "", nil), Status.Ok)
	testing.expect_value(t, len(c.rows), 3)
	testing.expect_value(t, c.rows[0].id, "A")
	testing.expect_value(t, c.rows[1].id, "B")
	testing.expect_value(t, c.rows[1].snippet, "s-B")
	testing.expect_value(t, c.rows[2].id, "C")
	testing.expect_value(t, c.gen, u64(2))
	testing.expect_value(t, c.calls, u64(2))
	testing.expect(t, c.done)
	d := digest(&c, context.temp_allocator)
	testing.expect(t, strings.contains(d, `"threads":2`))
	testing.expect(t, strings.contains(d, `"messages":3`))
	testing.expect(t, !strings.contains(d, "attachments"))
	// A finished collection ignores a replay of an earlier page.
	before := snapshot(&c)
	testing.expect_value(t, commit_only(&c, {item_of("A", "t1")}, "p2", nil), Status.Complete)
	testing.expect_value(t, snapshot(&c), before)
	testing.expect_value(t, page_admit(&c, .Granted, false), Status.Complete)
	testing.expect_value(t, c.calls, u64(2))

	// One message with two projections inside one page is refused whole.
	x := collection_make(context.allocator)
	defer collection_destroy(&x)
	clash := [?]Item{{"X", "t1", "one"}, {"X", "t1", "two"}}
	testing.expect_value(t, commit_only(&x, clash[:], "p2", nil), Status.Duplicate)
	moved := [?]Item{{"X", "t1", "one"}, {"X", "t2", "one"}}
	testing.expect_value(t, commit_only(&x, moved[:], "p2", nil), Status.Duplicate)
	testing.expect_value(t, len(x.rows), 0)
	testing.expect_value(t, x.gen, u64(0))
	// A message that moved to another thread across pages is refused too.
	testing.expect_value(t, commit_only(&x, {item_of("X", "t1")}, "p2", nil), Status.Ok)
	testing.expect_value(t, commit_only(&x, {item_of("X", "t9")}, "p3", nil), Status.Duplicate)
	testing.expect_value(t, x.gen, u64(1))
	testing.expect_value(t, x.cursor, "p2")

	// Empty pages count. An intermediate one and the terminal one both commit.
	e := collection_make(context.allocator)
	defer collection_destroy(&e)
	testing.expect_value(t, commit_with(&e, nil, "e2", nil), Status.Ok)
	testing.expect_value(t, e.gen, u64(1))
	testing.expect(t, !e.done)
	testing.expect_value(t, commit_with(&e, nil, "", nil), Status.Ok)
	testing.expect_value(t, e.gen, u64(2))
	testing.expect_value(t, e.calls, u64(2))
	testing.expect(t, e.done)
	testing.expect_value(t, len(e.rows), 0)
	testing.expect(t, strings.contains(digest(&e, context.temp_allocator), `"complete":true`))
}

@(test)
attachments_deduplicate_by_message_and_key_and_keep_the_first_projection :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	// The same attachment id under two messages is two attachments. A part with
	// no attachment id is keyed by its part id and cannot collide with an id.
	first := [?]Attachment{att_of("A", "att1", "1"), att_of("B", "att1", "1"), att_of("A", "p.2", "2")}
	testing.expect_value(t, commit_with(&c, {item_of("A", "t1"), item_of("B", "t1")}, "p2", first[:]), Status.Ok)
	testing.expect_value(t, len(c.attachments), 3)
	order := [?][2]string{{"A", "att1"}, {"A", "p.2"}, {"B", "att1"}}
	for want, i in order {
		testing.expect_value(t, c.attachments[i].message, want[0])
		testing.expect_value(t, c.attachments[i].key, want[1])
	}
	// A later page that lists A again cannot replace its projection. Only the
	// newly added message C keeps its attachment.
	changed := att_of("A", "att1", "1")
	changed.summary = "changed"
	second := [?]Attachment{changed, att_of("C", "att1", "1")}
	testing.expect_value(t, commit_with(&c, {item_of("A", "t1"), item_of("C", "t2")}, "p3", second[:]), Status.Ok)
	testing.expect_value(t, len(c.attachments), 4)
	at, found := find_attachment(&c, "A", "att1")
	testing.expect(t, found)
	testing.expect_value(t, c.attachments[at].summary, "abc")
	_, has_c := find_attachment(&c, "C", "att1")
	testing.expect(t, has_c)

	// Refused pages. Each leaves rows, attachments, head and history alone.
	before := snapshot(&c)
	twice :=[?]Attachment{att_of("D", "x", "1"), att_of("D", "x", "2")}
	unnamed := [?]Attachment{att_of("Z", "x", "1")}
	no_key := [?]Attachment{att_of("D", "", "1")}
	negative := att_of("D", "x", "1")
	negative.size = -1
	negative_list := [?]Attachment{negative}
	bad_message := [?]Attachment{att_of("D d", "x", "1")}
	over := make([]Attachment, MAX_PAGE_ATTACHMENTS + 1, context.temp_allocator)
	for i in 0 ..< len(over) {over[i] = att_of("D", fmt.tprintf("k%d", i), "1")}
	Refusal :: struct {
		label: string,
		atts:  []Attachment,
		want:  Status,
	}
	refusals := [?]Refusal {
		{"one pair twice", twice[:], .Duplicate},
		{"unnamed message", unnamed[:], .Bad_Response},
		{"empty key", no_key[:], .Bad_Response},
		{"negative size", negative_list[:], .Bad_Response},
		{"unsafe message id", bad_message[:], .Bad_Response},
		{"one attachment over the page cap", over, .Limit},
	}
	#assert(len(refusals) == 6)
	for r in refusals {refused(t, &c, before, r.label, r.atts, r.want)}
	// The clone behind a staged attachment, once for the whole test: seven
	// refusals and one success.
	attempts := 0
	clone_sweep(t, &attempts)
	testing.expect_value(t, attempts, 8)
	// Exactly the page cap is accepted.
	testing.expect_value(t, commit_only(&c, {item_of("D", "t3")}, "p4", over[:MAX_PAGE_ATTACHMENTS]), Status.Ok)
	testing.expect_value(t, len(c.attachments), 4 + MAX_PAGE_ATTACHMENTS)
	// The root part of a mail that is one file has the part id "".
	one := collection_make(context.allocator)
	defer collection_destroy(&one)
	root := [?]Attachment{att_of("D", "x", "")}
	testing.expect_value(t, commit_only(&one, {item_of("D", "t3")}, "", root[:]), Status.Ok)
	testing.expect_value(t, len(one.attachments), 1)
}

// refused offers one new message D with the attachments and requires the typed
// refusal, an unchanged collection and no trace of D.
@(private = "file")
refused :: proc(t: ^testing.T, c: ^Collection, before, label: string, atts: []Attachment, want: Status) {
	rows := [?]Item{item_of("D", "t3")}
	got := commit_only(c, rows[:], "p4", atts)
	testing.expectf(t, got == want, "%s: got %v, want %v", label, got, want)
	testing.expectf(t, snapshot(c) == before, "%s changed the collection", label)
	_, leaked := find_row(c, "D")
	testing.expectf(t, !leaked, "%s left its message behind", label)
}

// A clone that runs out of memory at any of its seven fields gives nothing back
// and holds nothing; a whole clone is independent of its source and released
// once. attempts counts the clones made.
@(private = "file")
clone_sweep :: proc(t: ^testing.T, attempts: ^int) {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	source := att_of("m1", "a1", "1")
	for n in 1 ..= 7 {
		f := Flaky{backing = mem.tracking_allocator(&track), fail_at = n}
		cp, cloned := attachment_clone(source, flaky_allocator(&f))
		attempts^ += 1
		testing.expectf(t, !cloned && cp == Attachment{}, "field %d", n)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "field %d holds memory", n)
		attachment_free(&cp, flaky_allocator(&f))
	}
	f := Flaky{backing = mem.tracking_allocator(&track)}
	cp, cloned := attachment_clone(source, flaky_allocator(&f))
	attempts^ += 1
	testing.expect(t, cloned && cp == source)
	testing.expect(t, raw_data(cp.summary) != raw_data(source.summary))
	testing.expect_value(t, len(track.allocation_map), 7)
	attachment_free(&cp, mem.tracking_allocator(&track))
	testing.expect_value(t, len(track.allocation_map), 0)
	testing.expect_value(t, len(track.bad_free_array), 0)
}


@(test)
refused_pages_keep_attachments_head_and_history :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	kept := [?]Attachment{att_of("A", "k", "1")}
	testing.expect_value(t, commit_with(&c, {item_of("A", "t1")}, "p2", kept[:]), Status.Ok)
	testing.expect_value(t, commit_with(&c, {item_of("B", "t1")}, "p3", nil), Status.Ok)
	before := snapshot(&c)
	extra := [?]Attachment{att_of("X", "k", "1")}
	rows := [?]Item{item_of("X", "t2")}
	moved := [?]Item{{"A", "t9", "s-A"}}
	unsafe_id := [?]Item{{"a/b", "t1", "s"}}
	unsafe_thread := [?]Item{{"Y", "t 1", "s"}}
	pages := [?]struct {
		label:     string,
		page:      Page,
		auth:      Authority,
		cancelled: bool,
		want:      Status,
	} {
		{"stale generation", Page{gen = c.gen - 1, cursor = c.cursor, items = rows[:], next = "p9", attachments = extra[:]}, .Granted, false, .Stale},
		{"stale cursor", Page{gen = c.gen, cursor = "p1", items = rows[:], next = "p9", attachments = extra[:]}, .Granted, false, .Stale},
		{"consumed cursor again", Page{gen = c.gen, cursor = c.cursor, items = rows[:], next = "p2", attachments = extra[:]}, .Granted, false, .Cycle},
		{"cursor repeated", Page{gen = c.gen, cursor = c.cursor, items = rows[:], next = "p3", attachments = extra[:]}, .Granted, false, .Cycle},
		{"cancelled before the commit", Page{gen = c.gen, cursor = c.cursor, items = rows[:], next = "p9", attachments = extra[:]}, .Granted, true, .Cancelled},
		{"authority denied", Page{gen = c.gen, cursor = c.cursor, items = rows[:], next = "p9", attachments = extra[:]}, .Denied, false, .Denied},
		{"authority expired", Page{gen = c.gen, cursor = c.cursor, items = rows[:], next = "p9", attachments = extra[:]}, .Expired, false, .Denied},
		{"message moved thread", Page{gen = c.gen, cursor = c.cursor, items = moved[:], next = "p9", attachments = extra[:]}, .Granted, false, .Duplicate},
		{"unsafe message id", Page{gen = c.gen, cursor = c.cursor, items = unsafe_id[:], next = "p9"}, .Granted, false, .Bad_Response},
		{"unsafe thread id", Page{gen = c.gen, cursor = c.cursor, items = unsafe_thread[:], next = "p9"}, .Granted, false, .Bad_Response},
	}
	for p in pages {
		got := page_commit(&c, p.page, p.auth, p.cancelled)
		testing.expectf(t, got == p.want, "%s: got %v, want %v", p.label, got, p.want)
		testing.expectf(t, snapshot(&c) == before, "%s changed the collection", p.label)
	}
	// After every refusal the head still accepts the page it was waiting for.
	testing.expect_value(t, commit_only(&c, rows[:], "p9", extra[:]), Status.Ok)
	testing.expect_value(t, len(c.attachments), 2)
	testing.expect_value(t, c.gen, u64(3))
}

@(private = "file")
first_page :: proc(c: ^Collection) -> Status {
	atts := [?]Attachment{att_of("A", "att-a", "1")}
	return commit_only(c, {item_of("A", "t1")}, "p2", atts[:])
}

@(private = "file")
second_page :: proc(c: ^Collection, f: ^Flaky, fail_at: int) -> Status {
	atts := [?]Attachment{att_of("B", "att-b", "1"), att_of("C", "att-c", "1"), att_of("A", "att-a", "1")}
	rows := [?]Item{item_of("A", "t1"), item_of("B", "t1"), item_of("C", "t2")}
	f.calls = 0
	f.fail_at = fail_at
	st := commit_only(c, rows[:], "p3", atts[:])
	f.fail_at = 0
	return st
}

@(test)
page_commit_rolls_back_or_completes_under_allocation_failure :: proc(t: ^testing.T) {
	// The clean run says what success looks like and how many allocator calls the
	// second page makes. Then fail each of those calls and every one after it.
	clean_f := Flaky {
		backing = context.allocator,
	}
	clean := collection_make(flaky_allocator(&clean_f))
	defer collection_destroy(&clean)
	testing.expect_value(t, first_page(&clean), Status.Ok)
	testing.expect_value(t, second_page(&clean, &clean_f, 0), Status.Ok)
	want := snapshot(&clean)
	steps := clean_f.calls
	testing.expect(t, steps > 0)
	failed := 0
	for n in 1 ..= steps + 1 {
		f := Flaky {
			backing = context.allocator,
		}
		c := collection_make(flaky_allocator(&f))
		testing.expect_value(t, first_page(&c), Status.Ok)
		before := snapshot(&c)
		st := second_page(&c, &f, n)
		after := snapshot(&c)
		if st == .Ok {
			testing.expectf(t, after == want, "fail_at %d reported success with a different collection:\n%s\nwant:\n%s", n, after, want)
		} else {
			failed += 1
			testing.expectf(t, st == .Storage, "fail_at %d reported %v", n, st)
			testing.expectf(t, after == before, "fail_at %d changed the collection:\n%s\nwas:\n%s", n, after, before)
		}
		collection_destroy(&c)
	}
	// A vacuous sweep proves nothing.
	testing.expect(t, failed > 0)
}

@(test)
digest_orders_attachments_by_thread_message_and_part_regardless_of_arrival :: proc(t: ^testing.T) {
	a := collection_make(context.allocator)
	defer collection_destroy(&a)
	b := collection_make(context.allocator)
	defer collection_destroy(&b)
	m1 := [?]Attachment{att_of("m1", "k2", "2"), att_of("m1", "k10", "10")}
	m1_other_order := [?]Attachment{att_of("m1", "k10", "10"), att_of("m1", "k2", "2")}
	m2 := [?]Attachment{att_of("m2", "p.1", "1")}
	testing.expect_value(t, commit_only(&a, {item_of("m1", "t2")}, "x", m1[:]), Status.Ok)
	testing.expect_value(t, commit_only(&a, {item_of("m2", "t1")}, "", m2[:]), Status.Ok)
	testing.expect_value(t, commit_only(&b, {item_of("m2", "t1")}, "y", m2[:]), Status.Ok)
	testing.expect_value(t, commit_only(&b, {item_of("m1", "t2")}, "", m1_other_order[:]), Status.Ok)
	da := digest(&a, context.temp_allocator)
	db := digest(&b, context.temp_allocator)
	testing.expect_value(t, da, db)
	start := strings.index(da, `"attachments":[`)
	testing.expect(t, start > 0)
	section := da[max(start, 0):]
	// Thread t1 holds m2. Thread t2 holds m1 with part 10 before part 2.
	at_m2 := strings.index(section, `"messageId":"m2"`)
	at_ten := strings.index(section, `"partId":"10"`)
	at_two := strings.index(section, `"partId":"2"`)
	testing.expect(t, at_m2 > 0 && at_m2 < at_ten && at_ten < at_two)
	// A part with no attachment id exports none. Preview and category stay.
	testing.expect_value(t, strings.count(section, `"attachmentId"`), 2)
	testing.expect_value(t, strings.count(section, `"preview":"abc"`), 3)
	testing.expect_value(t, strings.count(section, `"category":"text_attachment"`), 3)
	testing.expect_value(t, strings.count(section, `"status":"extracted"`), 3)
	// The digest never carries a clock, a cursor or the arrival order.
	testing.expect(t, !strings.contains(da, `"x"`) && !strings.contains(da, `"y"`))
	// A collection with no attachments writes no attachments key at all.
	plain := collection_make(context.allocator)
	defer collection_destroy(&plain)
	testing.expect_value(t, commit_only(&plain, {item_of("A", "t1")}, "", nil), Status.Ok)
	testing.expect(t, !strings.contains(digest(&plain, context.temp_allocator), "attachments"))
	digest_is_whole_and_exactly_owned(t, &a, da)
}

// Each allocation of a digest refused in turn, in its scratch, intermediate and
// result memory: no text and nothing held. A digest that is returned is as long
// as its allocation, which a release by length relies on.
@(private = "file")
digest_is_whole_and_exactly_owned :: proc(t: ^testing.T, c: ^Collection, want: string) {
	// 0: scratch (the orders), 1: the builder, 2: the result.
	for memory in 0 ..< 3 {
		done := false
		refused := 0
		for at in 0 ..< 64 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			scratch: mem.Dynamic_Arena
			mem.dynamic_arena_init(&scratch)
			defer mem.dynamic_arena_destroy(&scratch)
			temporary := mem.dynamic_arena_allocator(&scratch)
			building := mem.tracking_allocator(&track)
			result := mem.tracking_allocator(&track)
			refusal := Refused_At{at = at}
			switch memory {
			case 0:
				refusal.backing = temporary
				temporary = refused_at(&refusal)
			case 1:
				refusal.backing = building
				building = refused_at(&refusal)
			case 2:
				refusal.backing = result
				result = refused_at(&refusal)
			}
			text: string
			whole: bool
			{
				context.temp_allocator = temporary
				context.allocator = building
				text, whole = digest(c, result)
			}
			if refusal.hit {
				refused += 1
				testing.expectf(t, !whole && text == "", "memory %d allocation %d refused", memory, at)
			} else {
				testing.expect(t, whole)
				testing.expect_value(t, text, want)
				testing.expect_value(t, track.allocation_map[raw_data(text)].size, len(text))
				delete(text, result)
			}
			testing.expect_value(t, len(track.bad_free_array), 0)
			testing.expect_value(t, len(track.allocation_map), 0)
			if !refusal.hit {
				done = true
				break
			}
		}
		testing.expectf(t, done, "memory %d: the refusals never ended", memory)
		switch memory {
		// The row order, the threads of the attachments and their order.
		case 0: testing.expect_value(t, refused, 3)
		// The first bytes and at least one growth after them.
		case 1: testing.expectf(t, refused >= 2, "the builder was refused %d times", refused)
		case 2: testing.expect_value(t, refused, 1)
		}
	}
}

// The room to undo a page comes from scratch memory and is secured before the
// first row changes. Without it the page is refused and nothing moves.
@(test)
a_page_commit_without_scratch_memory_changes_nothing :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	testing.expect_value(t, first_page(&c), Status.Ok)
	before := snapshot(&c)
	items := [?]Item{item_of("B", "t1")}
	atts := [?]Attachment{att_of("B", "att-b", "1")}
	pg := Page{gen = c.gen, cursor = "p2", items = items[:], next = "p3", attachments = atts[:]}
	scratch := context.temp_allocator
	f := Flaky{backing = scratch, fail_at = 1}
	context.temp_allocator = flaky_allocator(&f)
	st := page_commit(&c, pg, .Granted, false)
	context.temp_allocator = scratch
	testing.expect_value(t, st, Status.Storage)
	testing.expect_value(t, f.calls, 1)
	testing.expect_value(t, snapshot(&c), before)
	testing.expect_value(t, page_commit(&c, pg, .Granted, false), Status.Ok)
	testing.expect_value(t, len(c.rows), 2)
}
