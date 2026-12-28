package topiccli

import tp "../topics"
import th "../taskhandover"
import wb "../workboard"

// Bounded output buffer owned by the caller. A write past the end sets over
// and drops the bytes, so a rendering can never overrun and never looks whole.
Out :: struct {
	data: []u8,
	n:    int,
	over: bool,
}

// Largest rendering: every view with a title that escapes to six bytes per
// control byte, three full lists (quotes and comma per entry) and fixed fields.
VIEW_FIXED_MAX :: 512
VIEW_MAX :: VIEW_FIXED_MAX + 6 * tp.MAX_TITLE + 6 * tp.MAX_ROOT + 3 * tp.MAX_ENTRIES * (tp.MAX_ENTRY + 3)
OUT_CAP :: 64 + tp.MAX_TOPICS * VIEW_MAX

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
	.Policy_Set = "policy_set",
	.Permission_Requested = "permission_requested",
	.Permission_Resolved = "permission_resolved",
}

// Entries are restricted to bytes that never need escaping.
@(private)
out_list :: proc(o: ^Out, l: ^$L) {
	out_str(o, "[")
	for i in 0 ..< int(l.n) {
		if i > 0 {out_str(o, ",")}
		out_str(o, `"`)
		out_str(o, tp.entry_string(&l.items[i]))
		out_str(o, `"`)
	}
	out_str(o, "]")
}

@(private)
out_nodes :: proc(o: ^Out, p: ^tp.Policy) {
	if p.restrict_nodes {out_list(o, &p.nodes)} else {out_str(o, "null")}
}

MODE_NAMES := [tp.Sync_Mode]string {
	.None                = "",
	.Git_Bundle_Delta    = "GitBundleDelta",
	.Pre_Synced_Checkout = "PreSyncedCheckout",
}

// The historical serialized form of a topic kind. A legacy local row is null.
@(private)
out_kind :: proc(o: ^Out, r: ^tp.Repository) {
	switch r.kind {
	case .Local: out_str(o, "null")
	case .General: out_str(o, `"General"`)
	case .Project:
		out_str(o, `{"Project":{"root_path":`)
		if r.root.n == 0 {
			out_str(o, "null")
		} else {
			out_quoted(o, tp.root_string(&r.root))
		}
		out_str(o, "}}")
	case .Git_Repo:
		out_str(o, `{"GitRepo":{"root_path":`)
		out_quoted(o, tp.root_string(&r.root))
		out_str(o, `,"default_remote":null,"sync_mode":"`)
		out_str(o, MODE_NAMES[r.mode])
		out_str(o, `"}}`)
	}
}

@(private)
out_quoted :: proc(o: ^Out, s: string) {
	out_str(o, `"`)
	out_escaped(o, s)
	out_str(o, `"`)
}

// The three delegation settings, shared by every JSON form.
@(private)
out_settings_json :: proc(o: ^Out, p: ^tp.Policy) {
	out_str(o, `,"delegatable_tags":`)
	out_list(o, &p.tags)
	out_str(o, `,"allow_delegate_nodes":`)
	out_nodes(o, p)
	out_str(o, `,"preferred_workflows":`)
	out_list(o, &p.workflows)
}

@(private)
render_local_view :: proc(o: ^Out, v: ^tp.View) {
	out_str(o, `{"id":`)
	out_quoted(o, wb.topic_string(&v.id))
	out_str(o, `,"kind":`)
	out_kind(o, &v.repository)
	out_settings_json(o, &v.policy)
	out_str(o, "}")
}

@(private)
render_local_created :: proc(o: ^Out, v: ^tp.View) {
	out_str(o, wb.topic_string(&v.id))
	out_str(o, "\n")
}

@(private)
render_local_show :: proc(o: ^Out, v: ^tp.View) {
	render_local_view(o, v)
	out_str(o, "\n")
}

@(private)
render_local_list :: proc(o: ^Out, views: ^[tp.MAX_TOPICS]tp.View, n: int, json: bool) {
	if json {
		out_str(o, `{"topics":[`)
		for i in 0 ..< n {
			if i > 0 {out_str(o, ",")}
			render_local_view(o, &views[i])
		}
		out_str(o, "]}\n")
		return
	}
	for i in 0 ..< n {
		render_local_created(o, &views[i])
	}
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
	out_settings_json(o, &v.policy)
	// Only typed rows add a kind, so earlier views are unchanged.
	if v.repository.kind != .Local {
		out_str(o, `,"kind":`)
		out_kind(o, &v.repository)
	}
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
	out_str(o, "\tdelegatable_tags=")
	out_list(o, &v.policy.tags)
	out_str(o, "\tallow_delegate_nodes=")
	out_nodes(o, &v.policy)
	out_str(o, "\tpreferred_workflows=")
	out_list(o, &v.policy.workflows)
	if v.repository.kind != .Local {
		out_str(o, "\tkind=")
		out_kind(o, &v.repository)
	}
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
			if e.kind == .Permission_Requested || e.kind == .Permission_Resolved {
				out_str(o, `,"permission":`)
				render_permission(o, &p.permissions[i], e.kind)
			}
			out_str(o, "}")
		} else {
			out_str(o, KIND_NAMES[e.kind])
			out_str(o, "\t")
			out_u64(o, u64(e.seq))
			out_str(o, "\t")
			out_u64(o, u64(e.revision))
			out_str(o, "\t")
			out_u64(o, e.arg)
			if e.kind == .Permission_Requested || e.kind == .Permission_Resolved {
				out_str(o, "\t")
				render_permission(o, &p.permissions[i], e.kind)
			}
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

@(private)
render_permission :: proc(o: ^Out, p: ^tp.Permission_Detail, kind: tp.Event_Kind) {
	out_str(o, `{"task":`)
	out_quoted(o, string(p.task[:p.task_n]))
	out_str(o, `,"generation":`)
	out_u64(o, p.generation)
	out_str(o, `,"run_id":`)
	out_u64(o, p.run_id)
	out_str(o, `,"question_id":`)
	out_quoted(o, string(p.question[:]))
	out_str(o, `,"park_revision":`)
	out_u64(o, p.park)
	out_str(o, `,"digest":`)
	out_quoted(o, string(p.digest[:]))
	out_str(o, `,"policy_revision":`)
	out_u64(o, u64(p.policy_revision))
	if kind == .Permission_Requested {
		out_str(o, `,"prompt":`)
		out_quoted(o, th.QUESTION_PUBLISH)
		out_str(o, `,"options":[true,false]`)
	} else {
		out_str(o, `,"answer_revision":`)
		out_u64(o, p.answer.revision)
		out_str(o, `,"answer":`)
		out_str(o, "true" if p.answer.value else "false")
	}
	out_str(o, "}")
}
