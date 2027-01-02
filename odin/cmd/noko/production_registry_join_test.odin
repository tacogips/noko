#+build darwin
#+test
package main

// The joined registry and routing boundaries of
// docs/migration/noko-production-registration.md. Expected rows are written here
// by hand from the three source lists.

import operator "../../operator"
import connectors "../../connectors/registry"
import flowapi "../../flowapi"
import runhost "../../runhost"
import rs "../../runtimesession"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

@(private = "file")
Join_Row :: struct {
	id:    string,
	group: operator.Group,
}

// The first ordinal after the previously shipped registry.
@(private = "file")
JOIN_FIRST :: 119

@(private = "file")
JOIN_ROWS := [?]Join_Row {
	{"noko.storage.put", .Storage}, {"noko.storage.get", .Storage}, {"noko.storage.head", .Storage},
	{"noko.storage.list", .Storage}, {"noko.storage.delete", .Storage},
	{"noko.events.reconcile", .Events},
	{"noko.hook.intake", .Hook},
	{"noko.search-index.rebuild", .Search_Index}, {"noko.search-index.sync", .Search_Index},
	{"noko.search-index.status", .Search_Index}, {"noko.search-index.query", .Search_Index},
	{"noko.routine.create", .Routine}, {"noko.routine.inspect", .Routine}, {"noko.routine.list", .Routine},
	{"noko.routine.disable", .Routine}, {"noko.routine.set-status", .Routine},
	{"noko.routine.set-overlap-policy", .Routine}, {"noko.routine.complete", .Routine},
	{"noko.routine.delete", .Routine}, {"noko.routine.serve", .Routine},
	{"noko.work.deliverable-record", .Handover}, {"noko.work.deliverable-list", .Handover},
	{"noko.work.deliverable-verify", .Handover},
	{"noko.work.tree", .Work}, {"noko.work.dependencies", .Work}, {"noko.work.unlink", .Work},
	{"noko.work.depend", .Work}, {"noko.work.undepend", .Work}, {"noko.work.unblock", .Work},
	{"noko.workflow.reconcile", .Durable},
	{"noko.service.discover", .Service}, {"noko.service.serve", .Service},
	{"noko.service.key.list", .Managed},
	{"noko.serve.client.enroll", .Managed},
	{"noko.serve.client.save", .Managed},
	{"noko.serve.client.list", .Managed},
	{"noko.serve.client.show", .Managed},
	{"noko.serve.client.use", .Managed},
	{"noko.serve.client.remove", .Managed},
	{"noko.serve.client.status", .Managed},
}

@(test)
production_join_places_every_added_operation :: proc(t: ^testing.T) {
	testing.expect_value(t, JOIN_FIRST + len(JOIN_ROWS), 159)
	testing.expect_value(t, operator.count(), 181)
	for row, i in JOIN_ROWS {
		at, at_ok := operator.at(JOIN_FIRST + i)
		testing.expectf(t, at_ok && at.id == row.id && at.group == row.group, "ordinal %d holds %q in %v", JOIN_FIRST + i, at.id, at.group)
		found, found_ok := operator.lookup(row.id)
		testing.expectf(t, found_ok && found.index == JOIN_FIRST + i && int(found.op) == JOIN_FIRST + i, "%q resolves to %v", row.id, found.op)
	}
	_, past := operator.at(181)
	_, before := operator.at(-1)
	_, near := operator.lookup("noko.work.reconcile")
	testing.expect(t, !past && !before && !near)

	root := make([]u8, operator.ROOT_BUF_CAP, context.temp_allocator)
	_, fits := operator.render_root(root)
	testing.expect(t, fits, "the joined root help exceeds its buffer")
}

@(test)
production_join_google_service_catalog_matches_registered_operations :: proc(t: ^testing.T) {
	Expected :: struct {grant: string, effect: connectors.Effect}
	expected := [22]Expected{
		{"projects.list", .Read}, {"projects.get", .Read}, {"services.list", .Read},
		{"services.get", .Read}, {"keys.list", .Read}, {"keys.get", .Read},
		{"iam.test", .Read}, {"quotas.list", .Read}, {"overrides.list", .Read},
		{"services.enable", .Write}, {"overrides.create", .Write}, {"overrides.update", .Write},
		{"overrides.delete", .Delete}, {"keys.create", .Write}, {"keys.restrict", .Write},
		{"projects.delete", .Delete}, {"projects.restore", .Write}, {"keys.delete", .Delete},
		{"keys.restore", .Write}, {"billing.get", .Read}, {"billing.link", .Write}, {"billing.unlink", .Write},
	}
	family, registered := connectors.find("google-service")
	if !registered || len(family.operations) != len(expected) {
		testing.fail_now(t, "Google Service must register exactly 22 operations")
	}
	for row, i in expected {
		operation := family.operations[i]
		testing.expectf(t, operation.id == row.grant && operation.scope == row.grant && operation.effect == row.effect,
			"connector registration differs for %s", row.grant)
		id := fmt.tprintf("noko.connector.google-service.%s", row.grant)
		entry, at_ok := operator.at(159 + i)
		found, lookup_ok := operator.lookup(id)
		testing.expectf(t, at_ok && lookup_ok && entry == found && entry.index == 159 + i &&
			entry.group == .Connector && entry.op == .Connector && entry.id == id &&
			entry.grant == .Connector_Operation && entry.grant_text == row.grant,
			"operator selection differs for %s", row.grant)
	}
}

@(test)
production_join_keeps_grants_snapshots_and_both_reconciles :: proc(t: ^testing.T) {
	read, read_ok := operator.lookup("noko.work.tree")
	edit, edit_ok := operator.lookup("noko.work.depend")
	testing.expect(t, read_ok && read.grant == .None && .Writes_Store not_in read.effect)
	testing.expect(t, edit_ok && edit.grant == .Store_Write && .Writes_Store in edit.effect)

	events, events_ok := operator.lookup("noko.events.reconcile")
	workflow, workflow_ok := operator.lookup("noko.workflow.reconcile")
	testing.expect(t, events_ok && strings.has_prefix(events.syntax, "noko events reconcile "))
	testing.expect(t, workflow_ok && strings.has_prefix(workflow.syntax, "noko workflow reconcile "))
	testing.expect(t, events.op != workflow.op && .Launches not_in workflow.effect)

	storage: [8192]u8
	help, rendered := operator.render_operation("noko.workflow.run.durable", storage[:])
	testing.expect(t, rendered && strings.contains(string(help), runhost.CATALOG_OPTION))
}

@(test)
production_join_routes_one_exclusive_mode :: proc(t: ^testing.T) {
	digest := strings.repeat("a", 64, context.temp_allocator)
	lead, admitted := serve_select({"--loop-views", digest, "2@1", "--store", "/s", "--once"})
	testing.expect(t, admitted && lead == .Loop_Views)
	mixed := [][]string {
		{"--loop-views", digest, "2@1", "--store", "/s", "--once", "--runtime"},
		{"--catalog", "--loop-views"},
		{"--loop-views", "--session-views"},
	}
	for tail in mixed {
		_, accepted := serve_select(tail)
		testing.expectf(t, !accepted, "admitted %v", tail)
	}

	// The session reports are chosen before the generic document route.
	reports := strings.index(MAIN_SOURCE, `os.exit(graphql_session_report_main(`)
	documents := strings.index(MAIN_SOURCE, `os.exit(graphql_main(`)
	testing.expect(t, reports >= 0 && documents > reports)
	// Both aliases reach both report selectors.
	testing.expect(t, strings.contains(MAIN_SOURCE,
		`(args[1] == "graphql" || args[1] == "gql") && (args[2] == "session-health" || args[2] == "session-progress")`))

	for word in ([?]string{"board", "mesh", "gql", "graphql", "auth", "provider", "model", "serve", "task", "instance", "quota"}) {
		testing.expectf(t, service_reserves(word), "%q is open to plugins", word)
	}
}

@(private = "file")
join_open :: proc(ctx: rawptr, root: string, allocator: mem.Allocator) -> (rawptr, bool) {
	(^int)(ctx)^ += 1
	return nil, false
}

@(private = "file")
join_load :: proc(ctx, handle: rawptr, id, revision: u64, definition: [32]u8, out: ^runhost.Loop_Facts) -> runhost.Loop_Reason {
	return .Unavailable
}

@(private = "file")
join_confirm :: proc(ctx, handle: rawptr) -> runhost.Loop_Reason { return .Unavailable }

@(private = "file")
join_close :: proc(ctx, handle: rawptr) -> bool { return true }

// The counting source is the only store boundary, so a zero count means no I/O.
@(test)
production_join_refuses_loop_operands_before_any_open :: proc(t: ^testing.T) {
	Case :: struct {
		query, body: string,
		opens:       int,
	}
	FORBIDDEN :: `{"errors":[{"message":"Forbidden","extensions":{"code":"FORBIDDEN"}}]}`
	cases := [?]Case {
		{`{ loopEvidence(sessionId: "3") { sessionId } }`, FORBIDDEN, 0},
		{`{ loopSessions(limit: 0) { sessionId } }`, LOOP_INVALID_INPUT, 0},
		{`{ a: loopEvidence(sessionId: "3") { sessionId } b: loopSessions(limit: 0) @skip(if: true) { sessionId } }`, LOOP_INVALID_INPUT, 0},
		// Positive control. A granted read does reach the source.
		{`{ loopEvidence(sessionId: "2") { sessionId } }`, LOOP_UNAVAILABLE, 1},
	}
	digest := strings.repeat("a", 64, context.temp_allocator)
	for c in cases {
		opens := 0
		server := new(Loop_Server, context.allocator)
		defer free(server)
		source := Loop_Source{ctx = &opens, open = join_open, load = join_load, confirm = join_confirm, close = join_close}
		if !loop_server_init(server, "/unused", digest, {2}, {1}, source, context.allocator) {
			testing.fail_now(t, "server init")
		}
		testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
		testing.expect(t, rs.rs_begin(&server.session) && rs.rs_identify(&server.session, true))
		body := fmt.tprintf(`{{"query":%q}}`, c.query)
		response, err := loop_server_execute_proc(server, loop_principal(server), transmute([]u8)body,
			flowapi.service_limits(), context.allocator)
		testing.expect(t, err == .None)
		testing.expectf(t, string(response.body) == c.body, "%s answered %s", c.query, string(response.body))
		testing.expect_value(t, opens, c.opens)
		delete(response.body)
	}
}
