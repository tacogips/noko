package gmail

// The page transition of one durable collection. It is pure and has no
// storage. The store persists exactly what a successful transition produces.
//
// Invariant. The visible rows equal the unique projections of the committed
// page prefix. The head names the next unread cursor or an explicit end. The
// generation advances once per committed page and never otherwise. Every
// refusal leaves rows, head, history and generation unchanged.

import "core:mem"
import "core:strings"

// Seeded defect for the proof gate. Empty in every production build. The
// gate compiles each named defect and requires replay to reject it.
MUTANT :: #config(GMAIL_MUTANT, "")

Authority :: enum u8 {
	Granted,
	Denied,
	Expired,
}

Item :: struct {
	id:      string,
	thread:  string,
	snippet: string,
}

// A receipt contains counts only. Pages counts this invocation, while
// messages counts distinct durable IDs across the whole collection.
Collection_Report :: struct {
	pages, messages: int,
	complete: bool,
}

@(private)
collection_request_valid :: proc(req: Request) -> bool {
	return writes_store(req.op) && valid_account(req.account) && req.has_q && valid_text(req.q) &&
	       req.first >= 1 && req.first <= MAX_FIRST &&
	       req.after == "" && req.id == "" && req.message == "" && req.save == ""
}

// Owner of every string it holds. rows stay sorted by bytewise id.
Collection :: struct {
	gen:     u64,
	cursor:  string, // next unread cursor, empty before the first page
	done:    bool,
	cursors: [dynamic]string, // consumed cursors, never empty strings
	rows:    [dynamic]Item,
	// Attachment projections of the committed rows, sorted by message then key.
	attachments: [dynamic]Attachment,
	calls:   u64, // page reads admitted
	alloc:   mem.Allocator,
}

// One staged page. Everything is borrowed until the call returns. Each
// attachment must name one of the page items.
Page :: struct {
	gen:         u64, // generation observed when the cursor was read
	cursor:      string,
	items:       []Item,
	next:        string, // empty ends the scan
	attachments: []Attachment,
}

collection_make :: proc(allocator: mem.Allocator) -> Collection {
	return Collection {
		alloc = allocator,
		cursors = make([dynamic]string, allocator),
		rows = make([dynamic]Item, allocator),
		attachments = make([dynamic]Attachment, allocator),
	}
}

collection_destroy :: proc(c: ^Collection) {
	for s in c.cursors {delete(s, c.alloc)}
	for r in c.rows {
		delete(r.id, c.alloc)
		delete(r.thread, c.alloc)
		delete(r.snippet, c.alloc)
	}
	for &a in c.attachments {attachment_free(&a, c.alloc)}
	delete(c.cursor, c.alloc)
	delete(c.cursors)
	delete(c.rows)
	delete(c.attachments)
	c^ = {}
}

attachment_free :: proc(a: ^Attachment, allocator: mem.Allocator) {
	delete(a.message, allocator)
	delete(a.key, allocator)
	delete(a.part, allocator)
	delete(a.filename, allocator)
	delete(a.mime, allocator)
	delete(a.category, allocator)
	delete(a.summary, allocator)
	a^ = {}
}

// Checked copy. An empty field is valid and needs no allocation. A failed
// allocation is reported and never turned into an empty string.
@(private)
clone_checked :: proc(s: string, allocator: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {return "", true}
	r, err := strings.clone(s, allocator)
	if err != nil {return "", false}
	return r, true
}

// Copies every field or none. A partial copy is released once on failure.
attachment_clone :: proc(a: Attachment, allocator: mem.Allocator) -> (cp: Attachment, ok: bool) {
	built := Attachment{size = a.size, status = a.status}
	defer if !ok {attachment_free(&built, allocator)}
	built.message = clone_checked(a.message, allocator) or_return
	built.key = clone_checked(a.key, allocator) or_return
	built.part = clone_checked(a.part, allocator) or_return
	built.filename = clone_checked(a.filename, allocator) or_return
	built.mime = clone_checked(a.mime, allocator) or_return
	built.category = clone_checked(a.category, allocator) or_return
	built.summary = clone_checked(a.summary, allocator) or_return
	return built, true
}

// Index of the attachment or its insertion point. Order is message, then key.
find_attachment :: proc(c: ^Collection, message, key: string) -> (index: int, found: bool) {
	lo, hi := 0, len(c.attachments)
	for lo < hi {
		mid := (lo + hi) / 2
		cmp := strings.compare(c.attachments[mid].message, message)
		if cmp == 0 {cmp = strings.compare(c.attachments[mid].key, key)}
		if cmp == 0 {return mid, true}
		if cmp < 0 {lo = mid + 1} else {hi = mid}
	}
	return lo, false
}

// Comparisons of the ordering sorts and duplicate checks, entries moved by
// attachment_merge and entries that a digest rendered, on this thread. Tests
// read them.
@(private, thread_local)
compared: int
@(private, thread_local)
moved: int
@(private, thread_local)
rendered: int

// Sorts the indices in order by less. Stable, O(n log n) comparisons and moves
// in the worst case. buffer has room for every index of order.
@(private)
merge_sort :: proc(order, buffer: []int, data: rawptr, less: proc(data: rawptr, x, y: int) -> bool) {
	for width := 1; width < len(order); width *= 2 {
		for lo := 0; lo + width < len(order); lo += 2 * width {
			mid, hi := lo + width, min(lo + 2 * width, len(order))
			copy(buffer, order[lo:mid])
			// The write position never passes the unread part of the right run.
			i, j, w := 0, mid, lo
			for i < mid - lo && j < hi {
				when ODIN_TEST {compared += 1}
				if less(data, order[j], buffer[i]) {
					order[w] = order[j]
					j += 1
				} else {
					order[w] = buffer[i]
					i += 1
				}
				w += 1
			}
			copy(order[w:], buffer[i:mid - lo])
		}
	}
}

// The indices 0 ..< n in the order of less, in context.temp_allocator.
@(private)
sorted_indices :: proc(n: int, data: rawptr, less: proc(data: rawptr, x, y: int) -> bool) -> (order: []int, ok: bool) {
	made, oerr := make([]int, n, context.temp_allocator)
	buffer, berr := make([]int, n, context.temp_allocator)
	if oerr != nil || berr != nil {return nil, false}
	for &slot, i in made {slot = i}
	merge_sort(made, buffer, data, less)
	return made, true
}

// Merges added into all, whose first old entries are sorted and whose rest is
// room for added. added is sorted by message then key and holds no pair of the
// first part. One pass from the end, so every entry moves at most once.
@(private)
attachment_merge :: proc(all: []Attachment, old: int, added: []Attachment) {
	i, w := old - 1, len(all) - 1
	for j := len(added) - 1; j >= 0; w -= 1 {
		when ODIN_TEST {moved += 1}
		cmp := -1
		if i >= 0 {
			cmp = strings.compare(all[i].message, added[j].message)
			if cmp == 0 {cmp = strings.compare(all[i].key, added[j].key)}
		}
		if cmp > 0 {
			all[w] = all[i]
			i -= 1
		} else {
			all[w] = added[j]
			j -= 1
		}
	}
}

// Index of id in the sorted rows or the insertion point.
find_row :: proc(c: ^Collection, id: string) -> (index: int, found: bool) {
	lo, hi := 0, len(c.rows)
	for lo < hi {
		mid := (lo + hi) / 2
		cmp := strings.compare(c.rows[mid].id, id)
		if cmp == 0 {return mid, true}
		if cmp < 0 {lo = mid + 1} else {hi = mid}
	}
	return lo, false
}

// Insert one projection unless the id is present. The first one stays.
// Returns false only when memory is short or the insert would clone nothing.
@(private)
row_insert :: proc(c: ^Collection, it: Item) -> (added: bool, ok: bool) {
	at, found := find_row(c, it.id)
	if found && MUTANT != "dup_insert" {return false, true}
	copy_item: Item
	id_ok, thread_ok, snippet_ok: bool
	copy_item.id, id_ok = clone_checked(it.id, c.alloc)
	copy_item.thread, thread_ok = clone_checked(it.thread, c.alloc)
	copy_item.snippet, snippet_ok = clone_checked(it.snippet, c.alloc)
	if !(id_ok && thread_ok && snippet_ok) {
		delete(copy_item.id, c.alloc)
		delete(copy_item.thread, c.alloc)
		delete(copy_item.snippet, c.alloc)
		return false, false
	}
	if _, err := inject_at(&c.rows, at, copy_item); err != nil {
		delete(copy_item.id, c.alloc)
		delete(copy_item.thread, c.alloc)
		delete(copy_item.snippet, c.alloc)
		return false, false
	}
	return true, true
}

@(private)
inject_at :: proc(a: ^[dynamic]Item, at: int, it: Item) -> (int, mem.Allocator_Error) {
	if _, err := append(a, Item{}); err != nil {return 0, err}
	copy(a[at + 1:], a[at:len(a) - 1])
	a[at] = it
	return at, nil
}

@(private)
cursor_seen :: proc(c: ^Collection, tok: string) -> bool {
	for s in c.cursors {
		if s == tok {return true}
	}
	return false
}

// Whether the consumed cursors can be the history of this head: one for every
// committed page but the first, which had none, each a token that may be sent,
// and none of them the next one. A shorter history would miss a cycle.
@(private)
history_sound :: proc(c: ^Collection) -> bool {
	want := c.gen - 1 if c.gen > 0 else 0
	if u64(len(c.cursors)) != want {return false}
	if c.cursor != "" && !valid_text(c.cursor) {return false}
	for tok in c.cursors {
		if !valid_text(tok) || tok == c.cursor {return false}
	}
	return true
}

// True when both hold the same head, rows, attachments and consumed cursors.
// Rows and attachments are sorted in both. The cursor history is compared as a
// set, because a load returns it sorted and a commit appends to it.
same_collection :: proc(a, b: ^Collection) -> bool {
	if a.gen != b.gen || a.cursor != b.cursor || a.done != b.done || a.calls != b.calls {return false}
	if len(a.rows) != len(b.rows) || len(a.attachments) != len(b.attachments) || len(a.cursors) != len(b.cursors) {return false}
	for row, i in a.rows {
		if row != b.rows[i] {return false}
	}
	for attachment, i in a.attachments {
		if attachment != b.attachments[i] {return false}
	}
	for tok in a.cursors {
		if !cursor_seen(b, tok) {return false}
	}
	return true
}

// page_admit decides whether one page read may be dispatched. It runs before
// the request. Success counts one admitted read.
page_admit :: proc(c: ^Collection, auth: Authority, cancelled: bool) -> Status {
	if auth != .Granted && MUTANT != "bypass_grant" {return .Denied}
	if cancelled && MUTANT != "ignore_cancel" {return .Cancelled}
	if c.done {return .Complete}
	// The head stores the count in a signed column.
	if c.calls >= u64(max(i64)) {return .Storage}
	c.calls += 1
	return .Ok
}

// The item indices of one page by id, then by their place in the page.
@(private)
item_order :: proc(items: []Item) -> (order: []int, ok: bool) {
	source := items
	less :: proc(data: rawptr, x, y: int) -> bool {
		items := (^[]Item)(data)^
		return items[x].id < items[y].id
	}
	return sorted_indices(len(items), &source, less)
}

// The first item of the page with id. order is item_order of the page.
@(private)
page_find :: proc(items: []Item, order: []int, id: string) -> (index: int, found: bool) {
	lo, hi := 0, len(order)
	for lo < hi {
		mid := (lo + hi) / 2
		if items[order[mid]].id < id {lo = mid + 1} else {hi = mid}
	}
	if lo == len(order) || items[order[lo]].id != id {return 0, false}
	return order[lo], true
}

// page_commit applies one staged page or refuses it. Authority and
// cancellation are checked again here because they can change after the read.
// Mutations happen only after every check passes. All scratch, from
// context.temp_allocator, is secured before the first row changes. Memory
// failure inside the mutation removes the rows of this page again; attachments
// are merged in last, when nothing can fail any more.
page_commit :: proc(c: ^Collection, pg: Page, auth: Authority, cancelled: bool) -> Status {
	if auth != .Granted && MUTANT != "bypass_grant" {return .Denied}
	if cancelled && MUTANT != "ignore_cancel" {
		if MUTANT == "early_cursor" {
			delete(c.cursor, c.alloc)
			c.cursor = strings.clone(pg.next, c.alloc)
		}
		return .Cancelled
	}
	if c.done {return .Complete}
	if pg.gen != c.gen || pg.cursor != c.cursor {return .Stale}
	if len(pg.next) > 0 && (pg.next == pg.cursor || cursor_seen(c, pg.next)) && MUTANT != "accept_cycle" {return .Cycle}
	for it in pg.items {
		if !valid_id(it.id) || !valid_id(it.thread) {return .Bad_Response}
	}
	// Identity consistency across the page and the committed rows.
	by_id, sorted := item_order(pg.items)
	differs, derr := make([]bool, len(pg.items), context.temp_allocator)
	// Which items row_insert added, so that each of them can be undone.
	added, aerr := make([]bool, len(pg.items), context.temp_allocator)
	if !sorted || derr != nil || aerr != nil {return .Storage}
	first := 0
	for k in 1 ..< len(by_id) {
		o, it := pg.items[by_id[first]], pg.items[by_id[k]]
		if o.id != it.id {
			first = k
			continue
		}
		differs[by_id[k]] = o.thread != it.thread || o.snippet != it.snippet
	}
	for it, i in pg.items {
		if differs[i] {return .Duplicate}
		if at, found := find_row(c, it.id); found && c.rows[at].thread != it.thread {return .Duplicate}
	}
	by_pair, checked := attachments_valid(pg, by_id)
	if checked != .Ok {return checked}
	// The clones of this page's attachments, in the order of storage.
	clones, cerr := make([]Attachment, len(pg.attachments), context.temp_allocator)
	if cerr != nil {return .Storage}
	// Stage every allocation the tail of the commit needs before any row
	// changes. Then only the field copies of the inserts can still fail.
	new_cursor, new_ok := clone_checked(pg.next, c.alloc)
	if !new_ok {return .Storage}
	consumed, consumed_ok := clone_checked(pg.cursor, c.alloc)
	if !consumed_ok {
		delete(new_cursor, c.alloc)
		return .Storage
	}
	cloned := 0
	committed := false
	// Until the page is in, its rows, clones and cursors go again.
	defer if !committed {
		for &a in clones[:cloned] {attachment_free(&a, c.alloc)}
		rollback_rows(c, pg.items, added)
		delete(consumed, c.alloc)
		delete(new_cursor, c.alloc)
	}
	if reserve(&c.rows, len(c.rows) + len(pg.items)) != nil ||
	   reserve(&c.attachments, len(c.attachments) + len(pg.attachments)) != nil ||
	   reserve(&c.cursors, len(c.cursors) + 1) != nil {
		return .Storage
	}
	for it, i in pg.items {
		a, ok := row_insert(c, it)
		if !ok {return .Storage}
		added[i] = a
	}
	// Only a message that this page added keeps its attachments. The first
	// committed projection of an older message stays as it is.
	for i in by_pair {
		a := pg.attachments[i]
		at, named := page_find(pg.items, by_id, a.message)
		if !named || !added[at] {continue}
		if _, present := find_attachment(c, a.message, a.key); present {continue}
		cp, ok := attachment_clone(a, c.alloc)
		if !ok {return .Storage}
		clones[cloned] = cp
		cloned += 1
	}
	old := len(c.attachments)
	if resize(&c.attachments, old + cloned) != nil {return .Storage}
	if len(pg.cursor) > 0 {
		if _, err := append(&c.cursors, consumed); err != nil {
			resize(&c.attachments, old)
			return .Storage
		}
	}
	committed = true
	// The collection owns the clones from here on.
	attachment_merge(c.attachments[:], old, clones[:cloned])
	delete(c.cursor, c.alloc)
	c.cursor = new_cursor
	c.done = len(pg.next) == 0
	c.gen += 1
	return .Ok
}

// The attachment indices of one page by message, key, then their place in the
// page.
@(private)
attachment_order :: proc(attachments: []Attachment) -> (order: []int, ok: bool) {
	source := attachments
	less :: proc(data: rawptr, x, y: int) -> bool {
		atts := (^[]Attachment)(data)^
		if atts[x].message != atts[y].message {return atts[x].message < atts[y].message}
		return atts[x].key < atts[y].key
	}
	return sorted_indices(len(source), &source, less)
}

// attachments_valid checks identities before any row changes. Every attachment
// names a page item, carries a key, and no pair repeats. The first fault in the
// order of the page decides. order, from context.temp_allocator, holds the
// attachments by message, key and place in the page.
@(private)
attachments_valid :: proc(pg: Page, by_id: []int) -> (order: []int, st: Status) {
	if len(pg.attachments) > MAX_PAGE_ATTACHMENTS {return nil, .Limit}
	source := pg.attachments
	by_pair, sorted := attachment_order(source)
	repeated, err := make([]bool, len(source), context.temp_allocator)
	if !sorted || err != nil {return nil, .Storage}
	for k in 1 ..< len(by_pair) {
		when ODIN_TEST {compared += 1}
		a, b := source[by_pair[k - 1]], source[by_pair[k]]
		repeated[by_pair[k]] = a.message == b.message && a.key == b.key
	}
	for a, i in source {
		// The root part of a mail that is one file has the part id "".
		if !valid_id(a.message) || len(a.key) == 0 || a.size < 0 {return nil, .Bad_Response}
		if _, named := page_find(pg.items, by_id, a.message); !named {return nil, .Bad_Response}
		if repeated[i] {return nil, .Duplicate}
	}
	return by_pair, .Ok
}

@(private)
rollback_rows :: proc(c: ^Collection, items: []Item, added: []bool) {
	for it, i in items {
		if !added[i] {continue}
		at, found := find_row(c, it.id)
		if !found {continue}
		r := c.rows[at]
		delete(r.id, c.alloc)
		delete(r.thread, c.alloc)
		delete(r.snippet, c.alloc)
		ordered_remove(&c.rows, at)
	}
}

// digest renders the committed snapshot as stable JSON. Order is bytewise by
// thread, then message id. It excludes clocks, cursors and arrival order. The
// text is exactly as long as its allocation from allocator, which the caller
// frees. It is "" and ok false when any part had no memory.
digest :: proc(c: ^Collection, allocator: mem.Allocator) -> (text: string, ok: bool) #optional_ok {
	whole, st := digest_within(c, max(int), allocator)
	return whole, st == .Ok
}

// Why rendering has to stop, or Ok. Lost bytes are told before the length,
// which they would have shortened.
@(private)
rendering :: proc(line: ^Output, limit: int) -> Status {
	if line.short {return .Storage}
	return .Limit if strings.builder_len(line.text) > limit else .Ok
}

// Whether need more bytes may follow. Asked before preparing or writing what the
// text cannot do without, so that no work is done for bytes that cannot fit.
// The length is at most limit here, so the difference cannot overflow.
@(private)
room_for :: proc(line: ^Output, limit, need: int) -> Status {
	if st := rendering(line, limit); st != .Ok {return st}
	return .Limit if need > limit - strings.builder_len(line.text) else .Ok
}

// digest of at most limit bytes. Limit as soon as the text is longer or cannot
// be finished: the rest is not prepared or rendered and nothing is copied to
// allocator. Storage without memory.
@(private)
digest_within :: proc(c: ^Collection, limit: int, allocator: mem.Allocator) -> (text: string, st: Status) {
	less :: proc(data: rawptr, x, y: int) -> bool {
		c := (^Collection)(data)
		return item_less(c.rows[x], c.rows[y])
	}
	order, sorted := sorted_indices(len(c.rows), c, less)
	if !sorted {return "", .Storage}
	line: Output
	if !output_init(&line) {return "", .Storage}
	defer output_destroy(&line)
	b := &line.text
	threads := 0
	last := ""
	for i, k in order {
		r := c.rows[i]
		if k == 0 || r.thread != last {threads += 1}
		last = r.thread
	}
	strings.write_string(b, "{\"threads\":")
	strings.write_int(b, threads)
	strings.write_string(b, ",\"messages\":")
	strings.write_int(b, len(c.rows))
	strings.write_string(b, ",\"complete\":")
	strings.write_string(b, "true" if c.done else "false")
	strings.write_string(b, ",\"items\":[")
	for i, k in order {
		// The comma, if any, and at least the opening of the entry.
		if full := room_for(&line, limit, 2 if k > 0 else 1); full != .Ok {return "", full}
		if k > 0 {strings.write_byte(b, ',')}
		r := c.rows[i]
		when ODIN_TEST {rendered += 1}
		message_json(b, Message{r.id, r.thread, r.snippet})
		if full := rendering(&line, limit); full != .Ok {return "", full}
	}
	if full := room_for(&line, limit, 1); full != .Ok {return "", full}
	strings.write_byte(b, ']')
	if len(c.attachments) > 0 {
		if wst := write_attachments(&line, c, limit); wst != .Ok {return "", wst}
	}
	if full := room_for(&line, limit, 1); full != .Ok {return "", full}
	strings.write_byte(b, '}')
	if full := rendering(&line, limit); full != .Ok {return "", full}
	owned, err := strings.clone(strings.to_string(line.text), allocator)
	if err != nil {return "", .Storage}
	return owned, .Ok
}

// Attachment projections in bytewise thread, message and part order; equal
// parts keep the order of storage. A collection without attachments writes
// nothing here, so its bytes are as before.
@(private)
write_attachments :: proc(line: ^Output, c: ^Collection, limit: int) -> Status {
	OPEN :: ",\"attachments\":["
	// The list is not empty, so its opening and a first entry must both fit.
	if full := room_for(line, limit, len(OPEN) + 1); full != .Ok {return full}
	threads, terr := make([]string, len(c.attachments), context.temp_allocator)
	if terr != nil {return .Storage}
	for a, i in c.attachments {
		at, found := find_row(c, a.message)
		threads[i] = c.rows[at].thread if found else ""
	}
	Source :: struct {
		c:       ^Collection,
		threads: []string,
	}
	source := Source{c, threads}
	less :: proc(data: rawptr, x, y: int) -> bool {
		s := (^Source)(data)
		a, o := s.c.attachments[x], s.c.attachments[y]
		if s.threads[x] != s.threads[y] {return s.threads[x] < s.threads[y]}
		if a.message != o.message {return a.message < o.message}
		return a.part < o.part
	}
	order, sorted := sorted_indices(len(c.attachments), &source, less)
	if !sorted {return .Storage}
	b := &line.text
	strings.write_string(b, OPEN)
	for i, k in order {
		if full := room_for(line, limit, 2 if k > 0 else 1); full != .Ok {return full}
		if k > 0 {strings.write_byte(b, ',')}
		a := c.attachments[i]
		when ODIN_TEST {rendered += 1}
		strings.write_string(b, "{\"messageId\":")
		write_json_string(b, a.message)
		strings.write_string(b, ",\"partId\":")
		write_json_string(b, a.part)
		if !strings.has_prefix(a.key, "p.") {
			strings.write_string(b, ",\"attachmentId\":")
			write_json_string(b, a.key)
		}
		strings.write_string(b, ",\"filename\":")
		write_json_string(b, a.filename)
		strings.write_string(b, ",\"mimeType\":")
		write_json_string(b, a.mime)
		strings.write_string(b, ",\"size\":")
		strings.write_int(b, a.size)
		strings.write_string(b, ",\"status\":")
		write_json_string(b, part_status_name(a.status))
		if len(a.category) > 0 {
			strings.write_string(b, ",\"category\":")
			write_json_string(b, a.category)
		}
		if len(a.summary) > 0 {
			strings.write_string(b, ",\"preview\":")
			write_json_string(b, a.summary)
		}
		strings.write_byte(b, '}')
		if full := rendering(line, limit); full != .Ok {return full}
	}
	if full := room_for(line, limit, 1); full != .Ok {return full}
	strings.write_byte(b, ']')
	return rendering(line, limit)
}

@(private)
item_less :: proc(a, b: Item) -> bool {
	if a.thread != b.thread {return a.thread < b.thread}
	return a.id < b.id
}
