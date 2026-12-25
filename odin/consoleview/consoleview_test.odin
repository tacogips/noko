#+test
package consoleview

import "core:strings"
import "core:testing"

@(private = "file")
Two :: struct {
	definitions: [2]Definition,
	metadata:    [2]Metadata,
	bindings:    [2]Binding,
}

@(private = "file")
two_init :: proc(two: ^Two, revision: i64) -> Candidate {
	two.definitions = {{id = "zeta", workflow_id = "w"}, {id = "alpha", workflow_id = "w"}}
	two.metadata = {{id = "zeta"}, {id = "alpha"}}
	two.bindings = {{key = "zeta", bound_to = "zeta", owner = 1}, {key = "alpha", bound_to = "alpha", owner = 2}}
	return {profile = "local", revision = revision, definitions = two.definitions[:], metadata = two.metadata[:], controllers = two.bindings[:]}
}

@(test)
publication_keeps_order_and_needs_a_strictly_higher_revision :: proc(t: ^testing.T) {
	pub: Publication
	first, second: Two
	testing.expect_value(t, publish(&pub, two_init(&first, 0), "local"), Publish_Result.Ok)
	testing.expect_value(t, publish(&pub, two_init(&second, 0), "local"), Publish_Result.Stale)
	testing.expect_value(t, publish(&pub, two_init(&second, -1), "local"), Publish_Result.Invalid)
	testing.expect_value(t, pub.value.revision, i64(0))
	testing.expect_value(t, raw_data(pub.value.definitions), raw_data(first.definitions[:]))
	testing.expect_value(t, publish(&pub, two_init(&second, MAX_REVISION), "local"), Publish_Result.Ok)
	third: Two
	testing.expect_value(t, publish(&pub, two_init(&third, MAX_REVISION), "local"), Publish_Result.Stale)
	testing.expect_value(t, publish(&pub, two_init(&third, MAX_REVISION + 1), "local"), Publish_Result.Invalid)
	testing.expect_value(t, publish(&pub, two_init(&third, 5), "local"), Publish_Result.Stale)
	index, found := find(&pub, "zeta")
	testing.expect(t, found && index == 0)
	for miss in ([]string{"", "Zeta", " zeta", "zet", "missing"}) {
		_, found = find(&pub, miss)
		testing.expect(t, !found)
	}
}

@(test)
publication_refuses_every_invalid_mapping_and_keeps_the_prior_value :: proc(t: ^testing.T) {
	pub: Publication
	good: Two
	testing.expect_value(t, publish(&pub, two_init(&good, 1), "local"), Publish_Result.Ok)
	bad :: proc(t: ^testing.T,pub: ^Publication, edit: proc(two: ^Two, c: ^Candidate), loc := #caller_location) {
		two: Two
		c := two_init(&two, 2)
		edit(&two, &c)
		testing.expect_value(t, publish(pub, c, "local"), Publish_Result.Invalid, loc = loc)
		testing.expect_value(t, pub.value.revision, i64(1), loc = loc)
	}
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.definitions[1].id = "zeta" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.definitions[0].id = " zeta" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.definitions[0].id = "" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.definitions[0].workflow_id = "  " })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.definitions[0].name = "/private/path" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.metadata[1].id = "zeta" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { c.metadata = c.metadata[:1] })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { c.controllers = c.controllers[:1] })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.bindings[1].key = "other" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.bindings[1].bound_to = "zeta" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.bindings[1].owner = 1 })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { two.bindings[1].owner = 0 })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { c.profile = "other" })
	bad(t, &pub, proc(two: ^Two, c: ^Candidate) { c.profile = "" })
}

@(test)
text_and_environment_names_are_bounded :: proc(t: ^testing.T) {
	long := strings.repeat("a", MAX_TEXT, context.temp_allocator)
	over := strings.repeat("a", MAX_TEXT + 1, context.temp_allocator)
	testing.expect(t, id_ok(long) && text_ok(long) && env_name_ok(long))
	testing.expect(t, !id_ok(over) && !text_ok(over) && !env_name_ok(over))
	for bad in ([]string{"", " a", "a ", "a\tb", "a\nb", "a/b", "a\\b", "\xff"}) {
		testing.expect(t, !text_ok(bad))
	}
	for bad in ([]string{"", "1A", "A-B", "A=secret-value", "A B"}) {
		testing.expect(t, !env_name_ok(bad))
	}
	names := []string{"ZED", "ALPHA", "MID"}
	store: [MAX_ENV]string
	sorted := sorted_names(names, &store)
	testing.expect(t, len(sorted) == 3 && sorted[0] == "ALPHA" && sorted[1] == "MID" && sorted[2] == "ZED")
	testing.expect_value(t, len(MASK), 8)
	d := Definition{env = names}
	testing.expect(t, configured(d, "MID") && !configured(d, "OTHER"))
}

@(test)
controller_status_follows_actual_evidence :: proc(t: ^testing.T) {
	owner: Controller
	_, ok := observe({})
	testing.expect(t, !ok)
	stopped, stopped_ok := observe({known = true})
	testing.expect(t, stopped_ok && !stopped.active)
	testing.expect_value(t, stopped.status, "stopped")
	testing.expect_value(t, stopped.detail, "no active generation")
	testing.expect_value(t, stopped.running + stopped.queued, i32(0))
	queued, _ := observe({known = true, attached = true, admission_open = true, generation = 3, queued = 1})
	testing.expect(t, queued.active && queued.queued == 1 && queued.running == 0 && queued.detail == "admission open")
	closed, _ := observe({known = true, attached = true, generation = 3, running = 1})
	testing.expect(t, closed.status == "running" && closed.detail == "admission closed" && !closed.admission_open)
	_, ok = observe({known = true, attached = true, generation = 3, running = int(max(i32)) + 1})
	testing.expect(t, !ok)
	testing.expect(t, attach(&owner, 3) && !attach(&owner, 4))
	testing.expect(t, !detach(&owner, 2) && detach(&owner, 3) && !detach(&owner, 3))
	testing.expect(t, !attach(&owner, 3) && attach(&owner, 4))
	testing.expect(t, !detach(&owner, 3) && owner.attached)
}

@(test)
grants_and_tickets_match_exactly :: proc(t: ^testing.T) {
	grant := Grant{scope = SCOPE_CONSOLE_READ, profile = "local", generation = 3, run_id = 7}
	testing.expect(t, grant_admits(grant, "local", 3, 7))
	testing.expect(t, !grant_admits(grant, "other", 3, 7))
	testing.expect(t, !grant_admits(grant, "local", 4, 7))
	testing.expect(t, !grant_admits(grant, "local", 3, 8))
	grant.scope = "session-read"
	testing.expect(t, !grant_admits(grant, "local", 3, 7))
	testing.expect(t, !grant_admits({}, "", 0, 0))
	ticket := Ticket{generation = 3, ordinal = 1, revision = 1}
	testing.expect(t, release_ok(ticket, ticket, true, false))
	testing.expect(t, !release_ok(ticket, ticket, false, false))
	testing.expect(t, !release_ok(ticket, ticket, true, true))
	testing.expect(t, !release_ok(ticket, {4, 1, 1}, true, false))
	testing.expect(t, !release_ok(ticket, {3, 2, 1}, true, false))
	testing.expect(t, !release_ok(ticket, {3, 1, 2}, true, false))
}

@(test)
inventory_must_correlate_and_agree_with_the_receipt :: proc(t: ^testing.T) {
	steps := []Step{{id = "start", node_id = "seed"}, {id = "end", node_id = "seed"}}
	nodes := []Node{{id = "seed", kind = "literal"}}
	transitions := []Transition{{from = "start", to = "end", join = "end"}}
	active := []string{"start"}
	want := Correlation{profile = "local", revision = 1, generation = 3, ordinal = 2, run_id = 7, instance = "one", workflow = "w", source = "src"}
	head := Receipt{revision = 4, chain = "aa"}
	inv := Inventory{
		correlation = want,
		has_receipt = true,
		has_run = true,
		receipt = head,
		workflow = {source_id = "src", name = "Flow", workflow_id = "w", scope = "local", source_kind = "directory", entry = "start",
			steps = steps, nodes = nodes, transitions = transitions},
		run = {instance = "one", workflow = "w", status = "running", current = "start", updated_at = "2026-12-01T00:00:00Z", active = active},
	}
	testing.expect(t, inventory_valid(inv, want, head))
	earlier := want
	earlier.ordinal = 1
	testing.expect(t, !inventory_valid(inv, earlier, head))
	testing.expect(t, !inventory_valid(inv, want, {revision = 5, chain = "aa"}))
	testing.expect(t, !inventory_valid(inv, want, {revision = 4, chain = "bb"}))
	// A terminal receipt contradicts a running status or active steps.
	terminal := Receipt{revision = 4, chain = "aa", cause = "succeeded"}
	done := inv
	done.receipt = terminal
	testing.expect(t, !inventory_valid(done, want, terminal))
	done.run.status = "succeeded"
	testing.expect(t, !inventory_valid(done, want, terminal))
	done.run.active, done.run.current = nil, ""
	testing.expect(t, inventory_valid(done, want, terminal))
	broken := inv
	broken.run.active = []string{"ghost"}
	testing.expect(t, !inventory_valid(broken, want, head))
	broken = inv
	broken.run.updated_at = "yesterday"
	testing.expect(t, !inventory_valid(broken, want, head))
	broken = inv
	broken.workflow.transitions = []Transition{{from = "start", to = "ghost"}}
	testing.expect(t, !inventory_valid(broken, want, head))
	broken.workflow.steps_truncated = true
	testing.expect(t, inventory_valid(broken, want, head))
	broken = inv
	broken.workflow.name = "/private/path"
	testing.expect(t, !inventory_valid(broken, want, head))
	broken = inv
	broken.has_run = false
	testing.expect(t, !inventory_valid(broken, want, head))
}

@(test)
missing_inventory_never_becomes_an_empty_overview :: proc(t: ^testing.T) {
	testing.expect_value(t, overview_source(.Absent), Overview.Unavailable)
	testing.expect_value(t, overview_source(.Failed), Overview.Unavailable)
	testing.expect_value(t, overview_source(.Empty), Overview.No_Runs)
	testing.expect_value(t, overview_source(.Run), Overview.One_Run)
}
