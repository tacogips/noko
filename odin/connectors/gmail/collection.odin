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

// Insert one clone unless the pair is present. The first one stays.
@(private)
attachment_insert :: proc(c: ^Collection, a: Attachment) -> (added: bool, ok: bool) {
	at, found := find_attachment(c, a.message, a.key)
	if found {return false, true}
	cp, cloned := attachment_clone(a, c.alloc)
	if !cloned {return false, false}
	if _, err := append(&c.attachments, Attachment{}); err != nil {
		attachment_free(&cp, c.alloc)
		return false, false
	}
	copy(c.attachments[at + 1:], c.attachments[at:len(c.attachments) - 1])
	c.attachments[at] = cp
	return true, true
}

// Remove every attachment of one message. Used to undo a refused page.
@(private)
remove_message_attachments :: proc(c: ^Collection, message: string) {
	at, _ := find_attachment(c, message, "")
	for at < len(c.attachments) && c.attachments[at].message == message {
		attachment_free(&c.attachments[at], c.alloc)
		ordered_remove(&c.attachments, at)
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
	c.calls += 1
	return .Ok
}

// page_commit applies one staged page or refuses it. Authority and
// cancellation are checked again here because they can change after the read.
// Mutations happen only after every check passes. Memory failure inside the
// mutation rolls the collection back by rebuilding from the saved lengths.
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
	for it, i in pg.items {
		for j in 0 ..< i {
			o := pg.items[j]
			if o.id == it.id && (o.thread != it.thread || o.snippet != it.snippet) {return .Duplicate}
		}
		if at, found := find_row(c, it.id); found && c.rows[at].thread != it.thread {return .Duplicate}
	}
	if st := attachments_valid(pg); st != .Ok {return st}
	// Stage every allocation the tail of the commit needs before any row
	// changes. Then only the field copies of the inserts can still fail.
	new_cursor, new_ok := clone_checked(pg.next, c.alloc)
	if !new_ok {return .Storage}
	consumed, consumed_ok := clone_checked(pg.cursor, c.alloc)
	if !consumed_ok {
		delete(new_cursor, c.alloc)
		return .Storage
	}
	if reserve(&c.rows, len(c.rows) + len(pg.items)) != nil ||
	   reserve(&c.attachments, len(c.attachments) + len(pg.attachments)) != nil ||
	   reserve(&c.cursors, len(c.cursors) + 1) != nil {
		delete(new_cursor, c.alloc)
		delete(consumed, c.alloc)
		return .Storage
	}
	rows_before := len(c.rows)
	// Room to undo every insert, secured before the first one.
	added, aerr := make([dynamic]string, 0, len(pg.items), context.temp_allocator)
	if aerr != nil {
		delete(new_cursor, c.alloc)
		delete(consumed, c.alloc)
		return .Storage
	}
	for it in pg.items {
		a, ok := row_insert(c, it)
		if !ok {
			rollback_rows(c, added[:], rows_before)
			delete(new_cursor, c.alloc)
			delete(consumed, c.alloc)
			return .Storage
		}
		if a {append(&added, it.id)}
	}
	// Only a message that this page added keeps its attachments. The first
	// committed projection of an older message stays as it is.
	for a in pg.attachments {
		is_new := false
		for id in added {
			if id == a.message {is_new = true}
		}
		if !is_new {continue}
		if _, ok := attachment_insert(c, a); !ok {
			rollback_rows(c, added[:], rows_before)
			delete(new_cursor, c.alloc)
			delete(consumed, c.alloc)
			return .Storage
		}
	}
	if len(pg.cursor) > 0 {
		if _, err := append(&c.cursors, consumed); err != nil {
			delete(consumed, c.alloc)
			delete(new_cursor, c.alloc)
			rollback_rows(c, added[:], rows_before)
			return .Storage
		}
	}
	delete(c.cursor, c.alloc)
	c.cursor = new_cursor
	c.done = len(pg.next) == 0
	c.gen += 1
	return .Ok
}

// attachments_valid checks identities before any row changes. Every attachment
// names a page item, carries a key, and no pair repeats.
@(private)
attachments_valid :: proc(pg: Page) -> Status {
	if len(pg.attachments) > MAX_PAGE_ATTACHMENTS {return .Limit}
	for a, i in pg.attachments {
		// The root part of a mail that is one file has the part id "".
		if !valid_id(a.message) || len(a.key) == 0 || a.size < 0 {return .Bad_Response}
		named := false
		for it in pg.items {
			if it.id == a.message {named = true}
		}
		if !named {return .Bad_Response}
		for j in 0 ..< i {
			o := pg.attachments[j]
			if o.message == a.message && o.key == a.key {return .Duplicate}
		}
	}
	return .Ok
}

@(private)
rollback_rows :: proc(c: ^Collection, added: []string, before: int) {
	for id in added {
		remove_message_attachments(c, id)
		at, found := find_row(c, id)
		if !found {continue}
		r := c.rows[at]
		delete(r.id, c.alloc)
		delete(r.thread, c.alloc)
		delete(r.snippet, c.alloc)
		ordered_remove(&c.rows, at)
	}
	_ = before
}

// digest renders the committed snapshot as stable JSON. Order is bytewise by
// thread, then message id. It excludes clocks, cursors and arrival order. The
// text is exactly as long as its allocation from allocator, which the caller
// frees. It is "" and ok false when any part had no memory.
digest :: proc(c: ^Collection, allocator: mem.Allocator) -> (text: string, ok: bool) #optional_ok {
	order, oerr := make([]int, len(c.rows), context.temp_allocator)
	if oerr != nil {return "", false}
	for &slot, i in order {slot = i}
	// Insertion sort keeps the tiny dependency surface and is stable.
	for i in 1 ..< len(order) {
		x := order[i]
		j := i
		for j > 0 && item_less(c.rows[x], c.rows[order[j - 1]]) {
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = x
	}
	line: Output
	if !output_init(&line) {return "", false}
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
		if k > 0 {strings.write_byte(b, ',')}
		r := c.rows[i]
		message_json(b, Message{r.id, r.thread, r.snippet})
	}
	strings.write_byte(b, ']')
	if len(c.attachments) > 0 && !write_attachments(b, c) {return "", false}
	strings.write_byte(b, '}')
	if line.short {return "", false}
	owned, err := strings.clone(strings.to_string(line.text), allocator)
	if err != nil {return "", false}
	return owned, true
}

// Attachment projections in bytewise thread, message and part order. A
// collection without attachments writes nothing here, so its bytes are as
// before. False, with nothing written, without memory for the order.
@(private)
write_attachments :: proc(b: ^strings.Builder, c: ^Collection) -> bool {
	threads, terr := make([]string, len(c.attachments), context.temp_allocator)
	order, oerr := make([]int, len(c.attachments), context.temp_allocator)
	if terr != nil || oerr != nil {return false}
	for a, i in c.attachments {
		at, found := find_row(c, a.message)
		threads[i] = c.rows[at].thread if found else ""
		order[i] = i
	}
	less :: proc(c: ^Collection, threads: []string, x, y: int) -> bool {
		a, o := c.attachments[x], c.attachments[y]
		if threads[x] != threads[y] {return threads[x] < threads[y]}
		if a.message != o.message {return a.message < o.message}
		return a.part < o.part
	}
	for i in 1 ..< len(order) {
		x := order[i]
		j := i
		for j > 0 && less(c, threads, x, order[j - 1]) {
			order[j] = order[j - 1]
			j -= 1
		}
		order[j] = x
	}
	strings.write_string(b, ",\"attachments\":[")
	for i, k in order {
		if k > 0 {strings.write_byte(b, ',')}
		a := c.attachments[i]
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
	}
	strings.write_byte(b, ']')
	return true
}

@(private)
item_less :: proc(a, b: Item) -> bool {
	if a.thread != b.thread {return a.thread < b.thread}
	return a.id < b.id
}
