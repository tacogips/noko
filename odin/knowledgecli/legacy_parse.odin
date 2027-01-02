package knowledgecli

// Grammar of the ordinary `noko knowledge` forms, which use the private owner
// root instead of an explicit store. Pure and total: no effect, no allocation.
// Every string borrows argv. A token only the explicit grammar knows commits
// the whole command line to that grammar.

import kn "../knowledge"
import "core:strings"
import "core:unicode/utf8"

Legacy_Verb :: enum u8 {
	Add,
	Show,
	List,
	Search,
	Link,
	Attach,
	Update,
}

@(rodata)
LEGACY_VERB_NAMES := [Legacy_Verb]string {
	.Add    = "add",
	.Show   = "show",
	.List   = "list",
	.Search = "search",
	.Link   = "link",
	.Attach = "attach",
	.Update = "update",
}

@(private)
EXPLICIT_ONLY :: Flags{.Store, .Topicless, .Actor, .Version, .Revision, .Confirm, .Raw_Stdout, .After, .Title, .Digest, .Peer_Revision, .Clear_Tags, .Source, .Generation}

DEFAULT_MEDIA :: "application/octet-stream"
TOPIC_PREFIX :: "topic:"
DEFAULT_SEARCH_LIMIT :: 20
MIN_SEARCH_LIMIT :: 1
MAX_SEARCH_LIMIT :: 50

Legacy_Request :: struct {
	verb:       Legacy_Verb,
	seen:       Flags,
	operands:   [2]string,
	library:    string,
	notebook:   string,
	topic:      Maybe(string), // without the topic: prefix
	category:   Maybe(kn.Category),
	class:      Maybe(string),
	limit:      int,
	revision:   u64,
	media_type: string,
	file:       string,
	output:     Output,
	tags:       [kn.MAX_TAGS]kn.Tag,
	tag_count:  int,
}

@(private)
legacy_verb_of :: proc(name: string) -> (Legacy_Verb, bool) {
	for text, v in LEGACY_VERB_NAMES {
		if text == name {return v, true}
	}
	return .Add, false
}

legacy_routed :: proc(argv: []string) -> bool {
	if len(argv) == 0 || len(argv) > MAX_KNOWLEDGE_ARGS {return false}
	if _, ok := legacy_verb_of(argv[0]); !ok {return false}
	for token in argv[1:] {
		if flag, known := lookup_flag(token); known && flag in EXPLICIT_ONLY {return false}
	}
	return true
}

@(private)
legacy_flags :: proc(v: Legacy_Verb) -> Flags {
	switch v {
	case .Add: return {.Library, .Notebook, .File, .Stdin, .Topic, .Tag}
	case .Show: return {.Output}
	case .List: return {.Library, .Notebook, .Topic, .Category, .Output}
	case .Search: return {.Topic, .Class, .Limit, .Output}
	case .Link: return {}
	case .Attach: return {.File, .Media_Type}
	case .Update: return {.File, .Stdin, .Expected_Revision}
	}
	return {}
}

@(private)
legacy_operands :: proc(v: Legacy_Verb) -> int {
	switch v {
	case .Add, .List: return 0
	case .Show, .Search, .Attach, .Update: return 1
	case .Link: return 2
	}
	return 0
}

// Unsigned decimal digits, leading zeros allowed, overflow refused.
@(private)
parse_unsigned :: proc(text: string) -> (v: u64, ok: bool) {
	if len(text) == 0 {return 0, false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
bare_topic :: proc(value: string) -> (string, bool) {
	rest := strings.trim_prefix(value, TOPIC_PREFIX)
	ok := kn.name_valid(rest) && len(rest) <= kn.MAX_TOPIC - len(TOPIC_PREFIX) && !kn.chat_alias(rest)
	return rest, ok
}

@(private)
legacy_value :: proc(req: ^Legacy_Request, flag: Flag, value: string) -> Usage {
	ok := true
	#partial switch flag {
	case .Library:
		ok = kn.name_valid(value)
		req.library = value
	case .Notebook:
		ok = kn.name_valid(value)
		req.notebook = value
	case .Topic:
		rest: string
		rest, ok = bare_topic(value)
		req.topic = rest
	case .Category:
		category: kn.Category
		category, ok = kn.category_parse(value)
		req.category = category
	case .Class:
		ok = len(value) > 0
		req.class = value
	case .Limit:
		n: u64
		n, ok = parse_unsigned(value)
		req.limit = int(clamp(n, MIN_SEARCH_LIMIT, MAX_SEARCH_LIMIT))
	case .Expected_Revision:
		req.revision, ok = parse_unsigned(value)
	case .Media_Type:
		ok = kn.media_valid(value)
		req.media_type = value
	case .File:
		ok = len(value) > 0 && len(value) <= MAX_PATH
		req.file = value
	case .Output:
		switch value {
		case "text": req.output = .Text
		case "json": req.output = .Json
		case: ok = false
		}
	case .Tag:
		if req.tag_count >= kn.MAX_TAGS {return .Oversized}
		tag: kn.Tag
		tag, ok = parse_tag(value)
		if ok {
			req.tags[req.tag_count] = tag
			req.tag_count += 1
		}
	case:
		return .Inapplicable_Option
	}
	return .None if ok else .Bad_Value
}

parse_legacy :: proc(argv: []string) -> (req: Legacy_Request, why: Usage) {
	if len(argv) == 0 {return {}, .Missing_Verb}
	for a in argv {
		if len(a) > MAX_ARG {return {}, .Oversized}
		if !utf8.valid_string(a) {return {}, .Bad_Utf8}
	}
	verb, known_verb := legacy_verb_of(argv[0])
	if !known_verb {return {}, .Unknown_Verb}
	req.verb = verb
	req.limit = DEFAULT_SEARCH_LIMIT
	req.media_type = DEFAULT_MEDIA
	count := 0
	need := legacy_operands(verb)
	cur := Cursor{argv, 1}
	for cur.at < len(argv) {
		token, _ := take(&cur)
		if !strings.has_prefix(token, "-") {
			if count >= need {return {}, .Extra_Operand}
			req.operands[count] = token
			count += 1
			continue
		}
		flag, known := lookup_flag(token)
		if !known {return {}, .Unknown_Option}
		if flag not_in legacy_flags(verb) {return {}, .Inapplicable_Option}
		if flag in req.seen && flag != .Tag {return {}, .Duplicate_Option}
		req.seen += {flag}
		if flag == .Stdin {continue}
		value, ok := take(&cur)
		if !ok || strings.has_prefix(value, "-") {return {}, .Bad_Value}
		if r := legacy_value(&req, flag, value); r != .None {return {}, r}
	}
	if count < need {return {}, .Missing_Operand}
	bodies := int(.File in req.seen) + int(.Stdin in req.seen)
	switch verb {
	case .Add:
		if .Library not_in req.seen || .Notebook not_in req.seen {return {}, .Missing_Option}
		if bodies == 0 {return {}, .Missing_Option}
	case .Update:
		if .Expected_Revision not_in req.seen || bodies == 0 {return {}, .Missing_Option}
	case .Attach:
		if bodies == 0 {return {}, .Missing_Option}
	case .Show, .List, .Search, .Link:
	}
	if bodies > 1 {return {}, .Conflicting_Option}
	return req, .None
}
