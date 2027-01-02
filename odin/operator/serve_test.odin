#+test
package operator

import "core:strings"
import "core:testing"

// Authored apart from the table. Each row is one installed host or command.
@(private)
Serve_Want :: struct {
	id:     string,
	group:  Group,
	effect: Effects,
	grant:  Grant,
	syntax: string,
	title:  string,
	result: Result,
}

@(private)
CONTROL_TITLE :: "local workflow control hosts (one loopback GraphQL mutation of one saved run; each verb needs its own consent)"
@(private)
READ_TITLE :: "local session read hosts (one loopback GraphQL event page or model read of one saved run; no launch, no write)"

@(test)
installed_serve_and_continue_entries_are_exact_and_appended :: proc(t: ^testing.T) {
	want := [7]Serve_Want {
		{"noko.workflow.serve.session-diff", .Serve_Compare, {.Reads_Store, .Listens}, .Loopback, "noko workflow serve --session-diff LEFT RIGHT --store ROOT --once", "local session comparison host (one loopback GraphQL read of two saved runs; no launch, no write)", .Stream},
		{"noko.workflow.serve.runtime.events", .Serve_Read, {.Reads_Store, .Listens}, .Loopback, "noko workflow serve --runtime N --store ROOT --once --events", READ_TITLE, .Stream},
		{"noko.workflow.serve.runtime.models", .Serve_Read, {.Reads_Store, .Listens}, .Loopback, "noko workflow serve --runtime N --store ROOT --once --models", READ_TITLE, .Stream},
		{"noko.workflow.serve.control.cancel", .Serve_Control, {.Reads_Store, .Writes_Store, .Listens}, .Loopback_Write, "noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R", CONTROL_TITLE, .Stream},
		{"noko.workflow.serve.control.resume", .Serve_Control, {.Reads_Store, .Writes_Store, .Launches, .Listens}, .Loopback_Store_Launch, "noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]", CONTROL_TITLE, .Stream},
		{"noko.workflow.serve.control.continue", .Serve_Control, {.Reads_Store, .Writes_Store, .Launches, .Listens}, .Loopback_Store_Launch, "noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT", CONTROL_TITLE, .Stream},
		{"noko.workflow.continue", .Continue, {.Reads_Store, .Writes_Store, .Launches}, .Store_Launch, "noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision R --answer true|false GRANT", "local answer and resume (one parked question of one saved run; the answer is consumed once)", .Report},
	}
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	text := string(out)
	prior := 0
	for w, i in want {
		testing.expect_value(t, SERVE_REFERENCE[i], w.id)
		e, ok := lookup(w.id)
		testing.expect(t, ok)
		testing.expect_value(t, int(e.op), 101 + i)
		testing.expect_value(t, e.group, w.group)
		testing.expect_value(t, e.effect, w.effect)
		testing.expect_value(t, e.grant, w.grant)
		testing.expect_value(t, e.syntax, w.syntax)
		testing.expect_value(t, e.result, w.result)
		testing.expect_value(t, group_title(e.group), w.title)
		testing.expect_value(t, .Listens in e.effect, i < 6)
		testing.expect(t, .Network not_in e.effect)
		testing.expect(t, strings.contains(e.offline, "--help"))
		by_index, aok := at(101 + i)
		testing.expect(t, aok && by_index == e)
		block: [4096]u8
		one, bok := render_operation(w.id, block[:])
		testing.expect(t, bok && strings.contains(text, string(one)))
		pos := strings.index(text, strings.concatenate({"\n  ", w.id, "  "}, context.temp_allocator))
		testing.expect(t, pos > prior)
		prior = pos
	}
	// The renderer omits limit, so every bound is also in a visible field.
	diff, _ := lookup("noko.workflow.serve.session-diff")
	testing.expect(t, strings.contains(diff.condition, "512 entries") && strings.contains(diff.condition, "16384 nodes") && strings.contains(diff.condition, "512 KiB"))
	events, _ := lookup("noko.workflow.serve.runtime.events")
	testing.expect(t, strings.contains(events.condition, "after 0 to 4096") && strings.contains(events.condition, "limit 1 to 64"))
	cancel, _ := lookup("noko.workflow.serve.control.cancel")
	testing.expect(t, strings.contains(cancel.condition, "no launch grant") && strings.contains(cancel.condition, "R 1 to 4096"))
	cont, _ := lookup("noko.workflow.serve.control.continue")
	testing.expect(t, strings.contains(cont.condition, "224-hex") && strings.contains(cont.condition, "in the mutation only"))
	local, _ := lookup("noko.workflow.continue")
	testing.expect(t, strings.contains(local.condition, "at most 72 tokens") && strings.contains(local.condition, "never both"))
	// Prior hosts keep their ordinals and grants.
	for pair in ([]struct {
		id:  string,
		pos: int,
		g:   Grant,
	}{{"noko.workflow.serve.runtime", 70, .Loopback}, {"noko.workflow.serve.catalog", 55, .Loopback}, {"noko.work.serve", 71, .Loopback}, {"noko.workflow.resume", 11, .Store_Launch}, {"noko.session.diff", 75, .None}, {"noko.session.lineage", 97, .None}, {"noko.topic", 98, .Store_Write}, {"noko.workflow.serve.generation", 99, .Loopback}, {"noko.events.occurrence", 100, .Store_Write}}) {
		e, ok := lookup(pair.id)
		testing.expect(t, ok && int(e.op) == pair.pos && e.grant == pair.g)
	}
	// Near misses never select a new entry.
	for key in ([]string{"noko.workflow.serve.control", "noko.workflow.serve.runtime.event", "noko.workflow.serve.diff", "noko.workflow.continue.local"}) {
		_, hit := lookup(key)
		testing.expectf(t, !hit, "%q must miss", key)
	}
}
