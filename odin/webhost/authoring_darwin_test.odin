#+test
#+build darwin
package webhost

import "core:strings"
import "core:testing"
import fr "../flowrun"
import we "../webeditor"

@(private = "file")
Author_Fixture :: struct {
	starts, cancels, joins: int,
	running, allowed, reply: bool,
	answer: string,
}

@(private = "file")
author_fixture_start :: proc(user: rawptr, launch: ^Draft_Launch) -> we.Status {
	f := (^Author_Fixture)(user)
	if f.running || launch.model != "fixture-selected" {return .Invalid}
	f.starts += 1
	f.running = true
	return .Ok
}

@(private = "file")
author_fixture_poll :: proc(user: rawptr, slot: int, allocator := context.allocator) -> (Draft_Outcome, string, string) {
	f := (^Author_Fixture)(user)
	if !f.reply {return .Running, "", ""}
	f.running, f.reply = false, false
	f.joins += 1
	answer, err := strings.clone(f.answer, allocator)
	if err != nil {return .Failed, "", "out_of_memory"}
	return .Answered, answer, ""
}

@(private = "file")
author_fixture_cancel :: proc(user: rawptr, slot: int) {
	(^Author_Fixture)(user).cancels += 1
}

@(private = "file")
author_fixture_stop :: proc(user: rawptr) {
	f := (^Author_Fixture)(user)
	if f.running {
		f.running = false
		f.joins += 1
	}
}

@(private = "file")
author_fixture_bind :: proc(s: ^Author_Session, f: ^Author_Fixture) -> bool {
	d := Drafter{f, author_fixture_start, author_fixture_poll, author_fixture_cancel, author_fixture_stop}
	return author_drafter(s, d, {f, proc(user: rawptr) -> bool {return (^Author_Fixture)(user).allowed}})
}

@(test)
native_authoring_publication_cuts_and_stale_edits :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer {
		close_fd(p.fd)
		testing.expect(t, fr.remove_child(root))
	}
	f := Author_Fixture{allowed = true}
	s, status := author_open({root, true}, "team", 19, context.allocator)
	if !testing.expect_value(t, status, we.Status.Ok) {return}
	defer author_close(&s)
	testing.expect(t, author_fixture_bind(&s, &f))
	testing.expect_value(t, author_start(&s, "demo", "description", "fixture-selected"), we.Status.Conflict)
	testing.expect_value(t, f.starts, 0)
	testing.expect_value(t, author_start(&s, "new", "description", "fixture-selected"), we.Status.Accepted)
	f.answer, f.reply = `{"id":"new"}`, true
	d := author_poll(&s)
	testing.expect_value(t, d.state, we.Draft_State.Rejected)
	doc := `{"format":"noko-local-v1","id":"new","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
	testing.expect_value(t, author_edit(&s, {}, doc), we.Status.Conflict)
	testing.expect_value(t, author_edit(&s, d.revision, doc), we.Status.Ok)
	ready := author_view(&s)
	testing.expect_value(t, author_save(&s, d.revision), we.Status.Conflict)
	author_owner(&s).editor.fault = .Stop_Staged
	testing.expect_value(t, author_save(&s, ready.revision), we.Status.Unavailable)
	_, absent := author_head(&s, "new", "")
	testing.expect_value(t, absent, we.Status.Missing)
	author_owner(&s).editor.fault = .Stop_Published
	testing.expect_value(t, author_save(&s, ready.revision), we.Status.Uncertain)
	testing.expect_value(t, author_save(&s, ready.revision), we.Status.Uncertain)
	testing.expect_value(t, author_reopen(&s), we.Status.Ok)
	testing.expect_value(t, author_view(&s).document, doc)
	testing.expect_value(t, f.starts, 1)
}

@(test)
native_authoring_copy_conflicts_and_join :: proc(t: ^testing.T) {
	p: Project
	root := project_make(t, &p)
	defer {
		close_fd(p.fd)
		testing.expect(t, fr.remove_child(root))
	}
	f := Author_Fixture{allowed = true}
	s, status := author_open({root, false}, "team", 1, context.allocator)
	if !testing.expect_value(t, status, we.Status.Ok) {return}
	defer author_close(&s)
	testing.expect(t, author_fixture_bind(&s, &f))
	origin, found := author_head(&s, "demo", "pick")
	testing.expect_value(t, found, we.Status.Missing)
	testing.expect_value(t, author_copy(&s, "demo", origin.source_revision), we.Status.Denied)
	testing.expect_value(t, author_grant_write(&s), we.Status.Ok)
	testing.expect_value(t, author_copy(&s, "demo", origin.source_revision), we.Status.Ok)
	head, loaded := author_head(&s, "demo", "pick")
	testing.expect_value(t, loaded, we.Status.Ok)
	testing.expect_value(t, head.counter, u64(0))
	testing.expect_value(t, author_start(&s, "demo", "change it", "fixture-selected", head), we.Status.Accepted)
	f.answer, f.reply = "right", true
	d := author_poll(&s)
	testing.expect_value(t, d.state, we.Draft_State.Ready)

	other, opened := author_open({root, true}, "team", 2, context.allocator)
	if !testing.expect_value(t, opened, we.Status.Ok) {return}
	defer author_close(&other)
	g := Author_Fixture{allowed = true}
	testing.expect(t, author_fixture_bind(&other, &g))
	testing.expect_value(t, author_start(&other, "demo", "change it independently", "fixture-selected", head), we.Status.Accepted)
	g.answer, g.reply = "right", true
	winner := author_poll(&other)
	author_owner(&other).editor.fault = .Stop_Staged
	testing.expect_value(t, author_save(&other, winner.revision, head), we.Status.Unavailable)
	disk, still := author_head(&s, "demo", "pick")
	testing.expect_value(t, still, we.Status.Ok)
	testing.expect_value(t, disk, head)
	author_owner(&other).editor.fault = .Stop_Published
	testing.expect_value(t, author_save(&other, winner.revision, head), we.Status.Uncertain)
	testing.expect_value(t, author_reopen(&other), we.Status.Ok)
	testing.expect_value(t, author_save(&s, d.revision, head), we.Status.Conflict)
	author_discard(&s)
	testing.expect_value(t, author_start(&s, "demo", "stale preview", "fixture-selected", head), we.Status.Conflict)
	testing.expect_value(t, f.starts, 1)
	reopened, current := author_head(&s, "demo", "pick")
	testing.expect_value(t, current, we.Status.Ok)
	testing.expect_value(t, reopened.source_revision, head.source_revision)
	testing.expect_value(t, reopened.counter, u64(1))
	testing.expect_value(t, reopened.current, 1)
	testing.expect_value(t, author_start(&s, "demo", "held", "fixture-selected", reopened), we.Status.Accepted)
	author_discard(&s)
	f.answer, f.reply = "left", true // late reply after the joined turn
	testing.expect_value(t, author_poll(&s).state, we.Draft_State.None)
	testing.expect_value(t, f.cancels, 1)
	testing.expect_value(t, f.joins, 2)
	f.allowed = false
	testing.expect_value(t, author_start(&s, "demo", "removed provider", "fixture-selected", reopened), we.Status.Denied)
	testing.expect_value(t, f.starts, 2)
}
