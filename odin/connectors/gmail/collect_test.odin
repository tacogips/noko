#+test
package gmail

import "core:fmt"
import "core:mem"
import "core:strconv"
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

// A row of constant texts. Its snippet is made by the compiler, so it needs no
// memory and cannot be lost.
@(private)
item_of :: proc($id: string, thread: string) -> Item {
	return Item{id, thread, "s-" + id}
}

// An attachment with a constant key, without any allocation.
@(private)
att_of :: proc(message: string, $key: string, part: string) -> Attachment {
	return attachment_named(message, key, part, key + ".txt")
}

@(private = "file")
attachment_named :: proc(message, key, part, filename: string) -> Attachment {
	return Attachment {
		message = message,
		key = key,
		part = part,
		filename = filename,
		mime = "text/plain",
		size = 3,
		status = .Extracted,
		category = "text_attachment",
		summary = "abc",
	}
}

// The formatted text, whole in allocator, or nothing. It is formatted into a
// buffer of its own, so that no memory shortens an identity.
@(private)
named :: proc(allocator: mem.Allocator, format: string, args: ..any) -> (string, bool) {
	buffer: [64]u8
	text := fmt.bprintf(buffer[:], format, ..args)
	if len(text) == 0 || len(text) >= len(buffer) {return "", false}
	kept, err := strings.clone(text, allocator)
	if err != nil {return "", false}
	return kept, true
}

// item_of for a generated id.
@(private)
built_item :: proc(id, thread: string, storage: mem.Allocator) -> (Item, bool) {
	if len(id) == 0 {return {}, false}
	snippet, err := strings.concatenate({"s-", id}, storage)
	if err != nil {return {}, false}
	return Item{id, thread, snippet}, true
}

// att_of for a generated key.
@(private)
built_att :: proc(message, key, part: string, storage: mem.Allocator) -> (Attachment, bool) {
	if len(message) == 0 || len(key) == 0 {return {}, false}
	filename, err := strings.concatenate({key, ".txt"}, storage)
	if err != nil {return {}, false}
	return attachment_named(message, key, part, filename), true
}

// A generated page. whole says that every entry and every generated text is
// there. A page that is not whole has no entries to index or offer.
@(private)
Built :: struct {
	items: []Item,
	atts:  []Attachment,
	whole: bool,
}

// Offers a generated page, or nothing at all when a part of it is missing.
@(private = "file")
offer_page :: proc(c: ^Collection, page: Built, next: string, offers: ^int) -> Status {
	if !page.whole {return .Invalid}
	offers^ += 1
	return commit_only(c, page.items, next, page.atts)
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

// Everything a refusal must leave alone, as one text of its own in allocator.
// Every part is written after its length, so that no two states read alike. ok
// is false when it could not be rendered or kept.
@(private)
snapshot :: proc(c: ^Collection, allocator: mem.Allocator) -> (text: string, ok: bool) {
	items, rendered_it := digest(c, context.temp_allocator)
	if !rendered_it || items == "" {return "", false}
	b: strings.Builder
	if _, err := strings.builder_init(&b, context.temp_allocator); err != nil {return "", false}
	put :: proc(b: ^strings.Builder, value: string) -> bool {
		digits: [32]u8
		size := strconv.write_int(digits[:], i64(len(value)), 10)
		for part in ([]string{size, ":", value}) {
			if strings.write_string(b, part) != len(part) {return false}
		}
		return true
	}
	number :: proc(b: ^strings.Builder, value: u64) -> bool {
		digits: [32]u8
		return put(b, strconv.write_uint(digits[:], value, 10))
	}
	if !put(&b, items) || !number(&b, c.gen) || !put(&b, c.cursor) {return "", false}
	// The digest sorts and leaves out part ids of p. keys, so the stored rows
	// and attachments follow, each field in the order of storage.
	if !number(&b, u64(len(c.rows))) {return "", false}
	for r in c.rows {
		for field in ([]string{r.id, r.thread, r.snippet}) {
			if !put(&b, field) {return "", false}
		}
	}
	if !number(&b, u64(len(c.attachments))) {return "", false}
	for a in c.attachments {
		for field in ([]string{a.message, a.key, a.part, a.filename, a.mime, a.category, a.summary, part_status_name(a.status)}) {
			if !put(&b, field) {return "", false}
		}
		if !number(&b, u64(a.size)) {return "", false}
	}
	if !number(&b, c.calls) || !number(&b, 1 if c.done else 0) || !number(&b, u64(len(c.cursors))) {return "", false}
	for tok in c.cursors {
		if !put(&b, tok) {return "", false}
	}
	kept, err := strings.clone(strings.to_string(b), allocator)
	if err != nil {return "", false}
	return kept, true
}

// The snapshot of c, or false after a report: nothing may be compared.
@(private)
snapped :: proc(t: ^testing.T, c: ^Collection, loc := #caller_location) -> (string, bool) {
	text, ok := snapshot(c, context.temp_allocator)
	testing.expect(t, ok, "the collection has no snapshot", loc = loc)
	return text, ok
}

// Whether c is still what before shows. taken is false, and nothing was
// compared, when c has no snapshot.
@(private = "file")
compared_with :: proc(c: ^Collection, before: string, allocator: mem.Allocator) -> (same, taken: bool) {
	now, ok := snapshot(c, allocator)
	if !ok {return false, false}
	return now == before, true
}

// Reports unless c is still what before shows.
@(private)
expect_same :: proc(t: ^testing.T, c: ^Collection, before, label: string, loc := #caller_location) {
	same, taken := compared_with(c, before, context.temp_allocator)
	testing.expectf(t, taken, "%s: the collection has no snapshot", label, loc = loc)
	if taken {testing.expectf(t, same, "%s changed the collection", label, loc = loc)}
}

// Two histories that joined text would not tell apart give two snapshots, and a
// snapshot that cannot be rendered or kept compares with nothing.
@(private = "file")
check_snapshots :: proc(t: ^testing.T) {
	a := collection_make(context.allocator)
	defer collection_destroy(&a)
	b := collection_make(context.allocator)
	defer collection_destroy(&b)
	histories := [2][2]string{{"a,b", "c"}, {"a", "b,c"}}
	for c, i in ([]^Collection{&a, &b}) {
		if !testing.expect_value(t, commit_only(c, {item_of("A", "t1")}, "p2", nil), Status.Ok) {return}
		for tok in histories[i] {
			copied, err := strings.clone(tok, c.alloc)
			if !testing.expect(t, err == nil) {return}
			if _, aerr := append(&c.cursors, copied); aerr != nil {
				delete(copied, c.alloc)
				testing.fail(t)
				return
			}
		}
	}
	one, ok := snapped(t, &a)
	two, also := snapped(t, &b)
	if !ok || !also {return}
	testing.expect(t, one != two, "two histories give one snapshot")
	expect_same(t, &a, one, "a second look")
	check_hidden_differences(t)

	// The scratch of the rendering, then the copy that keeps it.
	for retention in ([]bool{false, true}) {
		f := Flaky{backing = context.allocator if retention else context.temp_allocator, fail_at = 1}
		same, taken: bool
		if retention {
			same, taken = compared_with(&a, one, flaky_allocator(&f))
		} else {
			scratch := context.temp_allocator
			context.temp_allocator = flaky_allocator(&f)
			same, taken = compared_with(&a, one, context.allocator)
			context.temp_allocator = scratch
		}
		testing.expectf(t, !taken && !same && f.refused > 0, "retention %v: compared", retention)
	}
}

// Two states with one digest: an attachment of a p. key, whose key the digest
// does not write, and two stored rows that changed places.
@(private = "file")
check_hidden_differences :: proc(t: ^testing.T) {
	a := collection_make(context.allocator)
	defer collection_destroy(&a)
	b := collection_make(context.allocator)
	defer collection_destroy(&b)
	other := [?]Attachment{att_of("A", "p.2", "2")}
	changed := att_of("A", "p.3", "2")
	changed.filename = other[0].filename
	rows := [?]Item{item_of("A", "t1"), item_of("B", "t1")}
	if !testing.expect_value(t, commit_only(&a, rows[:], "p2", other[:]), Status.Ok) {return}
	if !testing.expect_value(t, commit_only(&b, rows[:], "p2", {changed}), Status.Ok) {return}
	one, one_ok := snapped(t, &a)
	two, two_ok := snapped(t, &b)
	if !one_ok || !two_ok {return}
	plain, plain_ok := digest(&a, context.temp_allocator)
	keyed, keyed_ok := digest(&b, context.temp_allocator)
	if !testing.expect(t, plain_ok && keyed_ok) {return}
	testing.expect_value(t, keyed, plain)
	testing.expect(t, one != two, "two attachment keys give one snapshot")

	if !testing.expect_value(t, len(a.rows), 2) {return}
	a.rows[0], a.rows[1] = a.rows[1], a.rows[0]
	swapped, swapped_ok := snapped(t, &a)
	moved_text, moved_ok := digest(&a, context.temp_allocator)
	a.rows[0], a.rows[1] = a.rows[1], a.rows[0]
	if !swapped_ok || !testing.expect(t, moved_ok) {return}
	testing.expect_value(t, moved_text, plain)
	testing.expect(t, swapped != one, "two orders of storage give one snapshot")
}

@(test)
repeated_pages_and_messages_commit_once_and_same_thread_ids_stay :: proc(t: ^testing.T) {
	check_snapshots(t)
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
	before, ok := snapped(t, &c)
	if !ok {return}
	testing.expect_value(t, commit_only(&c, {item_of("A", "t1")}, "p2", nil), Status.Complete)
	expect_same(t, &c, before, "a replay")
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
	if !testing.expect_value(t, len(c.attachments), 3) {return}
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
	if !testing.expect(t, found) {return}
	testing.expect_value(t, c.attachments[at].summary, "abc")
	_, has_c := find_attachment(&c, "C", "att1")
	testing.expect(t, has_c)

	// Refused pages. Each leaves rows, attachments, head and history alone.
	before, ok := snapped(t, &c)
	if !ok {return}
	twice :=[?]Attachment{att_of("D", "x", "1"), att_of("D", "x", "2")}
	unnamed := [?]Attachment{att_of("Z", "x", "1")}
	no_key := [?]Attachment{att_of("D", "", "1")}
	negative := att_of("D", "x", "1")
	negative.size = -1
	negative_list := [?]Attachment{negative}
	bad_message := [?]Attachment{att_of("D d", "x", "1")}
	check_generated_pages(t)
	past := over_cap_page(context.temp_allocator)
	if !testing.expect(t, past.whole && len(past.atts) == MAX_PAGE_ATTACHMENTS + 1) {return}
	over := past.atts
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
	check_page_order_work(t)
	one := collection_make(context.allocator)
	defer collection_destroy(&one)
	root := [?]Attachment{att_of("D", "x", "")}
	testing.expect_value(t, commit_only(&one, {item_of("D", "t3")}, "", root[:]), Status.Ok)
	testing.expect_value(t, len(one.attachments), 1)
}

// One new message D with one attachment more than a page may hold.
@(private = "file")
over_cap_page :: proc(storage: mem.Allocator) -> Built {
	atts, err := make([]Attachment, MAX_PAGE_ATTACHMENTS + 1, storage)
	items, ierr := make([]Item, 1, storage)
	if err != nil || ierr != nil {return {}}
	items[0] = item_of("D", "t3")
	for i in 0 ..< len(atts) {
		key, ok := named(storage, "k%d", i)
		if !ok {return {}}
		att, made := built_att("D", key, "1", storage)
		if !made {return {}}
		atts[i] = att
	}
	return Built{items, atts, true}
}

// Each generator with its storage refused: at the two slices, at the first
// texts and at the last one. The page is not whole and is never offered.
@(private = "file")
check_generated_pages :: proc(t: ^testing.T) {
	// The constant fixtures ask no allocator for anything.
	{
		none := Flaky{backing = context.allocator, fail_at = 1}
		scratch := Flaky{backing = context.temp_allocator, fail_at = 1}
		row: Item
		att: Attachment
		{
			context.allocator = flaky_allocator(&none)
			context.temp_allocator = flaky_allocator(&scratch)
			row, att = item_of("A", "t1"), att_of("A", "att-a", "1")
		}
		testing.expect(t, none.calls == 0 && scratch.calls == 0)
		testing.expect_value(t, row, Item{"A", "t1", "s-A"})
		testing.expect_value(t, att, Attachment{message = "A", key = "att-a", part = "1", filename = "att-a.txt", mime = "text/plain", size = 3, status = .Extracted, category = "text_attachment", summary = "abc"})
	}
	// The snippet and the file name of a generated entry, each refused alone.
	for text in 0 ..< 2 {
		f := Flaky{backing = context.temp_allocator, fail_at = 1}
		page: Built
		if text == 0 {
			row, ok := built_item("A", "t1", flaky_allocator(&f))
			testing.expect(t, !ok && row == Item{})
		} else {
			att, ok := built_att("A", "k", "1", flaky_allocator(&f))
			testing.expect(t, !ok && att == Attachment{})
		}
		testing.expect_value(t, f.calls, 1)
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		offers := 0
		testing.expect_value(t, offer_page(&c, page, "", &offers), Status.Invalid)
		testing.expect(t, offers == 0 && c.gen == 0)
	}

	generators := [?]proc(storage: mem.Allocator) -> Built {
		proc(storage: mem.Allocator) -> Built {return over_cap_page(storage)},
		proc(storage: mem.Allocator) -> Built {return large_page(100, true, storage)},
		proc(storage: mem.Allocator) -> Built {return prefixed_page("a", storage)},
		proc(storage: mem.Allocator) -> Built {return order_inputs(10, storage)},
		proc(storage: mem.Allocator) -> Built {return bound_inputs(storage)},
		proc(storage: mem.Allocator) -> Built {
			page := large_page(100, false, context.temp_allocator)
			if !page.whole {return {}}
			return faulted_copy(page, {0, .Repeat, 0, .Duplicate}, storage)
		},
	}
	for generate, g in generators {
		counted := Flaky{backing = context.temp_allocator}
		if !testing.expectf(t, generate(flaky_allocator(&counted)).whole, "generator %d", g) {return}
		for at in ([]int{1, 2, 3, 4, 5, 6, counted.calls}) {
			// A generator of fewer requests has nothing at the later places.
			if at > counted.calls {continue}
			f := Flaky{backing = context.temp_allocator, fail_at = at, once = true}
			page := generate(flaky_allocator(&f))
			c := collection_make(context.allocator)
			defer collection_destroy(&c)
			offers := 0
			testing.expectf(t, f.refused > 0 && !page.whole && page.items == nil && page.atts == nil, "generator %d, request %d gave a page", g, at)
			testing.expect_value(t, offer_page(&c, page, "", &offers), Status.Invalid)
			testing.expect(t, offers == 0 && c.gen == 0)
		}
	}
}

// refused offers one new message D with the attachments and requires the typed
// refusal, an unchanged collection and no trace of D.
@(private = "file")
refused :: proc(t: ^testing.T, c: ^Collection, before, label: string, atts: []Attachment, want: Status) {
	rows := [?]Item{item_of("D", "t3")}
	got := commit_only(c, rows[:], "p4", atts)
	testing.expectf(t, got == want, "%s: got %v, want %v", label, got, want)
	expect_same(t, c, before, label)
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
	before, ok := snapped(t, &c)
	if !ok {return}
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
		expect_same(t, &c, before, p.label)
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
	want, wanted := snapped(t, &clean)
	if !wanted {return}
	steps := clean_f.calls
	testing.expect(t, steps > 0)
	failed := 0
	for n in 1 ..= steps + 1 {
		f := Flaky {
			backing = context.allocator,
		}
		c := collection_make(flaky_allocator(&f))
		defer collection_destroy(&c)
		testing.expect_value(t, first_page(&c), Status.Ok)
		before, taken := snapped(t, &c)
		if !taken {return}
		st := second_page(&c, &f, n)
		if st == .Ok {
			after, shown := snapped(t, &c)
			if !shown {return}
			testing.expectf(t, after == want, "fail_at %d reported success with a different collection:\n%s\nwant:\n%s", n, after, want)
		} else {
			failed += 1
			testing.expectf(t, st == .Storage, "fail_at %d reported %v", n, st)
			expect_same(t, &c, before, fmt.tprintf("fail_at %d", n))
		}
	}
	// A vacuous sweep proves nothing.
	testing.expect(t, failed > 0)
	check_merge_work(t)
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
	da, a_ok := digest(&a, context.temp_allocator)
	db, b_ok := digest(&b, context.temp_allocator)
	if !testing.expect(t, a_ok && b_ok) {return}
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
	if !testing.expect_value(t, commit_only(&plain, {item_of("A", "t1")}, "", nil), Status.Ok) {return}
	testing.expect(t, renders_plain(&plain, context.temp_allocator))
	// A digest that has no memory is no plain digest.
	refusal := Flaky{backing = context.temp_allocator, fail_at = 1}
	testing.expect(t, !renders_plain(&plain, flaky_allocator(&refusal)) && refusal.refused > 0)
	digest_is_whole_and_exactly_owned(t, &a, da)
	check_digest_order(t)
	check_digest_bound(t)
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
		// The row order and its sort buffer, the threads of the attachments,
		// their order and its sort buffer.
		case 0: testing.expect_value(t, refused, 5)
		// The first bytes and at least one growth after them.
		case 1: testing.expectf(t, refused >= 2, "the builder was refused %d times", refused)
		case 2: testing.expect_value(t, refused, 1)
		}
	}
}

// Everything a commit needs besides the collection comes from scratch memory and
// is secured before the first row changes, the room to undo the rows included.
// Each of those allocations is refused in turn: the page is refused, nothing
// moves and the same page then commits.
@(test)
a_page_commit_without_scratch_memory_changes_nothing :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	testing.expect_value(t, first_page(&c), Status.Ok)
	before, ok := snapped(t, &c)
	if !ok {return}
	items := [?]Item{item_of("B", "t1")}
	atts := [?]Attachment{att_of("B", "att-b", "1")}
	pg := Page{gen = c.gen, cursor = "p2", items = items[:], next = "p3", attachments = atts[:]}
	scratch := context.temp_allocator
	refused := 0
	for at in 1 ..= 32 {
		f := Flaky{backing = scratch, fail_at = at, once = true}
		context.temp_allocator = flaky_allocator(&f)
		st := page_commit(&c, pg, .Granted, false)
		context.temp_allocator = scratch
		if f.refused == 0 {
			testing.expect_value(t, st, Status.Ok)
			break
		}
		refused += 1
		testing.expectf(t, st == .Storage, "scratch %d: %v", at, st)
		expect_same(t, &c, before, fmt.tprintf("scratch %d", at))
	}
	// The item order and its buffer, the two item marks, the attachment order,
	// its buffer and its marks, and the room for the clones.
	testing.expect_value(t, refused, 8)
	testing.expect_value(t, len(c.rows), 2)
	testing.expect_value(t, len(c.attachments), 2)
}

// 100 messages with n / 100 parts each, in the order of storage or reversed.
@(private = "file")
large_page :: proc(n: int, reversed: bool, storage: mem.Allocator) -> Built {
	items, ierr := make([]Item, 100, storage)
	atts, aerr := make([]Attachment, n, storage)
	if ierr != nil || aerr != nil {return {}}
	each := n / len(items)
	if each == 0 || n % len(items) != 0 {return {}}
	for i in 0 ..< len(items) {
		id, ok := named(storage, "m%03d", i)
		if !ok {return {}}
		row, made := built_item(id, "t1", storage)
		if !made {return {}}
		items[i] = row
	}
	for i in 0 ..< n {
		at := n - 1 - i if reversed else i
		key, ok := named(storage, "k%03d", i % each)
		if !ok {return {}}
		att, made := built_att(items[i / each].id, key, "1", storage)
		if !made {return {}}
		atts[at] = att
	}
	if reversed {
		for i in 0 ..< len(items) / 2 {
			items[i], items[len(items) - 1 - i] = items[len(items) - 1 - i], items[i]
		}
	}
	return Built{items, atts, true}
}

@(private = "file")
Page_Fault :: enum u8 {
	Repeat, // of the first attachment of the page
	Orphan,
}

// Where a fault is, what it is and what is then reported.
@(private = "file")
Fault_Case :: struct {
	at:     int,
	fault:  Page_Fault,
	second: int, // another fault of the other kind, or 0
	want:   Status,
}

// The page with its attachments copied and the faults of fc put in. Not whole
// without the copy or when a fault has no place.
@(private = "file")
faulted_copy :: proc(page: Built, fc: Fault_Case, storage: mem.Allocator) -> Built {
	if !page.whole || fc.at >= len(page.atts) || fc.second >= len(page.atts) {return {}}
	atts, err := make([]Attachment, len(page.atts), storage)
	if err != nil || copy(atts, page.atts) != len(page.atts) {return {}}
	place :: proc(atts: []Attachment, at: int, fault: Page_Fault) {
		switch fault {
		case .Repeat: atts[at] = atts[0]
		case .Orphan: atts[at] = att_of("nobody", "k", "1")
		}
	}
	place(atts, fc.at, fc.fault)
	if fc.second != 0 {place(atts, fc.second, .Orphan if fc.fault == .Repeat else .Repeat)}
	return Built{page.items, atts, true}
}

// A page is checked with a number of comparisons of the order n log n, whatever
// its order, and the first fault in the order of the page still decides.
@(private = "file")
check_page_order_work :: proc(t: ^testing.T) {
	offers := 0
	for n in ([]int{1000, 2000}) {
		for reversed in ([]bool{false, true}) {
			page := large_page(n, reversed, context.temp_allocator)
			if !testing.expect(t, page.whole) {return}
			c := collection_make(context.allocator)
			defer collection_destroy(&c)
			compared = 0
			testing.expect_value(t, offer_page(&c, page, "", &offers), Status.Ok)
			testing.expect_value(t, len(c.attachments), n)
			// n log2 n is at most 11 n here; comparing every pair is n * n / 2.
			testing.expectf(t, compared > 0 && compared <= 14 * n, "%d parts, reversed %v: %d comparisons", n, reversed, compared)
		}
	}
	// Faults in a page of 2000.
	cases := [?]Fault_Case {
		{1999, .Repeat, 0, .Duplicate},
		{1999, .Orphan, 0, .Bad_Response},
		{5, .Repeat, 10, .Duplicate},
		{5, .Orphan, 10, .Bad_Response},
	}
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	testing.expect_value(t, commit_only(&c, {item_of("z", "t1")}, "p2", nil), Status.Ok)
	before, ok := snapped(t, &c)
	if !ok {return}
	clean := large_page(2000, true, context.temp_allocator)
	if !testing.expect(t, clean.whole) {return}
	for fc in cases {
		faulted := faulted_copy(clean, fc, context.temp_allocator)
		if !testing.expect(t, faulted.whole) {return}
		got := offer_page(&c, faulted, "p3", &offers)
		testing.expectf(t, got == fc.want, "%v: %v", fc, got)
		expect_same(t, &c, before, fmt.tprintf("%v", fc))
	}
	testing.expect_value(t, offer_page(&c, clean, "p3", &offers), Status.Ok)
	testing.expect_value(t, len(c.attachments), 2000)
}

// Ten messages with 100 parts each, all of them before or after the ones of the
// other prefix, offered in reverse order.
@(private = "file")
prefixed_page :: proc(prefix: string, storage: mem.Allocator) -> Built {
	items, ierr := make([]Item, 10, storage)
	atts, aerr := make([]Attachment, 1000, storage)
	if ierr != nil || aerr != nil {return {}}
	for i in 0 ..< len(items) {
		id, ok := named(storage, "%s%d", prefix, 9 - i)
		if !ok {return {}}
		row, made := built_item(id, "t1", storage)
		if !made {return {}}
		items[i] = row
	}
	for i in 0 ..< len(atts) {
		message, ok := named(storage, "%s%d", prefix, i / 100)
		key, keyed := named(storage, "k%02d", i % 100)
		if !ok || !keyed {return {}}
		att, made := built_att(message, key, "1", storage)
		if !made {return {}}
		atts[len(atts) - 1 - i] = att
	}
	return Built{items, atts, true}
}

// Adding a page moves each entry at most once, also when all of it goes before
// the committed ones, and a refused clone or reservation leaves nothing behind.
@(private = "file")
check_merge_work :: proc(t: ^testing.T) {
	first := prefixed_page("m", context.temp_allocator)
	if !testing.expect(t, first.whole) {return}
	offers := 0
	Row :: struct {
		prefix, last: string,
		moves:        int,
	}
	// Before the committed ones every entry moves once; after them only the new.
	for row in ([]Row{{"a", "a9", 2000}, {"z", "z9", 1000}}) {
		page := prefixed_page(row.prefix, context.temp_allocator)
		if !testing.expect(t, page.whole) {return}
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		testing.expect_value(t, offer_page(&c, first, "p2", &offers), Status.Ok)
		moved = 0
		testing.expect_value(t, offer_page(&c, page, "", &offers), Status.Ok)
		testing.expect_value(t, moved, row.moves)
		if !testing.expect_value(t, len(c.attachments), 2000) {return}
		for i in 1 ..< len(c.attachments) {
			a, b := c.attachments[i - 1], c.attachments[i]
			testing.expect(t, a.message < b.message || (a.message == b.message && a.key < b.key))
		}
		// The inputs are borrowed and keep their order.
		testing.expect_value(t, page.atts[0].key, "k99")
		testing.expect_value(t, page.items[0].id, row.last)
	}
	// A bound that ends before a run without a refusal proves no success.
	short, finished := merge_sweep(t, 3)
	testing.expect(t, !finished && short == 3)
	refused, done := merge_sweep(t, 200)
	testing.expect(t, done, "every attempt met a refusal")
	// At least the 21 clones of the three attachments were refused.
	testing.expect(t, refused > 21)
}

// A small reversed page over a committed prefix, with the allocation at and
// every later one refused, at from 1. done when one attempt met no refusal
// within bound; refused counts the attempts that met one.
@(private = "file")
merge_sweep :: proc(t: ^testing.T, bound: int) -> (refused: int, done: bool) {
	few_items := [?]Item{item_of("b", "t1"), item_of("a", "t1")}
	few := [?]Attachment{att_of("b", "k2", "2"), att_of("a", "k1", "1"), att_of("b", "k1", "1")}
	for at in 1 ..= bound {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		f := Flaky{backing = mem.tracking_allocator(&track)}
		{
			c := collection_make(flaky_allocator(&f))
			defer collection_destroy(&c)
			testing.expect_value(t, commit_only(&c, {item_of("m", "t1")}, "p2", {att_of("m", "k", "1")}), Status.Ok)
			before, taken := snapped(t, &c)
			if !taken {return}
			f.calls, f.fail_at, f.refused = 0, at, 0
			st := commit_only(&c, few_items[:], "", few[:])
			f.fail_at = 0
			if f.refused == 0 {
				done = true
				testing.expect_value(t, st, Status.Ok)
				if testing.expect_value(t, len(c.attachments), 4) {
					for key, i in ([]string{"k1", "k1", "k2", "k"}) {testing.expect_value(t, c.attachments[i].key, key)}
				}
			} else {
				refused += 1
				testing.expectf(t, st == .Storage, "allocation %d: %v", at, st)
				expect_same(t, &c, before, fmt.tprintf("allocation %d", at))
				testing.expect_value(t, commit_only(&c, few_items[:], "", few[:]), Status.Ok)
			}
		}
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "allocation %d holds memory", at)
		if done {break}
	}
	return
}

// n messages with one part each, whose threads descend as the ids ascend, so
// that both orders are reversed.
@(private = "file")
order_inputs :: proc(n: int, storage: mem.Allocator) -> Built {
	items, ierr := make([]Item, n, storage)
	atts, aerr := make([]Attachment, n, storage)
	if ierr != nil || aerr != nil {return {}}
	for i in 0 ..< n {
		id, ok := named(storage, "m%05d", i)
		thread, threaded := named(storage, "t%05d", n - i)
		if !ok || !threaded {return {}}
		row, made := built_item(id, thread, storage)
		if !made {return {}}
		items[i] = row
		atts[i] = att_of(id, "k", "1")
	}
	return Built{items, atts, true}
}

// How many of wants follow each other in text. The first that does not ends the
// count.
@(private = "file")
in_order :: proc(text: string, wants: []string) -> (matched: int) {
	at := 0
	for want in wants {
		found := strings.index(text[at:], want)
		if found < 0 {return}
		at += found + len(want)
		matched += 1
	}
	return
}

// The whole digest of one message A of thread t1 that ended the scan.
@(private = "file")
PLAIN :: `{"threads":1,"messages":1,"complete":true,"items":[{"id":"A","threadId":"t1","snippet":"s-A"}]}`

// Whether c renders, into allocator, exactly PLAIN. A digest that was not
// rendered says nothing and is not it.
@(private = "file")
renders_plain :: proc(c: ^Collection, allocator: mem.Allocator) -> bool {
	text, ok := digest(c, allocator)
	return ok && text == PLAIN
}

// The digest orders reversed input with subquadratic work, and equal part ids
// keep the order of storage, which is by key.
@(private = "file")
check_digest_order :: proc(t: ^testing.T) {
	offers := 0
	for n in ([]int{1000, 2000}) {
		page := order_inputs(n, context.temp_allocator)
		if !testing.expect(t, page.whole) {return}
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		if !testing.expect_value(t, offer_page(&c, page, "", &offers), Status.Ok) {return}
		compared = 0
		text, rendered_it := digest(&c, context.temp_allocator)
		if !testing.expect(t, rendered_it) {return}
		testing.expectf(t, compared > 0 && compared <= 24 * n, "%d entries: %d comparisons", n, compared)
		lowest, lok := named(context.temp_allocator, `"id":"m%05d"`, 0)
		highest, hok := named(context.temp_allocator, `"id":"m%05d"`, n - 1)
		if !testing.expect(t, lok && hok) {return}
		first := strings.index(text, lowest)
		last := strings.index(text, highest)
		testing.expect(t, last >= 0 && first >= 0 && last < first)
	}
	// Pages in another order than the digest. Thread t1 holds m2, t2 holds m1.
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	if !testing.expect_value(t, commit_only(&c, {item_of("m1", "t2")}, "p2", {att_of("m1", "x", "2"), att_of("m1", "y", "10")}), Status.Ok) {return}
	if !testing.expect_value(t, commit_only(&c, {item_of("m2", "t1")}, "", {att_of("m2", "b", "1"), att_of("m2", "a", "1")}), Status.Ok) {return}
	text, rendered_it := digest(&c, context.temp_allocator)
	if !testing.expect(t, rendered_it) {return}
	ties := [?]string {
		`{"messageId":"m2","partId":"1","attachmentId":"a"`,
		`{"messageId":"m2","partId":"1","attachmentId":"b"`,
		`{"messageId":"m1","partId":"10","attachmentId":"y"`,
		`{"messageId":"m1","partId":"2","attachmentId":"x"`,
	}
	testing.expect_value(t, in_order(text, ties[:]), len(ties))
	// Without the first tie the count ends there.
	cut, changed := strings.replace(text, ties[0], "", 1, context.temp_allocator)
	testing.expect(t, changed)
	testing.expect_value(t, in_order(cut, ties[:]), 0)
	empty := collection_make(context.allocator)
	defer collection_destroy(&empty)
	testing.expect_value(t, digest(&empty, context.temp_allocator), `{"threads":0,"messages":0,"complete":false,"items":[]}`)
}

// Messages of the digest bound, each with one part. The snippets double when
// they are escaped.
@(private = "file")
BOUND_ROWS :: 500

@(private = "file")
bound_inputs :: proc(storage: mem.Allocator) -> Built {
	items, ierr := make([]Item, BOUND_ROWS, storage)
	atts, aerr := make([]Attachment, BOUND_ROWS, storage)
	snippet, serr := strings.repeat("\"\n", 500, storage)
	if ierr != nil || aerr != nil || serr != nil || len(snippet) != 1000 {return {}}
	for i in 0 ..< BOUND_ROWS {
		id, ok := named(storage, "m%03d", i)
		if !ok {return {}}
		items[i] = Item{id, "t1", snippet}
		atts[i] = att_of(id, "k", "1")
	}
	return Built{items, atts, true}
}

// Commits the inputs into c and renders the whole digest into reference. ok,
// and one more in measurements, only with every row and attachment stored, each
// snippet as it was offered and escaped, and a digest to measure against.
@(private = "file")
bound_ready :: proc(c: ^Collection, storage, reference: mem.Allocator, measurements: ^int) -> (full: string, ok: bool) {
	page := bound_inputs(storage)
	offers := 0
	if offer_page(c, page, "", &offers) != .Ok {return}
	if len(c.rows) != BOUND_ROWS || len(c.attachments) != BOUND_ROWS {return}
	for r in c.rows {
		if r.snippet != page.items[0].snippet {return}
	}
	text, made := digest(c, reference)
	if !made || strings.count(text, `"snippet":"\"\n\"\n`) != BOUND_ROWS {return}
	measurements^ += 1
	return text, true
}

// Each prerequisite of the measurement refused: the storage of the inputs, the
// commit and the reference digest.
@(private = "file")
check_bound_prerequisites :: proc(t: ^testing.T) {
	for stage in 0 ..< 3 {
		refusal := Flaky{backing = context.allocator if stage == 1 else context.temp_allocator, fail_at = 1}
		storage, held, reference := context.temp_allocator, context.allocator, context.temp_allocator
		switch stage {
		case 0: storage = flaky_allocator(&refusal)
		case 1: held = flaky_allocator(&refusal)
		case 2: reference = flaky_allocator(&refusal)
		}
		c := collection_make(held)
		defer collection_destroy(&c)
		measurements := 0
		full, ok := bound_ready(&c, storage, reference, &measurements)
		testing.expectf(t, refusal.refused > 0 && !ok && full == "" && measurements == 0, "stage %d was measured", stage)
	}
}

// Rendering stops where the text passes its bound: the cap is exact, the tail is
// neither rendered nor copied, and memory lost before the cap is Storage.
@(private = "file")
check_digest_bound :: proc(t: ^testing.T) {
	check_bound_prerequisites(t)
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	measurements := 0
	full, ready := bound_ready(&c, context.temp_allocator, context.temp_allocator, &measurements)
	if !testing.expect(t, ready) {return}
	whole, st := digest_within(&c, len(full), context.temp_allocator)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, whole == full)

	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	// One byte short, and a bound that the third message passes.
	for row in ([]struct {
		limit, rendered: int,
	}{{len(full) - 1, 1000}, {4000, 2}}) {
		result := Flaky{backing = context.temp_allocator}
		text: string
		rendered = 0
		track.peak_memory_allocated = 0
		{
			context.allocator = mem.tracking_allocator(&track)
			text, st = digest_within(&c, row.limit, flaky_allocator(&result))
		}
		testing.expect_value(t, st, Status.Limit)
		testing.expect_value(t, text, "")
		testing.expect_value(t, result.calls, 0)
		testing.expect_value(t, rendered, row.rendered)
		testing.expect_value(t, len(track.allocation_map), 0)
		if row.limit == 4000 {testing.expectf(t, track.peak_memory_allocated <= 32 << 10, "held %d bytes", track.peak_memory_allocated)}
	}
	// The items end at items_end: the head, 500 entries of 42 bytes and 2000 of
	// escaped snippet each, and the commas between them.
	items_end := 53 + 500 * (42 + 2000) + 499
	OPEN :: `,"attachments":[`
	FIRST :: `{"messageId":"m000","partId":"1","attachmentId":"k","filename":"k.txt","mimeType":"text/plain","size":3,"status":"extracted","category":"text_attachment","preview":"abc"}`
	testing.expect_value(t, strings.index(full, "]" + OPEN + FIRST + ","), items_end)
	// Where nothing more can fit, the order of the attachments is not prepared:
	// its first request is the third of the digest, and here it would be refused.
	for row in ([]struct {
		limit, rendered, scratch: int,
		want:                     Status,
	} {
		{2096, 1, 2, .Limit}, // the first comma fits and no second entry
		{items_end, 500, 2, .Limit}, // the close of the items does not fit
		{items_end + len(OPEN), 500, 2, .Limit}, // the opening is one byte short
		{items_end + 1 + len(OPEN), 500, 2, .Limit}, // no room for an entry
		{len(full), 500, 3, .Storage},
	}) {
		result := Flaky{backing = context.temp_allocator}
		scratch := Flaky{backing = context.temp_allocator, fail_at = 3, once = true}
		text: string
		rendered = 0
		{
			context.allocator = mem.tracking_allocator(&track)
			context.temp_allocator = flaky_allocator(&scratch)
			text, st = digest_within(&c, row.limit, flaky_allocator(&result))
		}
		testing.expectf(t, st == row.want, "limit %d: %v", row.limit, st)
		testing.expect_value(t, text, "")
		testing.expect_value(t, rendered, row.rendered)
		testing.expect_value(t, scratch.calls, row.scratch)
		testing.expect_value(t, scratch.refused, BOUND_ROWS * size_of(string) if row.want == .Storage else 0)
		testing.expect_value(t, result.calls, 0)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
	// The comma after the first attachment fits and no second entry.
	result := Flaky{backing = context.temp_allocator}
	rendered = 0
	_, st = digest_within(&c, items_end + 1 + len(OPEN) + len(FIRST) + 1, flaky_allocator(&result))
	testing.expect_value(t, st, Status.Limit)
	testing.expect_value(t, rendered, 501)
	testing.expect_value(t, result.calls, 0)
	// The builder cannot grow once, before the bound is reached.
	f := Flaky{backing = context.allocator, fail_at = 2, once = true}
	{
		context.allocator = flaky_allocator(&f)
		_, st = digest_within(&c, 100_000, context.temp_allocator)
	}
	testing.expect(t, f.refused > 0)
	testing.expect_value(t, st, Status.Storage)
}
