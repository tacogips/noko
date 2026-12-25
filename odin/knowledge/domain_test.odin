#+test
package knowledge

import "core:testing"

@(private = "file")
ALL :: Operations{.List, .Read, .Read_Content, .Create, .Edit, .Delete, .Attach, .Link}

@(private = "file")
grant_for :: proc(scopes: []Scope, actor := Actor.User) -> Grant {
	return Grant{actor = actor, ops = ALL, scopes = scopes}
}

@(private = "file")
create :: proc(s: ^State, g: Grant, id: Note_ID, md: string, topic: Maybe(string) = nil) -> Result {
	return apply(s, s.version, g, Create{id = id, library = "lib", notebook = "book", topic = topic, category = .Knowledge, markdown = md})
}

@(test)
title_and_redaction :: proc(t: ^testing.T) {
	testing.expect_value(t, derive_title("# Heading\nbody"), "Heading")
	testing.expect_value(t, derive_title("\n  first line  \nsecond"), "first line")
	testing.expect_value(t, derive_title("plain\n# later"), "later")
	testing.expect_value(t, derive_title(""), "")
	jp := "東京タワーの話を百回書くとても長い題名東京タワーの話を百回書くとても長い題名東京タワーの話を百回書くとても長い題名東京タワーの話を百回書くとても長い題名東京タワーの話を百回書くとても長い題名東京タワーの話を百回書くとても長い題名"
	title := derive_title(jp)
	testing.expect(t, len(title) <= MAX_TITLE && len(title)%3 == 0, "title cap keeps whole runes")
	out, why := markdown_prepare("key sk-abcdefgh12345 and sk-short and ask-abcdefgh12345", context.allocator)
	defer drop(out, context.allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, out, "key [REDACTED] and sk-short and ask-abcdefgh12345")
	_, bad := markdown_prepare("bad \xff byte", context.allocator)
	testing.expect_value(t, bad, Reason.Invalid_Text)
	_, nul := markdown_prepare("nul \x00 byte", context.allocator)
	testing.expect_value(t, nul, Reason.Invalid_Text)
}

@(test)
create_round_trip :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	md := []u8{'#', ' ', 'x', '\n'}
	r := apply(&s, 0, g, Create{id = 7, library = "lib", notebook = "book", category = .Knowledge, markdown = string(md)})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.version, u64(1))
	testing.expect_value(t, r.revision, u64(1))
	md[2] = 'Z' // the borrowed input is not retained
	d, why := detail(&s, g, 7, context.allocator)
	defer summary_release(&d, context.allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, d.title, "x")
	testing.expect(t, !d.has_topic, "topicless")
	testing.expect_value(t, d.provenance, Provenance.User)
	testing.expect_value(t, len(s.changes), 3) // library, notebook, note
	// Returned data is independent of the state.
	raw := transmute([]u8)d.title
	raw[0] = 'Q'
	d2, _ := detail(&s, g, 7, context.allocator)
	defer summary_release(&d2, context.allocator)
	testing.expect_value(t, d2.title, "x")
	text, trc := read_markdown(&s, g, 7, 1, context.allocator)
	defer drop(text, context.allocator)
	testing.expect_value(t, trc, Reason.None)
	testing.expect_value(t, text, "# x\n")
	_, stale := read_markdown(&s, g, 7, 2, context.allocator)
	testing.expect_value(t, stale, Reason.Stale_Revision)
	// Content needs its own permission.
	meta := Grant{actor = .User, ops = {.List, .Read}, scopes = g.scopes}
	_, denied := read_markdown(&s, meta, 7, 1, context.allocator)
	testing.expect_value(t, denied, Reason.Denied)
}

@(test)
stale_version_wins_and_changes_nothing :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	testing.expect_value(t, create(&s, g, 1, "# a").reason, Reason.None)
	r := apply(&s, 0, g, Create{id = 2, library = "lib", notebook = "book", category = .Knowledge, markdown = "# b"})
	testing.expect_value(t, r.reason, Reason.Stale_Version)
	testing.expect_value(t, r, Result{reason = .Stale_Version})
	testing.expect_value(t, s.version, u64(1))
	testing.expect_value(t, len(s.notes), 1)
}

@(test)
stale_revision_rejects :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	create(&s, g, 1, "# a")
	r := apply(&s, 1, g, Edit{id = 1, expected_revision = 5, markdown = "# changed"})
	testing.expect_value(t, r.reason, Reason.Stale_Revision)
	r = apply(&s, 1, g, Edit{id = 1, expected_revision = 1, markdown = "# changed"})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.revision, u64(2))
	testing.expect_value(t, s.notes[0].title, "changed")
	// Duplicates also need the exact revision.
	r = apply(&s, 2, g, Edit{id = 1, expected_revision = 1, markdown = "# changed"})
	testing.expect_value(t, r.reason, Reason.Stale_Revision)
	r = apply(&s, 2, g, Create{id = 1, library = "lib", notebook = "book", category = .Knowledge, markdown = "# again"})
	testing.expect_value(t, r.reason, Reason.Exists)
	r = apply(&s, 2, g, Create{id = 9, library = "lib", notebook = "book", category = .Knowledge, markdown = "# again", expected_revision = 1})
	testing.expect_value(t, r.reason, Reason.Stale_Revision)
}

@(test)
authorization_is_exact_and_hides_out_of_scope :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	topical := grant_for([]Scope{{library = "lib", notebook = "book", topic = "東京"}})
	plain := grant_for([]Scope{{library = "lib", notebook = "book"}})
	testing.expect_value(t, apply(&s, 0, Grant{}, Create{id = 1, library = "lib", notebook = "book", markdown = "x"}).reason, Reason.Denied)
	testing.expect_value(t, create(&s, plain, 1, "# plain").reason, Reason.None)
	testing.expect_value(t, create(&s, topical, 2, "# topical", "東京").reason, Reason.None)
	testing.expect_value(t, create(&s, plain, 3, "# wrong", "東京").reason, Reason.Denied)
	// Each grant sees exactly its own scope.
	p, why := list(&s, plain, Filter{}, 0, 10, context.allocator)
	defer page_release(&p, context.allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(p.rows), 1)
	testing.expect_value(t, p.rows[0].id, Note_ID(1))
	_, hidden := detail(&s, plain, 2, context.allocator)
	testing.expect_value(t, hidden, Reason.Missing)
	_, absent := detail(&s, plain, 99, context.allocator)
	testing.expect_value(t, absent, Reason.Missing)
	// Change feed belongs to an indexing grant only.
	_, nofeed := changes_since(&s, plain, 0, 10, context.allocator)
	testing.expect_value(t, nofeed, Reason.Denied)
	// Revoked ability to edit is a denial, not a missing note.
	readonly := Grant{actor = .User, ops = {.List, .Read}, scopes = plain.scopes}
	testing.expect_value(t, apply(&s, s.version, readonly, Edit{id = 1, expected_revision = 1, markdown = "x"}).reason, Reason.Denied)
}

@(test)
reserved_markers_and_aliases_are_refused :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	refused := [][]Tag {
		{{class = .Custom, custom = "chat-log", value = "x"}},
		{{class = .Custom, custom = "chatlog", value = "x"}},
		{{class = .Custom, custom = "Chat_Log", value = "x"}},
		{{class = .Custom, custom = "chat log", value = "x"}},
		{{class = .Category, value = "Chat Log"}},
		{{class = .Category, value = "CHAT-LOG"}},
		{{class = .Category, value = "chat log"}},
		{{class = .Topic, value = "chat_log"}},
	}
	for tags in refused {
		r := apply(&s, 0, g, Create{id = 1, library = "lib", notebook = "book", category = .Knowledge, tags = tags, markdown = "x"})
		testing.expect_value(t, r.reason, Reason.Reserved_Marker)
	}
	gt := grant_for([]Scope{{library = "lib", notebook = "book", topic = "chat-log"}, {library = "lib", notebook = "book", topic = "owner:me"}})
	r := apply(&s, 0, gt, Create{id = 1, library = "lib", notebook = "book", topic = "chat-log", category = .Knowledge, markdown = "x"})
	testing.expect_value(t, r.reason, Reason.Reserved_Marker)
	r = apply(&s, 0, gt, Create{id = 1, library = "lib", notebook = "book", topic = "owner:me", category = .Knowledge, markdown = "x"})
	testing.expect_value(t, r.reason, Reason.Invalid_Topic)
	r = apply(&s, 0, g, Create{id = 1, library = "lib", notebook = "book", topic = "other", category = .Knowledge, markdown = "x"})
	testing.expect_value(t, r.reason, Reason.Denied) // outside the scope, checked first
	r = apply(&s, 0, g, Create{id = 1, library = "lib", notebook = "book", category = .Chat_Log, markdown = "x"})
	testing.expect_value(t, r.reason, Reason.Protected)
	r = apply(&s, 0, g, Create{id = 1, library = "lib", notebook = "book", category = Category(9), markdown = "x"})
	testing.expect_value(t, r.reason, Reason.Invalid_Category)
	testing.expect_value(t, s.version, u64(0))
}

@(test)
tags_are_sorted_unique_and_bounded :: proc(t: ^testing.T) {
	tags := []Tag{{class = .Person, value = "b"}, {class = .Decision, value = "z"}, {class = .Person, value = "a"}, {class = .Person, value = "b"}, {class = .Custom, custom = "area-9", value = "q"}}
	out, why := tags_clone(tags, context.allocator)
	defer tags_release(out, context.allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(out), 4)
	testing.expect_value(t, out[0].class, Tag_Class.Decision)
	testing.expect_value(t, out[1].value, "a")
	testing.expect_value(t, out[3].class, Tag_Class.Custom)
	many: [MAX_TAGS + 1]Tag
	for i in 0 ..< len(many) {many[i] = Tag{class = .Person, value = "v"}}
	_, over := tags_clone(many[:], context.allocator)
	testing.expect_value(t, over, Reason.Too_Large)
	_, badclass := tags_clone([]Tag{{class = .Custom, custom = "Bad_Class", value = "x"}}, context.allocator)
	testing.expect_value(t, badclass, Reason.Invalid_Tag)
	_, blank := tags_clone([]Tag{{class = .Person, value = "  "}}, context.allocator)
	testing.expect_value(t, blank, Reason.Invalid_Tag)
}

@(test)
immutable_material_and_ownership :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	user := grant_for([]Scope{{library = "lib", notebook = "book"}})
	ai := grant_for([]Scope{{library = "lib", notebook = "book"}}, .AI)
	testing.expect_value(t, apply_ingest(&s, 0, System_Grant{}, Ingest{id = 1, library = "lib", notebook = "book", category = .Chat_Log, markdown = "# log"}).reason, Reason.Denied)
	ing := apply_ingest(&s, 0, System_Grant{trusted = true}, Ingest{id = 1, library = "lib", notebook = "book", category = .Chat_Log, markdown = "# log", tags = []Tag{{class = .Custom, custom = "chat-log", value = "t"}}})
	testing.expect_value(t, ing.reason, Reason.None)
	testing.expect_value(t, s.notes[0].provenance, Provenance.System)
	testing.expect(t, s.notes[0].read_only, "chat log is read only")
	testing.expect_value(t, apply(&s, 1, user, Edit{id = 1, expected_revision = 1, markdown = "x"}).reason, Reason.Protected)
	testing.expect_value(t, apply(&s, 1, user, Delete{id = 1, expected_revision = 1}).reason, Reason.Protected)
	testing.expect_value(t, apply(&s, 1, user, Attach{id = 1, expected_revision = 1, media_type = "text/plain"}).reason, Reason.Protected)
	create(&s, user, 2, "# mine")
	testing.expect_value(t, apply(&s, 2, user, Link{src = 1, src_revision = 1, dst = 2, dst_revision = 1}).reason, Reason.Protected)
	testing.expect_value(t, create(&s, ai, 3, "# ai").reason, Reason.None)
	testing.expect_value(t, s.notes[2].provenance, Provenance.AI)
	testing.expect_value(t, apply(&s, 3, ai, Edit{id = 2, expected_revision = 1, markdown = "x"}).reason, Reason.Denied)
	testing.expect_value(t, apply(&s, 3, user, Edit{id = 3, expected_revision = 1, markdown = "# edited"}).reason, Reason.None)
	testing.expect_value(t, s.notes[2].provenance, Provenance.AI)
}

@(test)
links_attachments_and_deletion :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	narrow := Grant{actor = .User, ops = ALL, scopes = []Scope{{library = "lib", notebook = "book", topic = "t"}}}
	create(&s, g, 1, "# A")
	create(&s, g, 2, "# B")
	create(&s, narrow, 3, "# hidden", "t")
	testing.expect_value(t, apply(&s, 3, g, Link{src = 1, src_revision = 1, dst = 1, dst_revision = 1}).reason, Reason.Self_Link)
	testing.expect_value(t, apply(&s, 3, g, Link{src = 1, src_revision = 1, dst = 2, dst_revision = 4}).reason, Reason.Stale_Revision)
	testing.expect_value(t, apply(&s, 3, g, Link{src = 1, src_revision = 1, dst = 3, dst_revision = 1}).reason, Reason.Missing)
	r := apply(&s, 3, g, Link{src = 1, src_revision = 1, dst = 2, dst_revision = 1})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.revision, u64(2))
	// An exact duplicate changes nothing but still checks the revision.
	dup1 := apply(&s, 4, g, Link{src = 1, src_revision = 2, dst = 2, dst_revision = 1})
	testing.expect_value(t, dup1.reason, Reason.None)
	testing.expect(t, !dup1.changed, "duplicate link is a no-op")
	testing.expect_value(t, s.version, u64(4))
	testing.expect_value(t, apply(&s, 4, g, Link{src = 1, src_revision = 1, dst = 2, dst_revision = 1}).reason, Reason.Stale_Revision)
	derived := apply(&s, 4, g, Link{src = 1, src_revision = 2, dst = 2, dst_revision = 1, kind = .Derived_From})
	testing.expect_value(t, derived.reason, Reason.None)
	rows, orc := outgoing(&s, g, 1, context.allocator)
	defer delete(rows, context.allocator)
	testing.expect_value(t, orc, Reason.None)
	testing.expect_value(t, len(rows), 2)
	testing.expect_value(t, rows[0].kind, Edge_Kind.Link)
	testing.expect_value(t, rows[1].kind, Edge_Kind.Derived_From)
	back, _ := outgoing(&s, g, 2, context.allocator)
	testing.expect_value(t, len(back), 0)

	digest := content_id_of(transmute([]u8)string("same bytes"))
	a1 := apply(&s, 5, g, Attach{id = 2, expected_revision = 1, digest = digest, length = 10, media_type = "text/plain"})
	testing.expect_value(t, a1.reason, Reason.None)
	testing.expect_value(t, a1.revision, u64(2))
	a2 := apply(&s, 6, g, Attach{id = 2, expected_revision = 2, digest = digest, length = 10, media_type = "text/plain"})
	testing.expect_value(t, a2.reason, Reason.None)
	testing.expect(t, !a2.changed, "same digest binds once")
	testing.expect_value(t, apply(&s, 6, g, Attach{id = 2, expected_revision = 2, digest = digest, length = 11, media_type = "text/plain"}).reason, Reason.Object_Conflict)
	testing.expect_value(t, apply(&s, 6, g, Attach{id = 2, expected_revision = 1, digest = digest, length = 10, media_type = "text/plain"}).reason, Reason.Stale_Revision)
	testing.expect_value(t, apply(&s, 6, g, Attach{id = 2, expected_revision = 2, digest = digest, length = 10, media_type = "bad media"}).reason, Reason.Invalid_Media)
	testing.expect_value(t, apply(&s, 6, g, Attach{id = 2, expected_revision = 2, digest = digest, length = MAX_ATTACHMENT + 1, media_type = "a/b"}).reason, Reason.Too_Large)

	// Deleting B removes its edge and binding and leaves A's body intact.
	before := len(s.changes)
	del := apply(&s, 6, g, Delete{id = 2, expected_revision = 2})
	testing.expect_value(t, del.reason, Reason.None)
	testing.expect_value(t, del.revision, u64(3))
	testing.expect_value(t, len(s.edges), 0)
	testing.expect_value(t, len(s.bindings), 0)
	testing.expect_value(t, len(s.changes) - before, 4) // two edges, one binding, the note
	testing.expect_value(t, s.notes[0].markdown, "# A")
	feed := Grant{indexing = true}
	tomb, trc := tombstone_of(&s, feed, 2, context.allocator)
	defer tombstone_release(&tomb, context.allocator)
	testing.expect_value(t, trc, Reason.None)
	testing.expect_value(t, tomb.library, "lib")
	testing.expect(t, !tomb.has_topic, "tombstone keeps topicless scope")
	testing.expect_value(t, create(&s, g, 2, "# reuse").reason, Reason.Tombstoned)
	testing.expect_value(t, apply(&s, 7, g, Delete{id = 2, expected_revision = 3}).reason, Reason.Missing)
}

@(test)
change_pages_concatenate :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	create(&s, g, 1, "# a")
	create(&s, g, 2, "# b")
	apply(&s, 2, g, Link{src = 1, src_revision = 1, dst = 2, dst_revision = 1})
	feed := Grant{indexing = true}
	full, frc := changes_since(&s, feed, 0, 100, context.allocator)
	defer change_page_release(&full, context.allocator)
	testing.expect_value(t, frc, Reason.None)
	testing.expect_value(t, len(full.rows), len(s.changes))
	cursor := Cursor(0)
	seen := 0
	for {
		page, why := changes_since(&s, feed, cursor, 1, context.allocator)
		testing.expect_value(t, why, Reason.None)
		if len(page.rows) == 0 {
			testing.expect_value(t, page.next, cursor)
			change_page_release(&page, context.allocator)
			break
		}
		testing.expect_value(t, page.rows[0].change, full.rows[seen].change)
		testing.expect_value(t, page.rows[0].change.seq, u64(seen + 1))
		cursor = page.next
		seen += 1
		change_page_release(&page, context.allocator)
	}
	testing.expect_value(t, seen, len(full.rows))
	_, bad := changes_since(&s, feed, Cursor(len(s.changes) + 1), 1, context.allocator)
	testing.expect_value(t, bad, Reason.Invalid_Cursor)
	_, zero := changes_since(&s, feed, 0, 0, context.allocator)
	testing.expect_value(t, zero, Reason.Invalid_Limit)
	_, huge := changes_since(&s, feed, 0, MAX_PAGE + 1, context.allocator)
	testing.expect_value(t, huge, Reason.Invalid_Limit)
}

@(test)
list_filters_paging_and_slugs :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := Grant {
		actor = .User,
		ops = ALL,
		scopes = []Scope{{library = "lib", notebook = "book"}, {library = "lib", notebook = "book", topic = "日本"}},
	}
	create(&s, g, 5, "# Hello, World!!")
	create(&s, g, 3, "# 東京 タワー", "日本")
	create(&s, g, 4, "# hello world")
	apply(&s, 3, g, Edit{id = 4, expected_revision = 1, tags = []Tag{{class = .Person, value = "ann"}}, markdown = "# hello world"})
	p, why := list(&s, g, Filter{}, 0, 2, context.allocator)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(p.rows), 2)
	testing.expect_value(t, p.rows[0].id, Note_ID(3))
	testing.expect_value(t, p.rows[1].id, Note_ID(4))
	testing.expect_value(t, p.next, Note_ID(4))
	rest, _ := list(&s, g, Filter{}, p.next, 2, context.allocator)
	testing.expect_value(t, len(rest.rows), 1)
	testing.expect_value(t, rest.next, Note_ID(0))
	page_release(&p, context.allocator)
	page_release(&rest, context.allocator)
	absent, _ := list(&s, g, Filter{topic = {.Absent, ""}}, 0, 10, context.allocator)
	testing.expect_value(t, len(absent.rows), 2)
	page_release(&absent, context.allocator)
	exact, _ := list(&s, g, Filter{topic = {.Exact, "日本"}}, 0, 10, context.allocator)
	testing.expect_value(t, len(exact.rows), 1)
	page_release(&exact, context.allocator)
	tagged, _ := list(&s, g, Filter{tag = Tag{class = .Person, value = "ann"}}, 0, 10, context.allocator)
	testing.expect_value(t, len(tagged.rows), 1)
	testing.expect_value(t, tagged.rows[0].id, Note_ID(4))
	page_release(&tagged, context.allocator)
	_, lim := list(&s, g, Filter{}, 0, 101, context.allocator)
	testing.expect_value(t, lim, Reason.Invalid_Limit)
	// Slug ties resolve to the lowest identifier; Japanese letters survive.
	id, hrc := find_by_title(&s, g, "lib", "book", Topic_Filter{kind = .Any}, "HELLO world", context.allocator)
	testing.expect_value(t, hrc, Reason.None)
	testing.expect_value(t, id, Note_ID(4))
	jp, jrc := find_by_title(&s, g, "lib", "book", Topic_Filter{kind = .Exact, topic = "日本"}, "東京、タワー", context.allocator)
	testing.expect_value(t, jrc, Reason.None)
	testing.expect_value(t, jp, Note_ID(3))
	_, miss := find_by_title(&s, g, "lib", "book", Topic_Filter{kind = .Absent}, "東京 タワー", context.allocator)
	testing.expect_value(t, miss, Reason.Missing)
	slug, _ := slug_of("  A -- B! 東京?? ", context.allocator)
	defer drop(slug, context.allocator)
	testing.expect_value(t, slug, "a-b-東京")
}

@(test)
bounds_at_and_beyond_the_limit :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	big := make([]u8, MAX_MARKDOWN + 1)
	defer delete(big)
	for i in 0 ..< len(big) {big[i] = 'a'}
	testing.expect_value(t, create(&s, g, 1, string(big)).reason, Reason.Too_Large)
	testing.expect_value(t, create(&s, g, 1, string(big[:MAX_MARKDOWN])).reason, Reason.None)
	testing.expect_value(t, s.notes[0].title, string(big[:MAX_TITLE]))
	name := make([]u8, MAX_NAME + 1)
	defer delete(name)
	for i in 0 ..< len(name) {name[i] = 'n'}
	long := Grant{actor = .User, ops = ALL, scopes = []Scope{{library = string(name), notebook = "b"}}}
	testing.expect_value(t, apply(&s, 1, long, Create{id = 2, library = string(name), notebook = "b", markdown = "x"}).reason, Reason.Invalid_Text)
	testing.expect_value(t, create(&s, g, 0, "x").reason, Reason.Invalid_ID)
	// The identifier space, tombstones included, is capped.
	for i in 2 ..= MAX_IDS {
		r := create(&s, g, Note_ID(i), "x")
		if r.reason != .None {
			testing.expect_value(t, r.reason, Reason.None)
			return
		}
	}
	testing.expect_value(t, create(&s, g, MAX_IDS + 1, "x").reason, Reason.Table_Full)
	testing.expect_value(t, apply(&s, s.version, g, Delete{id = 2, expected_revision = 1}).reason, Reason.None)
	testing.expect_value(t, create(&s, g, 2, "x").reason, Reason.Tombstoned)
	testing.expect_value(t, create(&s, g, MAX_IDS + 1, "x").reason, Reason.Table_Full)
}

@(test)
checked_arithmetic_refuses_overflow :: proc(t: ^testing.T) {
	s := state_init(context.allocator)
	defer state_release(&s)
	g := grant_for([]Scope{{library = "lib", notebook = "book"}})
	create(&s, g, 1, "# a")
	s.notes[0].revision = max(u64)
	s.version = max(u64)
	r := apply(&s, max(u64), g, Edit{id = 1, expected_revision = max(u64), markdown = "# b"})
	testing.expect_value(t, r.reason, Reason.Overflow)
	testing.expect_value(t, s.notes[0].title, "a")
	v, ok := succ(max(u64))
	testing.expect(t, !ok && v == 0, "succ refuses overflow")
}
