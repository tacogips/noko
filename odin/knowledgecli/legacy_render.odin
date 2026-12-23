package knowledgecli

// Stable output shapes of the ordinary forms: compact JSON with sorted keys and
// plain text. Bodies are the stored (already redacted) bytes.

import kn "../knowledge"

@(private)
put_json_string :: proc(o: ^Out, s: string) {
	put_byte(o, '"')
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 0x20 && c != '"' && c != '\\' {continue}
		put(o, s[start:i])
		start = i + 1
		switch c {
		case '"': put(o, `\"`)
		case '\\': put(o, `\\`)
		case '\n': put(o, `\n`)
		case '\r': put(o, `\r`)
		case '\t': put(o, `\t`)
		case '\b': put(o, `\b`)
		case '\f': put(o, `\f`)
		case:
			put(o, `\u`)
			put_hex(o, u32(c), 4)
		}
	}
	put(o, s[start:])
	put_byte(o, '"')
}

@(private)
TAG_JSON_NAMES := [kn.Tag_Class]string {
	.Topic    = "Topic",
	.Category = "Category",
	.Decision = "Decision",
	.Person   = "Person",
	.Event    = "Event",
	.Custom   = "Custom",
}

@(private)
put_tag_json :: proc(o: ^Out, t: kn.Tag) {
	put_byte(o, '[')
	if t.class == .Custom {
		put(o, `{"Custom":`)
		put_json_string(o, t.custom)
		put_byte(o, '}')
	} else {
		put_json_string(o, TAG_JSON_NAMES[t.class])
	}
	put_byte(o, ',')
	put_json_string(o, t.value)
	put_byte(o, ']')
}

// One note object, keys in byte order.
put_note_json :: proc(o: ^Out, m: ^kn.Summary, body: string) {
	put(o, `{"body_markdown":`)
	put_json_string(o, body)
	put(o, `,"category":`)
	put_json_string(o, kn.category_name(m.category))
	put(o, `,"id":"`)
	put_u64(o, u64(m.id))
	put(o, `","library":`)
	put_json_string(o, m.library)
	put(o, `,"notebook":`)
	put_json_string(o, m.notebook)
	put(o, `,"provenance":`)
	put_json_string(o, kn.provenance_name(m.provenance))
	put(o, `,"read_only":`)
	put(o, m.read_only ? "true" : "false")
	put(o, `,"revision":`)
	put_u64(o, m.revision)
	put(o, `,"tags":[`)
	for t, i in m.tags {
		if i > 0 {put_byte(o, ',')}
		put_tag_json(o, t)
	}
	put(o, `],"title":`)
	put_json_string(o, m.title)
	put(o, `,"topic":`)
	if m.has_topic {
		put_json_string(o, m.topic)
	} else {
		put(o, "null")
	}
	put_byte(o, '}')
}

put_summary_line :: proc(o: ^Out, id: u64, title: string) {
	put_u64(o, id)
	put_byte(o, ' ')
	put(o, title)
	put_byte(o, '\n')
}
