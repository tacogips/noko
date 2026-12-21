package topiccli

import tp "../topics"
import wb "../workboard"

// Bounded output buffer owned by the caller. A write past the end sets over
// and drops the bytes, so a rendering can never overrun and never looks whole.
Out :: struct {
	data: []u8,
	n:    int,
	over: bool,
}

// Largest rendering: 32 views, each with a title that escapes to six bytes
// per control byte, plus fixed fields. Sized with headroom.
OUT_CAP :: 96 * 1024

out_bytes :: proc(o: ^Out) -> []u8 {
	return o.data[:o.n]
}

@(private)
out_str :: proc(o: ^Out, s: string) {
	if o.over || o.n + len(s) > len(o.data) {
		o.over = true
		return
	}
	o.n += copy(o.data[o.n:], s)
}

@(private)
out_u64 :: proc(o: ^Out, v: u64) {
	tmp: [20]u8
	i := len(tmp)
	x := v
	for {
		i -= 1
		tmp[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	out_str(o, string(tmp[i:]))
}

// Escape a string for JSON and for the text form: quotes, backslash, every
// control byte and DEL. Valid UTF-8 is kept verbatim.
@(private)
out_escaped :: proc(o: ^Out, s: string) {
	hex := "0123456789abcdef"
	for c in transmute([]u8)s {
		switch c {
		case '"': out_str(o, `\"`)
		case '\\': out_str(o, `\\`)
		case '\n': out_str(o, `\n`)
		case '\r': out_str(o, `\r`)
		case '\t': out_str(o, `\t`)
		case:
			if c < 0x20 || c == 0x7f {
				out_str(o, `\u00`)
				out_str(o, hex[c >> 4:][:1])
				out_str(o, hex[c & 15:][:1])
			} else {
				one := [1]u8{c}
				out_str(o, string(one[:]))
			}
		}
	}
}

LIFE_NAMES := [tp.Lifecycle]string {
	.Active   = "active",
	.Paused   = "paused",
	.Snoozed  = "snoozed",
	.Settled  = "settled",
	.Archived = "archived",
}

KIND_NAMES := [tp.Event_Kind]string {
	.Created   = "created",
	.Renamed   = "renamed",
	.Reordered = "reordered",
	.Pinned    = "pinned",
	.Unpinned  = "unpinned",
	.Paused    = "paused",
	.Resumed   = "resumed",
	.Snoozed   = "snoozed",
	.Settled   = "settled",
	.Archived  = "archived",
	.Admitted  = "admitted",
}

@(private)
render_view_json :: proc(o: ^Out, bot: tp.MainBot_ID, v: ^tp.View) {
	out_str(o, `{"bot":`)
	out_u64(o, u64(bot))
	out_str(o, `,"id":"`)
	out_escaped(o, wb.topic_string(&v.id))
	out_str(o, `","title":"`)
	out_escaped(o, tp.view_title(v))
	out_str(o, `","lifecycle":"`)
	out_str(o, LIFE_NAMES[v.life])
	out_str(o, `","pinned":`)
	out_str(o, "true" if v.pinned else "false")
	out_str(o, `,"index":`)
	out_u64(o, u64(v.index))
	out_str(o, `,"revision":`)
	out_u64(o, u64(v.revision))
	out_str(o, `,"deadline":`)
	out_u64(o, u64(v.deadline))
	out_str(o, "}")
}

@(private)
render_view_text :: proc(o: ^Out, bot: tp.MainBot_ID, v: ^tp.View) {
	out_str(o, "bot=")
	out_u64(o, u64(bot))
	out_str(o, "\tid=")
	out_escaped(o, wb.topic_string(&v.id))
	out_str(o, "\tlifecycle=")
	out_str(o, LIFE_NAMES[v.life])
	out_str(o, "\tpinned=")
	out_str(o, "true" if v.pinned else "false")
	out_str(o, "\tindex=")
	out_u64(o, u64(v.index))
	out_str(o, "\trevision=")
	out_u64(o, u64(v.revision))
	out_str(o, "\tdeadline=")
	out_u64(o, u64(v.deadline))
	out_str(o, "\ttitle=")
	out_escaped(o, tp.view_title(v))
	out_str(o, "\n")
}

@(private)
render_list :: proc(o: ^Out, bot: tp.MainBot_ID, views: ^[tp.MAX_TOPICS]tp.View, n: int, json: bool) {
	if json {
		out_str(o, `{"topics":[`)
		for i in 0 ..< n {
			if i > 0 {out_str(o, ",")}
			render_view_json(o, bot, &views[i])
		}
		out_str(o, "]}\n")
		return
	}
	for i in 0 ..< n {
		render_view_text(o, bot, &views[i])
	}
}

@(private)
render_show :: proc(o: ^Out, bot: tp.MainBot_ID, v: ^tp.View, json: bool) {
	if json {
		render_view_json(o, bot, v)
		out_str(o, "\n")
	} else {
		render_view_text(o, bot, v)
	}
}

// A successful write always answers with the new view and the order version.
@(private)
render_write :: proc(o: ^Out, bot: tp.MainBot_ID, v: ^tp.View, order: tp.Order_Version) {
	out_str(o, `{"topic":`)
	render_view_json(o, bot, v)
	out_str(o, `,"order":`)
	out_u64(o, u64(order))
	out_str(o, "}\n")
}

@(private)
out_cursor :: proc(o: ^Out, c: tp.Cursor) {
	local := c
	out_u64(o, u64(c.bot))
	out_str(o, "/")
	out_str(o, wb.topic_string(&local.topic))
	out_str(o, "/")
	out_u64(o, u64(c.after))
}

// The selected page only, in increasing sequence, then the scoped cursor of
// the last delivered event. An empty page repeats the cursor it was given.
@(private)
render_page :: proc(o: ^Out, req: ^Request, p: ^tp.Page) {
	next := tp.Cursor{bot = req.cursor.bot, topic = req.cursor.topic, after = p.cursor}
	if req.json {
		out_str(o, `{"topic":"`)
		out_escaped(o, wb.topic_string(&req.topic))
		out_str(o, `","events":[`)
	}
	for i in 0 ..< int(p.n) {
		e := p.events[i]
		if req.json {
			if i > 0 {out_str(o, ",")}
			out_str(o, `{"kind":"`)
			out_str(o, KIND_NAMES[e.kind])
			out_str(o, `","sequence":`)
			out_u64(o, u64(e.seq))
			out_str(o, `,"revision":`)
			out_u64(o, u64(e.revision))
			out_str(o, `,"arg":`)
			out_u64(o, e.arg)
			out_str(o, "}")
		} else {
			out_str(o, KIND_NAMES[e.kind])
			out_str(o, "\t")
			out_u64(o, u64(e.seq))
			out_str(o, "\t")
			out_u64(o, u64(e.revision))
			out_str(o, "\t")
			out_u64(o, e.arg)
			out_str(o, "\n")
		}
	}
	if req.json {
		out_str(o, `],"cursor":"`)
		out_cursor(o, next)
		out_str(o, `"}`)
		out_str(o, "\n")
	} else {
		out_str(o, "cursor ")
		out_cursor(o, next)
		out_str(o, "\n")
	}
}
