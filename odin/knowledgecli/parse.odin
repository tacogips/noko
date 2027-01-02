package knowledgecli

import kn "../knowledge"
import "core:strings"
import "core:unicode/utf8"

@(private)
COMMON :: Flags{.Store, .Library, .Notebook, .Topic, .Topicless}
@(private)
WRITE :: Flags{.Actor, .Version, .Revision, .Confirm}

@(private)
allowed_flags :: proc(v: Verb) -> Flags {
	switch v {
	case .List: return COMMON + {.Source, .Generation, .Output, .After, .Limit, .Category}
	case .Find: return COMMON + {.Source, .Generation, .Output, .Title}
	case .Show, .Related: return COMMON + {.Output}
	case .Export: return COMMON + {.Revision, .Raw_Stdout}
	case .Read_Attachment: return COMMON + {.Revision, .Digest, .Raw_Stdout}
	case .Create: return COMMON + WRITE + {.Output, .Tag, .File, .Stdin}
	case .Edit: return COMMON + WRITE + {.Output, .Tag, .Clear_Tags, .File, .Stdin}
	case .Attach: return COMMON + WRITE + {.Output, .Media_Type, .File, .Stdin}
	case .Link: return COMMON + WRITE + {.Output, .Peer_Revision}
	case .Delete: return COMMON + WRITE + {.Output}
	}
	return {}
}

@(private)
required_flags :: proc(v: Verb) -> Flags {
	base := Flags{.Store, .Library, .Notebook}
	switch v {
	case .List, .Show, .Related: return base
	case .Find: return base + {.Title}
	case .Export: return base + {.Revision, .Raw_Stdout}
	case .Read_Attachment: return base + {.Revision, .Digest, .Raw_Stdout}
	case .Create, .Edit, .Delete: return base + WRITE
	case .Attach: return base + WRITE + {.Media_Type}
	case .Link: return base + WRITE + {.Peer_Revision}
	}
	return base
}

// Canonical unsigned decimal: "0" or a nonzero first digit, no sign, no
// separator, no overflow.
parse_u64 :: proc(text: string) -> (v: u64, ok: bool) {
	if len(text) == 0 || len(text) > 20 {return 0, false}
	if text[0] == '0' && len(text) > 1 {return 0, false}
	for c in transmute([]u8)text {
		if c < '0' || c > '9' {return 0, false}
		d := u64(c - '0')
		if v > (max(u64) - d) / 10 {return 0, false}
		v = v * 10 + d
	}
	return v, true
}

@(private)
parse_id :: proc(text: string) -> (id: u64, ok: bool) {
	id, ok = parse_u64(text)
	return id, ok && id != 0
}

@(private)
lookup_flag :: proc(token: string) -> (f: Flag, ok: bool) {
	for name, flag in FLAG_NAMES {
		if name == token {return flag, true}
	}
	return {}, false
}

@(private)
tag_class_of :: proc(name: string) -> (kn.Tag_Class, bool) {
	for fixed, class in TAG_CLASS_NAMES {
		if class != .Custom && fixed == name {return class, true}
	}
	return .Custom, false
}

// class:value. A class that is not one of the fixed names is a custom class.
@(private)
parse_tag :: proc(text: string) -> (t: kn.Tag, ok: bool) {
	at := strings.index_byte(text, ':')
	if at <= 0 {return {}, false}
	name, value := text[:at], text[at + 1:]
	class, fixed := tag_class_of(name)
	t = kn.Tag{class = class, value = value}
	if !fixed {t.custom = name}
	return t, kn.tag_check(t) == .None
}

@(private)
Cursor :: struct {
	argv: []string,
	at:   int,
}

@(private)
take :: proc(c: ^Cursor) -> (string, bool) {
	if c.at >= len(c.argv) {return "", false}
	s := c.argv[c.at]
	c.at += 1
	return s, true
}

@(private)
parse_confirm :: proc(c: ^Cursor) -> (cf: Confirm, ok: bool) {
	verb_text := take(c) or_return
	found := false
	for name, v in VERB_NAMES {
		if name == verb_text {
			cf.verb, found = v, true
		}
	}
	if !found {return {}, false}
	actor := take(c) or_return
	if actor != "user" {return {}, false}
	cf.id = parse_id(take(c) or_return) or_return
	cf.library = take(c) or_return
	cf.notebook = take(c) or_return
	marker := take(c) or_return
	switch marker {
	case "topicless":
	case "topic": cf.topic = take(c) or_return
	case: return {}, false
	}
	cf.version = parse_u64(take(c) or_return) or_return
	cf.revision = parse_u64(take(c) or_return) or_return
	if c.at < len(c.argv) && c.argv[c.at] == "PEER" {
		c.at += 1
		cf.has_peer = true
		cf.peer = parse_id(take(c) or_return) or_return
	}
	return cf, true
}

// Pure and total: no effect, no allocation. All strings borrow argv, which is
// the arguments after the word "knowledge".
parse :: proc(argv: []string) -> (req: Request, why: Usage) {
	if len(argv) == 0 {return {}, .Missing_Verb}
	if len(argv) > MAX_KNOWLEDGE_ARGS {return {}, .Oversized}
	for a in argv {
		if len(a) > MAX_ARG {return {}, .Oversized}
		if !utf8.valid_string(a) {return {}, .Bad_Utf8}
	}
	if len(argv) == 1 && (argv[0] == "--help" || argv[0] == "-h") {return {}, .Help}
	found := false
	for name, v in VERB_NAMES {
		if name == argv[0] {
			req.verb, found = v, true
		}
	}
	if !found {return {}, .Unknown_Verb}
	allowed := allowed_flags(req.verb)
	req.limit = DEFAULT_LIMIT
	operands: [2]string
	operand_count := 0
	cur := Cursor{argv[:min(len(argv), MAX_KNOWLEDGE_ARGS)], 1}
	for cur.at < len(cur.argv) {
		token, _ := take(&cur)
		if !strings.has_prefix(token, "--") {
			if operand_count >= 2 {return {}, .Extra_Operand}
			operands[operand_count] = token
			operand_count += 1
			continue
		}
		flag, known := lookup_flag(token)
		if !known {return {}, .Unknown_Option}
		if flag not_in allowed {return {}, .Inapplicable_Option}
		if flag in req.seen && flag != .Tag {return {}, .Duplicate_Option}
		req.seen += {flag}
		switch flag {
		case .Topicless, .Raw_Stdout, .Clear_Tags, .Stdin:
			#partial switch flag {
			case .Raw_Stdout: req.raw = true
			case .Clear_Tags: req.clear_tags = true
			case .Stdin: req.input = .Stdin
			}
		case .Confirm:
			cf, ok := parse_confirm(&cur)
			if !ok {return {}, .Bad_Consent}
			req.confirm = cf
		case .Store, .Library, .Notebook, .Topic, .Output, .After, .Limit, .Title, .Revision, .Digest, .Tag, .Media_Type, .File, .Peer_Revision, .Actor, .Version, .Category, .Class, .Expected_Revision, .Source, .Generation:
			value, ok := take(&cur)
			if !ok {return {}, .Bad_Value}
			if r := parse_valued(&req, flag, value); r != .None {return {}, r}
		}
	}
	return finish(&req, operands[:operand_count])
}

// Output format for rendering a usage error. Walks argv with the same flag
// syntax as parse (value tokens are consumed by their flag, never read as
// flags), and honours the first well-formed --output value, before or after
// the token that made parse fail. Total and allocation-free.
usage_output :: proc(argv: []string) -> Output {
	if len(argv) == 0 {return .Text}
	cur := Cursor{argv, 1}
	for cur.at < len(argv) {
		token, _ := take(&cur)
		if !strings.has_prefix(token, "--") {continue}
		flag, known := lookup_flag(token)
		if !known {continue}
		switch flag {
		case .Topicless, .Raw_Stdout, .Clear_Tags, .Stdin:
		case .Confirm:
			if _, ok := parse_confirm(&cur); !ok {return .Text}
		case .Output:
			value, ok := take(&cur)
			if !ok {return .Text}
			switch value {
			case "text": return .Text
			case "json": return .Json
			}
		case .Store, .Library, .Notebook, .Topic, .After, .Limit, .Title, .Revision, .Digest, .Tag, .Media_Type, .File, .Peer_Revision, .Actor, .Version, .Category, .Class, .Expected_Revision, .Source, .Generation:
			_, _ = take(&cur)
		}
	}
	return .Text
}

@(private)
parse_valued :: proc(req: ^Request, flag: Flag, value: string) -> Usage {
	ok := true
	#partial switch flag {
	case .Source:
		ok = source_name_valid(value)
		req.source = value
	case .Generation:
		req.generation, ok = parse_u64(value)
	case .Store:
		ok = strings.has_prefix(value, "/") && len(value) <= MAX_PATH && strings.index_byte(value, 0) < 0
		req.store = value
	case .File:
		ok = strings.has_prefix(value, "/") && len(value) <= MAX_PATH
		req.file = value
		req.input = .File
	case .Library:
		ok = kn.name_valid(value)
		req.library = value
	case .Notebook:
		ok = kn.name_valid(value)
		req.notebook = value
	case .Topic:
		ok = kn.topic_check(value) == .None
		req.topic = value
	case .Output:
		switch value {
		case "text": req.output = .Text
		case "json": req.output = .Json
		case: ok = false
		}
	case .After:
		id: u64
		id, ok = parse_id(value)
		req.after = kn.Note_ID(id)
	case .Limit:
		n: u64
		n, ok = parse_u64(value)
		ok = ok && n >= 1 && n <= MAX_LIMIT
		req.limit = int(n)
	case .Title:
		ok = len(value) <= MAX_TITLE_QUERY && len(kn.trim(value)) > 0
		req.title = value
	case .Revision:
		req.revision, ok = parse_u64(value)
	case .Peer_Revision:
		req.peer_revision, ok = parse_u64(value)
		ok = ok && req.peer_revision != 0
	case .Version:
		req.version, ok = parse_u64(value)
	case .Digest:
		req.digest, ok = kn.content_parse(value)
	case .Media_Type:
		ok = kn.media_valid(value)
		req.media_type = value
	case .Actor:
		ok = value == "user"
	case .Category:
		category: kn.Category
		category, ok = kn.category_parse(value)
		req.category = category
	case .Tag:
		if req.tag_count >= kn.MAX_TAGS {return .Oversized}
		t: kn.Tag
		t, ok = parse_tag(value)
		if ok {
			for i in 0 ..< req.tag_count {
				if kn.tag_equal(req.tags[i], t) {return .Duplicate_Option}
			}
			req.tags[req.tag_count] = t
			req.tag_count += 1
		}
	}
	if !ok {return .Bad_Value}
	return .None
}

@(private)
finish :: proc(req: ^Request, operands: []string) -> (Request, Usage) {
	need := 0
	if has_target(req.verb) || req.verb == .Create {need = 1}
	if req.verb == .Link {need = 2}
	if len(operands) < need {return {}, .Missing_Operand}
	if len(operands) > need {return {}, .Extra_Operand}
	if need >= 1 {
		id, ok := parse_id(operands[0])
		if !ok {return {}, .Bad_Value}
		req.id = kn.Note_ID(id)
	}
	if need == 2 {
		id, ok := parse_id(operands[1])
		if !ok {return {}, .Bad_Value}
		req.peer = kn.Note_ID(id)
		if req.peer == req.id {return {}, .Bad_Value}
	}
	selectors := Flags{.Source, .Generation}
	if req.seen & selectors != {} {
		if req.seen & (COMMON - {.Store}) != {} {return {}, .Conflicting_Option}
		need := (required_flags(req.verb) - {.Library, .Notebook}) + selectors
		if req.seen & need != need {return {}, .Missing_Option}
		if req.generation == 0 || strings.index_byte(req.title, 0) >= 0 {return {}, .Bad_Value}
		return req^, .None
	}
	if (req.seen & required_flags(req.verb)) != required_flags(req.verb) {return {}, .Missing_Option}
	if .Topic in req.seen && .Topicless in req.seen {return {}, .Conflicting_Option}
	if .Topic not_in req.seen && .Topicless not_in req.seen {return {}, .Missing_Option}
	if .File in req.seen && .Stdin in req.seen {return {}, .Conflicting_Option}
	if takes_input(req.verb) && req.input == .None {return {}, .Missing_Option}
	if .Tag in req.seen && .Clear_Tags in req.seen {return {}, .Conflicting_Option}
	if req.verb == .Create {
		if req.revision != 0 {return {}, .Bad_Value}
	} else if (is_write(req.verb) || req.verb == .Export || req.verb == .Read_Attachment) && req.revision == 0 {
		return {}, .Bad_Value
	}
	// The consent token is syntax-checked here and compared in admit.
	return req^, .None
}
