// Separate public consumer of the real note store and search generation used by
// tests/knowledge_operations/cli_check.py. Synthetic fixtures only.
//
//   inspect seed STORE_DIR ID (knowledge|chat-log) LIBRARY NOTEBOOK TOPIC MARKDOWN
//       adds trusted (protected) material, which no operator command can do.
//   inspect report STORE_DIR INDEX_DIR [QUERY...]
//       reopens both through their public APIs and prints one fact per line.
package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:sys/posix"
import kn "../../../odin/knowledge"
import store "../../../odin/knowledge/store"
import engine "../../../odin/searchindex/engine"
import hako "../../../vendor/hako/search"

// Larger than any fixture corpus, so a hit set is never truncated.
ALL_HITS :: 1000
KEY_FORMAT :: "note:%020d"

die :: proc(what: string) -> ! {
	fmt.eprintln("inspect:", what)
	os.exit(1)
}

open_dir :: proc(path: string) -> i32 {
	fd := i32(posix.open(fmt.ctprintf("%s", path), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {die("cannot open directory")}
	return fd
}

seed :: proc(args: []string) {
	if len(args) != 7 {die("seed needs seven operands")}
	st, why := store.open(open_dir(args[0]), context.allocator)
	if why != .None {die("cannot open store")}
	defer store.close(st)
	state, loaded := store.snapshot(st)
	if loaded != .None {die("cannot read store")}
	defer kn.state_release(&state)
	id, parsed := strconv.parse_u64(args[1])
	category, known := kn.category_parse(args[2])
	if !parsed || !known {die("bad seed operand")}
	ingest := kn.Ingest{id = kn.Note_ID(id), library = args[3], notebook = args[4], topic = args[5], category = category, markdown = args[6]}
	res := store.ingest(st, state.version, kn.System_Grant{trusted = true}, ingest)
	if res.reason != .None {die(fmt.tprintf("seed refused %v", res.reason))}
	fmt.println("seeded", id)
}

hit_keys :: proc(reader: ^engine.Reader, mode: engine.Mode, text: string) {
	index, f := engine.reader_index(reader, mode)
	if f != .None {die("cannot open index file")}
	query := text
	if mode == .Literal {
		encoded, ok := engine.encode_literal_limit(text, kn.MAX_MARKDOWN, context.allocator)
		if !ok {die("cannot encode query")}
		query = encoded
	}
	hits, err := hako.query(index, hako.Query{scope = engine.SCOPE, kind = .Document, text = query, relaxed = false, limit = ALL_HITS})
	if err != .None {die("query failed")}
	defer hako.free_hits(hits)
	keys := make([dynamic]string)
	defer delete(keys)
	for h in hits {append(&keys, h.record.key.id)}
	slice.sort(keys[:])
	fmt.printf("hits %v %s", mode, text)
	for k in keys {fmt.printf(" %s", k)}
	fmt.println()
}

report :: proc(args: []string) {
	if len(args) < 2 {die("report needs a store and an index")}
	st, why := store.open(open_dir(args[0]), context.allocator)
	if why != .None {die("cannot open store")}
	defer store.close(st)
	state, loaded := store.snapshot(st)
	if loaded != .None {die("cannot read store")}
	defer kn.state_release(&state)
	fmt.println("store_version", state.version)
	for &n in state.notes {fmt.println("note", u64(n.id), n.revision, n.title)}
	for e in state.edges {fmt.println("edge", u64(e.src), u64(e.dst))}
	for b in state.bindings {fmt.println("binding", u64(b.note), b.length, b.media)}

	index_fd := open_dir(args[1])
	defer posix.close(posix.FD(index_fd))
	reader, f := engine.open_reader(engine.Dir{index_fd, args[1]})
	if f == .Missing {
		fmt.println("index missing")
		return
	}
	if f != .None {die(fmt.tprintf("index refused %v", f))}
	defer engine.reader_close(reader)
	info := engine.reader_info(reader)
	fmt.println("generation", info.generation)
	fmt.println("index_version", info.vector.version[1])
	fmt.println("index_docs", info.docs)
	for &n in state.notes {
		key := fmt.tprintf(KEY_FORMAT, u64(n.id))
		fp, found := engine.reader_lookup(reader, key)
		current := found && fp == engine.fingerprint(n.title, n.markdown)
		fmt.println("fingerprint", key, current ? "current" : "stale")
		for mode in engine.Mode {
			index, mf := engine.reader_index(reader, mode)
			if mf != .None {die("cannot open index file")}
			rec, held, gerr := hako.get(index, hako.Key{scope = engine.SCOPE, kind = .Document, id = key})
			if gerr != .None {die("get failed")}
			if held {hako.free_record(&rec)}
			fmt.println("held", mode, key, held)
		}
	}
	for text in args[2:] {
		for mode in engine.Mode {hit_keys(reader, mode, text)}
	}
	if engine.reader_verify(reader) != .None {die("index changed while pinned")}
}

main :: proc() {
	if len(os.args) < 2 {die("usage")}
	switch os.args[1] {
	case "seed": seed(os.args[2:])
	case "report": report(os.args[2:])
	case: die("usage")
	}
}
