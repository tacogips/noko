#+build darwin
package researchcli

// Topic-checked retrieval over one in-memory Hako index of knowledge notes and
// board task titles. Nothing is written.

import kn "../knowledge"
import kstore "../knowledge/store"
import rs "../research"
import wb "../workboard"
import board "../workboard/store"
import hako "../../vendor/hako/search"
import "core:mem"
import "core:strings"

@(private)
HAKO_SCOPE :: "noko-research"
@(private)
CHAT_LIBRARY :: "research"
@(private)
CHAT_NOTEBOOK :: "chat-log"

@(private)
Source :: struct {
	key:  string,
	text: string,
}

@(private)
source_strings_release :: proc(sources: []Source, allocator: mem.Allocator) {
	for s in sources {
		delete(s.key, allocator)
		delete(s.text, allocator)
	}
}

@(private)
sources_release :: proc(sources: []Source, allocator := context.allocator) {
	source_strings_release(sources, allocator)
	delete(sources, allocator)
}

@(private)
Source_Buffer :: struct {
	items: [rs.MAX_HITS]Source,
	count: int,
}

@(private)
source_keep :: proc(list: ^Source_Buffer, capture: ^rs.Policy_Capture, topic: wb.Topic_ID,
                   key, text: string, remaining: ^int, allocator: mem.Allocator) -> (kept, ok: bool) {
	end := min(len(text), remaining^)
	for end > 0 && end < len(text) && text[end] & 0xc0 == 0x80 {end -= 1}
	if end == 0 {return false, true}
	if list.count == len(list.items) {return false, false}

	own_key, key_error := strings.clone(key, allocator)
	if key_error != nil {return false, false}
	own_text, text_error := strings.clone(text[:end], allocator)
	if text_error != nil {
		delete(own_key, allocator)
		return false, false
	}
	list.items[list.count] = {key = own_key, text = own_text}
	list.count += 1
	if !rs.policy_keep(capture, topic) {return false, false}
	remaining^ -= end
	return true, true
}

// On success the caller owns an exact-size slice and the buffer owns nothing.
@(private)
source_finish :: proc(list: ^Source_Buffer, allocator: mem.Allocator) -> ([]Source, bool) {
	if list.count == 0 {return nil, true}
	out, err := make([]Source, list.count, allocator)
	if err != nil {return nil, false}
	copy(out, list.items[:list.count])
	list^ = {}
	return out, true
}

@(private)
redacted :: proc(text: string, allocator := context.allocator) -> (string, bool) {
	out, why := kn.markdown_prepare(text, allocator)
	return out, why == .None
}

@(private)
index_put :: proc(index: ^hako.Index, key: rs.Doc_Key, title, body: string) -> bool {
	k := key
	record := hako.Record{key = {scope = HAKO_SCOPE, kind = .Document, id = string(k.bytes[:])}, title = title, body = body}
	return hako.upsert(index, record) == .None
}

@(private)
index_notes :: proc(index: ^hako.Index, store: ^kstore.Store, state: ^kn.State, grant: kn.Grant) -> bool {
	after := kn.Note_ID(0)
	for {
		page, why := kn.list(state, grant, kn.Filter{}, after, kn.MAX_PAGE, context.allocator)
		if why != .None {return false}
		defer kn.page_release(&page, context.allocator)
		for row in page.rows {
			if kstore.verify(store, state, row.id) != .None {return false}
			text, rwhy := kn.read_markdown(state, grant, row.id, row.revision, context.allocator)
			if rwhy != .None {return false}
			defer delete(text)
			if !index_put(index, rs.doc_key_make(.Note, u64(row.id)), row.title, text) {return false}
		}
		if page.next == 0 {return true}
		after = page.next
	}
}

// Sources for one question in ranked order, at most 32 KiB of text in total.
@(private)
gather :: proc(b: ^Binding, chosen: wb.Topic_ID, general_allowed: bool, question: string) -> (out: []Source, ok: bool) {
	policy := b.policy
	_ = policy_refuse(b)
	if policy.phase != .Eligible || !policy.general_queried || policy.capture.chosen.id != chosen ||
		general_allowed != rs.policy_general_allowed(&policy.capture) {return}
	chosen_id := chosen
	chosen_text := wb.topic_string(&chosen_id)
	kstorage, kwhy := kstore.open(b.dirs[.Knowledge].fd)
	if kwhy != .None {return}
	defer kstore.close(kstorage)
	notes, nwhy := kstore.snapshot(kstorage)
	if nwhy != .None {return}
	defer kn.state_release(&notes)
	bstorage, bwhy := board.open(b.dirs[.Board].fd)
	if bwhy != .None {return}
	defer board.close(bstorage)
	tasks, twhy := board.snapshot(bstorage)
	if twhy != .None {return}
	defer wb.state_release(&tasks)

	topics := [2]string{chosen_text, rs.GENERAL_TOPIC}
	count := 1
	if general_allowed && chosen_text != rs.GENERAL_TOPIC {count = 2}
	scopes: [4]kn.Scope
	n := 0
	for topic in topics[:count] {
		scopes[n] = {library = b.library, notebook = b.notebook, topic = topic}
		n += 1
		if b.library != CHAT_LIBRARY || b.notebook != CHAT_NOTEBOOK {
			scopes[n] = {library = CHAT_LIBRARY, notebook = CHAT_NOTEBOOK, topic = topic}
			n += 1
		}
	}
	grant := kn.Grant{actor = .User, ops = {.List, .Read, .Read_Content}, scopes = scopes[:n]}

	index, herr := hako.open_memory()
	if herr != .None {return}
	defer hako.close(index)
	if !index_notes(index, kstorage, &notes, grant) {return}
	for &t in tasks.tasks {
		if t.kind != .Task || !rs.allow_hit(wb.topic_string(&t.topic), chosen_text, general_allowed) {continue}
		title := redacted(t.title) or_return
		defer delete(title)
		if !index_put(index, rs.doc_key_make(.Item, u64(t.id)), title, "") {return}
	}

	hits, qerr := hako.query(index, hako.Query{scope = HAKO_SCOPE, kind = .Document, text = question, relaxed = true, limit = rs.MAX_HITS})
	if qerr != .None {return}
	defer hako.free_hits(hits)

	list: Source_Buffer
	defer source_strings_release(list.items[:list.count], context.allocator)
	remaining := rs.MAX_SOURCE_BYTES
	for hit in hits {
		if remaining == 0 {break}
		kind, id, kok := rs.doc_key_parse(hit.record.key.id)
		if !kok {return}
		topic: wb.Topic_ID
		raw: string
		owned := false
		defer if owned {delete(raw)}
		// Read the source again from the captured snapshot and recheck its topic.
		switch kind {
		case .Note:
			at := kn.find_note(&notes, kn.Note_ID(id))
			if at < 0 {continue}
			note := &notes.notes[at]
			if !note.has_topic || !rs.allow_hit(note.topic, chosen_text, general_allowed) {continue}
			text, rwhy := kn.read_markdown(&notes, grant, note.id, note.revision, context.allocator)
			if rwhy == .Denied {continue}
			if rwhy != .None {return}
			raw, owned = text, true
			parsed, valid := wb.topic_make(note.topic)
			if !valid {return}
			topic = parsed
		case .Item:
			at := wb.find_task(&tasks, wb.Task_ID(id))
			if at < 0 {continue}
			task := &tasks.tasks[at]
			if task.kind != .Task || !rs.allow_hit(wb.topic_string(&task.topic), chosen_text, general_allowed) {continue}
			raw = task.title
			topic = task.topic
		}
		clean := redacted(raw) or_return
		defer delete(clean)
		kept, retained := source_keep(&list, &policy.capture, topic, hit.record.key.id, clean, &remaining, context.allocator)
		if !retained {return}
		if !kept {break}
	}
	result, allocated := source_finish(&list, context.allocator)
	if !allocated {return}
	policy.capture.sealed = true
	policy.phase = .Gathered
	b.policy = policy
	return result, true
}
