package searchcli

// Pure argument grammar. No filesystem, environment or clock. Rejected input
// is never echoed. The query text is the positional words joined by one space,
// everything after a bare "--" is data, and every other word is a flag.

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import wb "../workboard"

USAGE :: "usage: noko search [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)]\n" +
	"                   [--scope all|tasks|comments|notes] [--topic NAME | --topicless] [--library NAME] [--notebook NAME] [--class NAME]...\n" +
	"                   [--mode literal|word] [--limit 1..50] [--output text|json] [--] QUERY...\n"

HELP :: "noko search: lexical search over local committed Noko stores\n\n" +
	USAGE +
	"\nSearches only the stores you name with explicit private directories: the workboard (tasks and their comments)\n" +
	"in one topic, and the notes of one exact library/notebook/topic scope. Nothing else is read, written or contacted.\n" +
	"A source is required exactly when the scope needs it (all: both; tasks, comments: board; notes: knowledge).\n" +
	"Without --scope the union covers the bound sources: a board alone searches tasks and comments, knowledge alone searches notes.\n" +
	"The query is the words joined by one space, 1..4096 bytes; after -- every word is data. Default mode literal matches\n" +
	"exact text; word matches words and falls back to substring. --limit 1..50 (default 20), --output text (default) or json.\n" +
	"--topic and --topicless narrow, never grant; an unknown topic returns no results. --library, --notebook and --class\n" +
	"narrow notes only. Results are one ranking by the engine order, ties by key, ranks start at 1.\n" +
	"JSON: {\"results\":[{\"doc_key\":..,\"rank\":N,\"snippet\":..,\"title\":..}]}. Exit 0 results (possibly none), 1 operational\n" +
	"failure with no partial results, 2 usage. Coverage is local lexical only; link relevance, Jev scoring and research are not offered.\n" +
	"Example: noko search --board ./board --board-topic ops --scope tasks quartzneedle\n"

INDEX_USAGE :: "usage: noko search-index (rebuild|sync|status) --index DIR [--board DIR --board-topic SLUG] [--knowledge DIR (--note-scope LIB BOOK TOPIC | --note-scope-none LIB BOOK)] [--output text|json]\n" +
	"       noko search-index query --index DIR [the noko search options] [--] QUERY...\n"

INDEX_HELP :: "noko search-index: explicit local persistent index of the committed Noko stores you name\n\n" +
	INDEX_USAGE +
	"\nPlain noko search never reads or writes an index. rebuild writes a new generation from the complete committed stores.\n" +
	"sync applies the exact difference to the published generation and refuses a regression, a changed image or another binding.\n" +
	"status reports the generation, the applied and current versions and freshness, never document data. query ranks like noko search\n" +
	"but needs a fresh matching generation, never syncs and never falls back to disposable search. --index names a private (0700)\n" +
	"directory that is never one of the store directories. Writes happen only for rebuild and sync, inside that directory.\n" +
	"Exit 0 success, 1 operational failure with no partial output, 2 usage.\n" +
	"Example: noko search-index rebuild --index ./index --board ./board --board-topic ops\n"

@(private)
own :: proc(p: ^Parsed, s: string) -> (string, bool) {
	if len(s) == 0 {return "", true}
	buf, err := make([]u8, len(s), p.allocator)
	if err != .None {return "", false}
	copy(buf, s)
	out := string(buf)
	if _, aerr := append(&p.owned, out); aerr != .None {
		delete(buf, p.allocator)
		return "", false
	}
	return out, true
}

// Clean display-safe name: valid UTF-8, no C0 or DEL controls, not blank.
@(private)
name_ok :: proc(s: string, max_bytes: int) -> bool {
	if len(s) == 0 || len(s) > max_bytes || !utf8.valid_string(s) {return false}
	visible := false
	for r in s {
		if r < 0x20 || r == 0x7f {return false}
		if r != ' ' && r != 0x3000 && r != 0xA0 {visible = true}
	}
	return visible
}

@(private)
path_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > MAX_PATH_BYTES {return false}
	for i in 0 ..< len(s) {
		if s[i] == 0 {return false}
	}
	return true
}

@(private)
has_values :: proc(args: []string, at, count: int) -> bool {
	if at + count > len(args) {return false}
	// Multi-value flags never swallow a following option.
	if count > 1 {
		for k in 0 ..< count {
			if strings.has_prefix(args[at + k], "-") {return false}
		}
	}
	return true
}

// Enough decimal digits for MAX_LIMIT with room for a leading zero.
@(private)
MAX_LIMIT_DIGITS :: 4

@(private)
parse_limit :: proc(s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > MAX_LIMIT_DIGITS {return 0, false}
	v := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {return 0, false}
		v = v * 10 + int(s[i] - '0')
	}
	return v, v >= MIN_LIMIT && v <= MAX_LIMIT
}

// "topic:slug" or "slug" becomes the canonical board topic string.
board_topic_of :: proc(text: string) -> (wb.Topic_ID, bool) {
	slug := text
	if strings.has_prefix(text, wb.TOPIC_PREFIX) {slug = text[len(wb.TOPIC_PREFIX):]}
	if len(slug) == 0 || len(slug) > wb.MAX_TOPIC_SLUG {return {}, false}
	buf: [len(wb.TOPIC_PREFIX) + wb.MAX_TOPIC_SLUG]u8
	n := copy(buf[:], wb.TOPIC_PREFIX)
	n += copy(buf[n:], slug)
	return wb.topic_make(string(buf[:n]))
}

scope_needs_board :: proc "contextless" (s: Scope) -> bool {
	return s != .Notes
}

scope_needs_notes :: proc "contextless" (s: Scope) -> bool {
	return s == .All || s == .Notes
}

// Which grammar a parse accepts. Plain search never accepts --index.
@(private)
Parse_Kind :: enum u8 {
	Search,
	Build, // rebuild, sync and status take bindings only, no query and no filters
	Query, // search-index query takes the search grammar plus --index
}

// Parse the words after "noko search". The result borrows nothing from argv.
parse :: proc(argv: []string, allocator := context.allocator) -> (p: Parsed, f: Parse_Failure) {
	return parse_kind(argv, .Search, allocator)
}

// Parse the words after "noko search-index": ACTION then options.
parse_index :: proc(argv: []string, allocator := context.allocator) -> (p: Parsed, f: Parse_Failure) {
	if len(argv) == 1 && (argv[0] == "--help" || argv[0] == "-h") {
		p.allocator = allocator
		p.help = true
		return p, .None
	}
	if len(argv) == 0 {return {}, .Usage}
	action: Index_Action
	switch argv[0] {
	case "rebuild": action = .Rebuild
	case "sync": action = .Sync
	case "status": action = .Status
	case "query": action = .Query
	case: return {}, .Usage
	}
	if len(argv) > 1 && argv[1] == "--topic-memory" {
		return parse_topic_memory(argv[1:], action, allocator)
	}
	p, f = parse_kind(argv[1:], .Query if action == .Query else .Build, allocator)
	if f != .None {return {}, f}
	p.action = action
	return p, .None
}

@(private)
parse_kind :: proc(argv: []string, kind: Parse_Kind, allocator: mem.Allocator) -> (p: Parsed, f: Parse_Failure) {
	p.allocator = allocator
	p.owned = make([dynamic]string, allocator)
	p.classes = make([dynamic]string, allocator)
	p.request = Request{scope = .All, mode = .Literal, limit = DEFAULT_LIMIT, output = .Text}
	got := parse_into(&p, argv, kind)
	if got != .None {
		parsed_release(&p)
		return {}, got
	}
	return p, .None
}

// A single-valued flag whose value is a name (or an absolute path): rejects a
// repeat, a missing or invalid value, copies the value into p's ownership and
// advances the cursor past it.
@(private)
take_owned :: proc(p: ^Parsed, argv: []string, i: ^int, seen: ^bool, as_path: bool) -> (value: string, f: Parse_Failure) {
	if seen^ || !has_values(argv, i^, 1) {return "", .Usage}
	valid := path_ok(argv[i^]) if as_path else name_ok(argv[i^], MAX_NAME_BYTES)
	if !valid {return "", .Usage}
	seen^ = true
	owned, ok := own(p, argv[i^])
	if !ok {return "", .Allocation}
	i^ += 1
	return owned, .None
}

@(private)
parse_into :: proc(p: ^Parsed, argv: []string, kind: Parse_Kind) -> Parse_Failure {
	if kind == .Search && len(argv) == 1 && (argv[0] == "--help" || argv[0] == "-h") {
		p.help = true
		return .None
	}
	req := &p.request
	words := make([dynamic]string, p.allocator)
	defer delete(words)
	seen: struct {
		scope, topic, library, notebook, mode, limit, output, board, board_topic, knowledge, note_scope, index: bool,
	}
	board_dir, board_topic_text, know_dir, lib, book: string
	note_topic: Maybe(string)
	data_only := false
	i := 0
	// value fetches the next word for a flag; a flag value may start with "-".
	for i < len(argv) {
		arg := argv[i]
		i += 1
		if !data_only && arg == "--" {
			data_only = true
			continue
		}
		if data_only || !strings.has_prefix(arg, "-") {
			append(&words, arg)
			continue
		}
		if arg == "--topicless" {
			if req.topicless {return .Usage}
			req.topicless = true
			continue
		}
		switch arg {
		case "--scope":
			if seen.scope || !has_values(argv, i,1) {return .Usage}
			seen.scope = true
			switch argv[i] {
			case "all": req.scope = .All
			case "tasks": req.scope = .Tasks
			case "comments": req.scope = .Comments
			case "notes", "knowledge": req.scope = .Notes
			case: return .Usage
			}
			i += 1
		case "--topic":
			f: Parse_Failure
			req.topic, f = take_owned(p, argv, &i, &seen.topic, false)
			if f != .None {return f}
		case "--library":
			f: Parse_Failure
			req.library, f = take_owned(p, argv, &i, &seen.library, false)
			if f != .None {return f}
		case "--notebook":
			f: Parse_Failure
			req.notebook, f = take_owned(p, argv, &i, &seen.notebook, false)
			if f != .None {return f}
		case "--class":
			if !has_values(argv, i,1) || !name_ok(argv[i], MAX_CLASS_BYTES) || len(p.classes) >= MAX_CLASSES {return .Usage}
			for c in p.classes {
				if c == argv[i] {return .Usage}
			}
			t, ok := own(p, argv[i])
			if !ok {return .Allocation}
			append(&p.classes, t)
			i += 1
		case "--mode":
			if seen.mode || !has_values(argv, i,1) {return .Usage}
			seen.mode = true
			switch argv[i] {
			case "literal": req.mode = .Literal
			case "word": req.mode = .Word
			case: return .Usage
			}
			i += 1
		case "--limit":
			if seen.limit || !has_values(argv, i,1) {return .Usage}
			seen.limit = true
			v, ok := parse_limit(argv[i])
			if !ok {return .Usage}
			req.limit = v
			i += 1
		case "--output":
			if seen.output || !has_values(argv, i,1) {return .Usage}
			seen.output = true
			switch argv[i] {
			case "text": req.output = .Text
			case "json": req.output = .Json
			case: return .Usage
			}
			i += 1
		case "--index":
			// Only the explicit search-index command names an index directory.
			if kind == .Search {return .Usage}
			f: Parse_Failure
			p.index_dir, f = take_owned(p, argv, &i, &seen.index, true)
			if f != .None {return f}
		case "--board":
			f: Parse_Failure
			board_dir, f = take_owned(p, argv, &i, &seen.board, true)
			if f != .None {return f}
		case "--board-topic":
			if seen.board_topic || !has_values(argv, i,1) {return .Usage}
			seen.board_topic = true
			id, tok := board_topic_of(argv[i])
			if !tok {return .Usage}
			local := id
			t, ok := own(p, wb.topic_string(&local))
			if !ok {return .Allocation}
			board_topic_text = t
			i += 1
		case "--knowledge":
			f: Parse_Failure
			know_dir, f = take_owned(p, argv, &i, &seen.knowledge, true)
			if f != .None {return f}
		case "--note-scope":
			if seen.note_scope || !has_values(argv, i,3) {return .Usage}
			if !name_ok(argv[i], MAX_NAME_BYTES) || !name_ok(argv[i + 1], MAX_NAME_BYTES) || !name_ok(argv[i + 2], MAX_NAME_BYTES) {return .Usage}
			seen.note_scope = true
			ok1, ok2, ok3: bool
			lib, ok1 = own(p, argv[i])
			book, ok2 = own(p, argv[i + 1])
			tt: string
			tt, ok3 = own(p, argv[i + 2])
			if !(ok1 && ok2 && ok3) {return .Allocation}
			note_topic = tt
			i += 3
		case "--note-scope-none":
			if seen.note_scope || !has_values(argv, i,2) {return .Usage}
			if !name_ok(argv[i], MAX_NAME_BYTES) || !name_ok(argv[i + 1], MAX_NAME_BYTES) {return .Usage}
			seen.note_scope = true
			ok1, ok2: bool
			lib, ok1 = own(p, argv[i])
			book, ok2 = own(p, argv[i + 1])
			if !(ok1 && ok2) {return .Allocation}
			note_topic = nil
			i += 2
		case:
			// Includes the historical scoring flags: not offered here.
			return .Usage
		}
	}
	if req.topicless && seen.topic {return .Usage}
	// Without --scope the union covers exactly the sources that were bound.
	if !seen.scope {
		has_b := seen.board || seen.board_topic
		has_n := seen.knowledge || seen.note_scope
		if has_b && !has_n {
			req.scope = .Work
		} else if has_n && !has_b {
			req.scope = .Notes
		}
	}

	if kind != .Search && !seen.index {return .Usage}
	if kind == .Build {
		// Rebuild, sync and status cover the full binding: no query and no narrowing.
		if len(words) > 0 || seen.scope || seen.topic || req.topicless || seen.library || seen.notebook || seen.mode || seen.limit || len(p.classes) > 0 {
			return .Usage
		}
		want_board := scope_needs_board(req.scope)
		want_notes := scope_needs_notes(req.scope)
		have_board := seen.board || seen.board_topic
		have_notes := seen.knowledge || seen.note_scope
		if want_board != have_board || want_notes != have_notes {return .Usage}
		if want_board {
			if !(seen.board && seen.board_topic) {return .Usage}
			p.bindings.board = Board_Binding{dir = board_dir, topic = board_topic_text}
		}
		if want_notes {
			if !(seen.knowledge && seen.note_scope) {return .Usage}
			p.bindings.notes = Note_Binding{dir = know_dir, library = lib, notebook = book, topic = note_topic}
		}
		if !have_board && !have_notes {return .Usage}
		return .None
	}
	// Query: size before allocation, then trim and reject blank.
	total := 0
	for w, k in words {
		total += len(w)
		if k > 0 {total += 1}
		if total > MAX_QUERY_BYTES {return .Usage}
	}
	if total == 0 {return .Usage}
	joined := strings.join(words[:], " ", p.allocator)
	defer delete(joined, p.allocator)
	if !utf8.valid_string(joined) {return .Usage}
	trimmed := strings.trim_space(joined)
	if len(trimmed) == 0 {return .Usage}
	for k in 0 ..< len(trimmed) {
		if trimmed[k] == 0 {return .Usage}
	}
	q, qok := own(p, trimmed)
	if !qok {return .Allocation}
	req.query = q
	if len(p.classes) > 0 {req.classes = p.classes[:]}

	// Exactly one binding per requested source, none for an unrequested one.
	want_board := scope_needs_board(req.scope)
	want_notes := scope_needs_notes(req.scope)
	have_board := seen.board || seen.board_topic
	have_notes := seen.knowledge || seen.note_scope
	if want_board != have_board || want_notes != have_notes {return .Usage}
	if want_board {
		if !(seen.board && seen.board_topic) {return .Usage}
		p.bindings.board = Board_Binding{dir = board_dir, topic = board_topic_text}
	}
	if want_notes {
		if !(seen.knowledge && seen.note_scope) {return .Usage}
		p.bindings.notes = Note_Binding{dir = know_dir, library = lib, notebook = book, topic = note_topic}
	}
	// Note filters narrow notes only.
	if !want_notes && (seen.library || seen.notebook || len(p.classes) > 0) {return .Usage}
	return .None
}
