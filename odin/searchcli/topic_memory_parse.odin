package searchcli

import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import tm "../topicmemory"
import tp "../topics"
import wb "../workboard"

@(private)
parse_topic_memory :: proc(argv: []string, action: Index_Action, a: mem.Allocator) -> (Parsed, Parse_Failure) {
	if action != .Query && action != .Rebuild {return {}, .Usage}
	p := Parsed{allocator = a, action = action, request = {limit = DEFAULT_LIMIT, mode = .Literal}}
	p.owned.allocator = a
	f := topic_memory_args(&p, argv)
	if f != .None {parsed_release(&p); return {}, f}
	return p, .None
}

@(private)
topic_memory_args :: proc(p: ^Parsed, argv: []string) -> Parse_Failure {
	if len(argv) < 9 || argv[2] != "--bot" || !tm.path_valid(argv[1]) {return .Usage}
	bot, ok := tm.parse_number(argv[3])
	if !ok || bot == 0 {return .Usage}
	b := &p.topic_memory
	b.bot = tp.MainBot_ID(bot)
	i := 4
	for i < len(argv) && argv[i] == "--grant" {
		if i+2 >= len(argv) || b.count == len(b.grants) {return .Usage}
		id, id_ok := wb.topic_make(argv[i+1])
		revision, rev_ok := tm.parse_number(argv[i+2])
		if !id_ok || !rev_ok || revision == 0 {return .Usage}
		for g in b.grants[:b.count] {
			if g.topic == id {return .Usage}
		}
		b.grants[b.count] = {id, tp.Revision(revision)}
		b.count += 1
		i += 3
	}
	if b.count == 0 || i+1 >= len(argv) || argv[i] != "--index" || !tm.path_valid(argv[i+1]) {return .Usage}
	slice.sort_by(b.grants[:b.count], proc(a, b: tm.Grant_Request) -> bool {
		x, y := a.topic, b.topic
		return wb.topic_string(&x) < wb.topic_string(&y)
	})
	source_path, index_path := argv[1], argv[i+1]
	i += 2
	seen_limit, seen_output, literal := false, false, false
	words: [MAX_QUERY_BYTES]u8
	n := 0
	word_count := 0
	for i < len(argv) {
		word := argv[i]
		i += 1
		if !literal && strings.has_prefix(word, "-") {
			switch word {
			case "--":
				if p.action != .Query {return .Usage}
				literal = true
			case "--output":
				if seen_output || i == len(argv) {return .Usage}
				seen_output = true
				switch argv[i] {
				case "text": p.request.output = .Text
				case "json": p.request.output = .Json
				case: return .Usage
				}
				i += 1
			case "--limit":
				if seen_limit || p.action != .Query || i == len(argv) {return .Usage}
				seen_limit = true
				limit, valid := parse_limit(argv[i])
				if !valid {return .Usage}
				p.request.limit = limit
				i += 1
			case: return .Usage
			}
			continue
		}
		if p.action != .Query {return .Usage}
		if word_count > 0 {
			if n == len(words) {return .Usage}
			words[n] = ' '
			n += 1
		}
		if len(word) > len(words)-n {return .Usage}
		n += copy(words[n:], word)
		word_count += 1
	}
	if p.action == .Query {
		q := strings.trim_space(string(words[:n]))
		if q == "" || !utf8.valid_string(q) || strings.contains(q, "\x00") {return .Usage}
		p.request.query, ok = own(p, q)
		if !ok {return .Allocation}
	}
	b.dir, ok = own(p, source_path)
	if !ok {return .Allocation}
	p.index_dir, ok = own(p, index_path)
	return .None if ok else .Allocation
}
