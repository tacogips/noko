#+test
package operator

import clispec "../catalog/clispec"
import "core:strings"
import "core:testing"
import catalog "../connectors/catalog"

// Independently written reference order. It also pairs with
// proofs/Operator.lean: a distinct reference equal to the table gives
// unique occurrence and unambiguous exact lookup.
@(private, rodata)
REFERENCE := [19]string {
	"noko.cli.version",
	"noko.workflow.inspect",
	"noko.workflow.validate",
	"noko.workflow.run",
	"noko.workflow.review-run",
	"noko.workflow.serve",
	"noko.workflow.run.durable",
	"noko.workflow.status",
	"noko.session.status",
	"noko.tui.status",
	"noko.workflow.cancel",
	"noko.workflow.resume",
	"noko.workflow.model.inspect",
	"noko.workflow.model.set",
	"noko.ai.run",
	"noko.pdf.info",
	"noko.pdf.pages",
	"noko.pdf.text",
	"noko.pdf.outline",
}

// Local profile and readiness operations, following the 18 previous actions and PDF outline.
@(private, rodata)
LOCAL_REFERENCE := [9]string {
	"noko.config.path",
	"noko.config.init",
	"noko.config.show",
	"noko.config.validate",
	"noko.config.set",
	"noko.environment.status",
	"noko.environment.reload",
	"noko.environment.session",
	"noko.doctor",
}

// Local user note operations, appended after the profile group. The order is
// authored here, apart from the table.
@(private, rodata)
KNOWLEDGE_REFERENCE := [11]string {
	"noko.knowledge.create",
	"noko.knowledge.show",
	"noko.knowledge.export",
	"noko.knowledge.list",
	"noko.knowledge.find",
	"noko.knowledge.edit",
	"noko.knowledge.attach",
	"noko.knowledge.read-attachment",
	"noko.knowledge.link",
	"noko.knowledge.related",
	"noko.knowledge.delete",
}

// Local search, appended after the note operations.
@(private, rodata)
SEARCH_REFERENCE := [1]string {
	"noko.search",
}

// Document operations, projected from the connector catalog and appended after search.
@(private, rodata)
DOCUMENT_REFERENCE := [2]string {
	"noko.document.detect",
	"noko.document.convert",
}

// Runtime host, appended after the document operations.
@(private, rodata)
RUNTIME_REFERENCE := [1]string {
	"noko.workflow.serve.runtime",
}

// The work list host, appended after the runtime host.
@(private, rodata)
WORK_SERVICE_REFERENCE := [1]string {
	"noko.work.serve",
}

// Offline quota inspection, appended last after the work list host.
@(private, rodata)
QUOTA_REFERENCE := [1]string {
	"noko.ai.quota",
}

// Explicit export, appended after quota.
@(private, rodata)
RESULT_REFERENCE := [1]string {
	"noko.session.result",
}

// Local Git finalization, appended last after session diff at 76 and 77.
@(private, rodata)
GIT_FINALIZE_REFERENCE := [2]string {
	"noko.workflow.git-finalize",
	"noko.workflow.git-finalize.status",
}

// Local child reservations, appended last after Git finalization.
@(private, rodata)
FAMILY_REFERENCE := [4]string {
	"noko.workflow.run-child",
	"noko.workflow.resume-child",
	"noko.workflow.cancel-child",
	"noko.session.family",
}

// Pinned ordinals: the document operations keep 68 and 69, runtime is 70,
// the work list host is 71, quota is 72, result export is 73, events is 74,
// session diff is 75, Git finalization is 76 and 77, memory is 78, child reservations 79 to 82,
// signed handover 83 to 90, events 91 to 95, workflow rerun is 96,
// session lineage is 97, topic is 98, generation serving is 99 and the event
// occurrence leaf is 100. The installed hosts and local continue are 101 to 107.
// Workflow reconcile is appended last, after the work tree entries, at 148.
DOCUMENT_BASE :: 68
RUNTIME_BASE :: 70
WORK_SERVICE_BASE :: 71
QUOTA_BASE :: 72
RESULT_BASE :: 73
HISTORY_BASE :: 74
COMPARE_BASE :: 75
GIT_FINALIZE_BASE :: 76
FAMILY_BASE :: 79
HANDOVER_BASE :: 83

// Signed task handover actions and the signing-input read, appended after
// session comparison. The order is authored here, apart from the table.
@(private, rodata)
HANDOVER_REFERENCE := [8]string {
	"noko.work.assign",
	"noko.work.deliver",
	"noko.work.reject",
	"noko.work.retry",
	"noko.work.supersede",
	"noko.work.accept",
	"noko.work.reopen",
	"noko.work.handover-show",
}

// The offline event ledger leaves follow the handover reads: 91 to 95.
EVENTS_BASE :: 91

@(private, rodata)
EVENTS_REFERENCE := [5]string {
	"noko.events.init",
	"noko.events.receive",
	"noko.events.replay",
	"noko.events.deliver",
	"noko.events.ack",
}

// The occurrence leaf, appended after generation serving: ordinal 100.
@(private, rodata)
OCCURRENCE_REFERENCE := [1]string {
	"noko.events.occurrence",
}
OCCURRENCE_BASE :: GENERATION_BASE + len(GENERATION_REFERENCE)

// Derived rerun and lineage, appended after the events entries.
@(private, rodata)
DERIVE_REFERENCE := [1]string {
	"noko.workflow.rerun",
}
@(private, rodata)
LINEAGE_REFERENCE := [1]string {
	"noko.session.lineage",
}
DERIVE_BASE :: EVENTS_BASE + 5
LINEAGE_BASE :: DERIVE_BASE + 1
// Installed loopback hosts and local continuation, appended last: 101 to 107.
// The order is authored here, apart from the table.
SERVE_BASE :: OCCURRENCE_BASE + 1
@(private, rodata)
SERVE_REFERENCE := [7]string {
	"noko.workflow.serve.session-diff",
	"noko.workflow.serve.runtime.events",
	"noko.workflow.serve.runtime.models",
	"noko.workflow.serve.control.cancel",
	"noko.workflow.serve.control.resume",
	"noko.workflow.serve.control.continue",
	"noko.workflow.continue",
}

// Managed loopback grants and hosts, appended after local continue: 108 to 112.
@(private, rodata)
MANAGED_REFERENCE := [5]string {
	"noko.service.key.issue",
	"noko.service.key.inspect",
	"noko.service.key.revoke",
	"noko.workflow.serve.managed.catalog",
	"noko.workflow.serve.managed.runtime",
}
MANAGED_BASE :: 108

// Local specialist delegation, appended last: 113 and 114.
@(private, rodata)
DELEGATION_REFERENCE := [2]string {
	"noko.specialist",
	"noko.drone",
}
DELEGATION_BASE :: 113

// Bounded offline worker placement, appended after delegation: 115 to 118.
@(private, rodata)
WORKER_REFERENCE := [4]string {
	"noko.worker.classify",
	"noko.worker.resume",
	"noko.worker.cancel",
	"noko.worker.inspect",
}
WORKER_BASE :: DELEGATION_BASE + len(DELEGATION_REFERENCE)

// Typed local work deliverables, appended after routine serving: ordinals 139 to 141.
@(private, rodata)
DELIVERABLE_REFERENCE := [3]string {
	"noko.work.deliverable-record",
	"noko.work.deliverable-list",
	"noko.work.deliverable-verify",
}
DELIVERABLE_BASE :: ROUTINE_BASE + len(ROUTINE_REFERENCE)

// Work hierarchy and prerequisite actions, appended after deliverables: 142 to 147.
@(private, rodata)
TREE_REFERENCE := [6]string {
	"noko.work.tree",
	"noko.work.dependencies",
	"noko.work.unlink",
	"noko.work.depend",
	"noko.work.undepend",
	"noko.work.unblock",
}
TREE_BASE :: DELIVERABLE_BASE + len(DELIVERABLE_REFERENCE)

// The workflow reconcile operation, appended last: ordinal 148.
WORKFLOW_RECONCILE_BASE :: TREE_BASE + len(TREE_REFERENCE)

@(private, rodata)
WORKFLOW_RECONCILE_REFERENCE := [1]string {
	"noko.workflow.reconcile",
}

// The service catalog commands at ordinals 149 and 150.
SERVICE_BASE :: WORKFLOW_RECONCILE_BASE + len(WORKFLOW_RECONCILE_REFERENCE)

@(private, rodata)
SERVICE_REFERENCE := [2]string {
	"noko.service.discover",
	"noko.service.serve",
}

KEY_LIST_BASE :: SERVICE_BASE + len(SERVICE_REFERENCE)

@(private, rodata)
KEY_LIST_REFERENCE := [1]string{"noko.service.key.list"}

@(private)
CLIENT_REFERENCE := [7]string{
	"noko.serve.client.enroll", "noko.serve.client.save", "noko.serve.client.list",
	"noko.serve.client.show", "noko.serve.client.use", "noko.serve.client.remove", "noko.serve.client.status",
}

@(test)
work_tree_entries_are_scoped_and_grant_only_edits :: proc(t: ^testing.T) {
	for id, i in TREE_REFERENCE {
		e, ok := lookup(id)
		testing.expectf(t, ok, "%s missing", id)
		testing.expect_value(t, int(e.op), TREE_BASE + i)
		testing.expect_value(t, e.group, Group.Work)
		edit := i >= 2
		testing.expect_value(t, e.grant, edit ? Grant.Store_Write : Grant.None)
		testing.expect_value(t, .Writes_Store in e.effect, edit)
		testing.expect(t, .Reads_Store in e.effect && !(.Launches in e.effect) && !(.Reads_Local in e.effect))
		testing.expect(t, strings.has_prefix(e.syntax, "noko work "))
		if edit {testing.expect(t, strings.contains(e.example, id) && strings.contains(e.example, "--write --expected"))}
	}
}

@(test)
worker_operations_are_appended_last_with_exact_effects :: proc(t: ^testing.T) {
	testing.expect_value(t, WORKER_BASE, 115)
	testing.expect_value(t, group_title(.Worker), "offline worker placement (private local batches and enrolled loopback peers; native header classification with no provider)")
	ops := [4]Operation{.Worker_Classify, .Worker_Resume, .Worker_Cancel, .Worker_Inspect}
	effects := [4]Effects {
		{.Reads_Local, .Writes_Store, .Launches},
		{.Reads_Store, .Writes_Store, .Launches},
		{.Reads_Store, .Writes_Store},
		{.Reads_Store},
	}
	grants := [4]Grant{.Store_Launch, .Store_Launch, .Store_Write, .None}
	for id, i in WORKER_REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, e.op, ops[i])
		testing.expect_value(t, int(e.op), WORKER_BASE + i)
		testing.expect_value(t, int(e.op), prefix_total() - AFTER_STORAGE - len(STORAGE_REFERENCE) - len(WORKER_REFERENCE) + i)
		by_index, aok := at(WORKER_BASE + i)
		testing.expect(t, aok && by_index == e)
		testing.expect_value(t, e.group, Group.Worker)
		testing.expect_value(t, e.effect, effects[i])
		testing.expect_value(t, e.grant, grants[i])
		testing.expect_value(t, e.result, Result.Json)
	}
	last, last_ok := at(118)
	testing.expect(t, last_ok && last.id == "noko.worker.inspect")
	testing.expect(t, strings.contains(last.effect_in, "--peer ID reads one enrolled peer and its lease"))
	testing.expect(t, strings.contains(last.condition, "separate scoped read grant on fd 3"))
	next, next_ok := at(119)
	testing.expect(t, next_ok && next.id == "noko.storage.put")
	former, former_ok := at(123)
	testing.expect(t, former_ok && former.id == "noko.storage.delete")
	appended, appended_ok := at(139)
	testing.expect(t, appended_ok && appended.id == DELIVERABLE_REFERENCE[0])
	reconcile, reconcile_ok := at(148)
	testing.expect(t, reconcile_ok && reconcile.id == WORKFLOW_RECONCILE_REFERENCE[0])
	discover, discover_ok := at(149)
	testing.expect(t, discover_ok && discover.id == SERVICE_REFERENCE[0])
	first_connector, first_connector_ok := at(159)
	testing.expect(t, first_connector_ok && first_connector.id == "noko.connector.google-service.projects.list")
	_, past := at(181)
	testing.expect(t, !past)
	_, past_next := at(182)
	testing.expect(t, !past_next)
	_, negative := at(-1)
	testing.expect(t, !negative)
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	for id in WORKER_REFERENCE {
		block: [4096]u8
		one, bok := render_operation(id, block[:])
		testing.expect(t, bok && strings.contains(string(out), string(one)))
		short, short_ok := render_operation(id, block[:len(one) - 1])
		testing.expect(t, !short_ok && len(short) == 0)
	}
}

// Later segments append behind worker placement, so its own ordinals and both
// of its neighbors stay exactly where they were.
@(test)
worker_operations_keep_their_ordinals_with_exact_effects :: proc(t: ^testing.T) {
	ordinals := [4]int{115, 116, 117, 118}
	ops := [4]Operation{.Worker_Classify, .Worker_Resume, .Worker_Cancel, .Worker_Inspect}
	for id, i in WORKER_REFERENCE {
		e, ok := at(ordinals[i])
		testing.expect(t, ok)
		testing.expect_value(t, e.id, id)
		testing.expect_value(t, e.op, ops[i])
		by_id, hit := lookup(id)
		testing.expect(t, hit && by_id == e)
	}
	before, before_ok := at(WORKER_BASE - 1)
	testing.expect(t, before_ok && before.id == DELEGATION_REFERENCE[len(DELEGATION_REFERENCE) - 1])
	after, after_ok := at(WORKER_BASE + len(WORKER_REFERENCE))
	testing.expect(t, after_ok && after.id == STORAGE_REFERENCE[0])
}

// Event reconciliation, appended after storage: ordinal 124.
@(private, rodata)
RECONCILE_REFERENCE := [1]string {
	"noko.events.reconcile",
}
RECONCILE_BASE :: STORAGE_BASE + len(STORAGE_REFERENCE)

// Verified local hook intake: ordinal 125.
@(private, rodata)
HOOK_REFERENCE := [1]string {
	"noko.hook.intake",
}
HOOK_BASE :: RECONCILE_BASE + len(RECONCILE_REFERENCE)

// The explicit persistent search index: ordinals 126 to 129.
@(private, rodata)
INDEX_REFERENCE := [4]string {
	"noko.search-index.rebuild",
	"noko.search-index.sync",
	"noko.search-index.status",
	"noko.search-index.query",
}
INDEX_BASE :: HOOK_BASE + len(HOOK_REFERENCE)

// Local routine registry, appended last: ordinals 130 to 138.
@(private, rodata)
ROUTINE_REFERENCE := [9]string {
	"noko.routine.create",
	"noko.routine.inspect",
	"noko.routine.list",
	"noko.routine.disable",
	"noko.routine.set-status",
	"noko.routine.set-overlap-policy",
	"noko.routine.complete",
	"noko.routine.delete",
	"noko.routine.serve",
}
ROUTINE_BASE :: INDEX_BASE + len(INDEX_REFERENCE)

// Everything appended behind the storage verbs.
AFTER_STORAGE :: len(RECONCILE_REFERENCE) + len(HOOK_REFERENCE) + len(INDEX_REFERENCE) + len(ROUTINE_REFERENCE) + len(DELIVERABLE_REFERENCE) + len(TREE_REFERENCE) + len(WORKFLOW_RECONCILE_REFERENCE) + len(SERVICE_REFERENCE) + len(KEY_LIST_REFERENCE) + len(CLIENT_REFERENCE)

@(test)
reconcile_operation_is_a_private_store_writer_after_workers :: proc(t: ^testing.T) {
	e, ok := lookup(RECONCILE_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, RECONCILE_BASE, 124)
	testing.expect_value(t, e.op, Operation.Events_Reconcile)
	testing.expect_value(t, int(e.op), RECONCILE_BASE)
	by_index, aok := at(124)
	testing.expect(t, aok && by_index == e)
	before, before_ok := at(RECONCILE_BASE - 1)
	testing.expect(t, before_ok && before.id == STORAGE_REFERENCE[len(STORAGE_REFERENCE) - 1])
	testing.expect_value(t, e.group, Group.Events)
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store})
	testing.expect_value(t, e.grant, Grant.Store_Write)
	testing.expect_value(t, e.result, Result.Json)
	testing.expect(t, strings.contains(e.syntax, "--sink SINK --revision R --action retry|quarantine"))
	testing.expect_value(t, e.limit, "one event per request; retry needs verified absence and no possible effect, quarantine seals a dead letter; an exact repeat returns the stored decision")
}

// The name records that intake closed the table when it was added. It now sits
// between reconciliation and the search index.
@(test)
hook_intake_is_one_loopback_leaf_appended_last :: proc(t: ^testing.T) {
	e, ok := lookup(HOOK_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, HOOK_BASE, 125)
	testing.expect_value(t, e.op, Operation.Hook_Intake)
	testing.expect_value(t, int(e.op), HOOK_BASE)
	by_index, aok := at(125)
	testing.expect(t, aok && by_index == e)
	next, next_ok := at(HOOK_BASE + len(HOOK_REFERENCE))
	testing.expect(t, next_ok && next.id == INDEX_REFERENCE[0])
	testing.expect_value(t, e.group, Group.Hook)
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store, .Listens})
	testing.expect_value(t, e.grant, Grant.Loopback)
	testing.expect_value(t, e.result, Result.Json)
	testing.expect(t, strings.has_prefix(e.syntax, "noko hook intake --once --store ROOT "))
	testing.expect(t, strings.contains(e.syntax, "--address 127.0.0.1"))
	testing.expect(t, strings.contains(e.condition, "registration on stdin") && strings.contains(e.condition, "never an argument"))
	testing.expect(t, strings.contains(e.offline, "noko hook intake --help"))
	testing.expect(t, strings.contains(e.effect_in, "127.0.0.1 only") && strings.contains(e.effect_in, "exactly one request"))
	testing.expect_value(t, e.limit, "header at most 8192 bytes, body at most 32768; skew 0 to 300 seconds; whole exchange at most 10 seconds; one reply with an empty body")
	buf: [4096]u8
	block, rendered := render_operation(HOOK_REFERENCE[0], buf[:])
	testing.expect(t, rendered && strings.has_prefix(string(block), "  noko.hook.intake  "))
	root: [ROOT_BUF_CAP]u8
	out, root_ok := render_root(root[:])
	testing.expect(t, root_ok)
	testing.expect(t, strings.contains(string(out), "\nverified local hook intake (one request on literal loopback"))
	testing.expect(t, strings.index(string(out), "noko.hook.intake  ") > strings.index(string(out), "noko.worker.inspect  "))
}

@(test)
routine_operations_are_appended_after_delegation_with_scoped_grants :: proc(t: ^testing.T) {
	testing.expect_value(t, ROUTINE_BASE, 130)
	// Delegation keeps its exact end; later segments sit between it and routine.
	testing.expect_value(t, DELEGATION_BASE + len(DELEGATION_REFERENCE), 115)
	testing.expect_value(t, group_title(.Routine), "local routine registry (records intent; active routines fire only under noko events serve --routine-store)")
	before, before_ok := at(ROUTINE_BASE - 1)
	testing.expect(t, before_ok && before.id == INDEX_REFERENCE[len(INDEX_REFERENCE) - 1])
	limits := [9]string {
		"N divides 60",
		"one record",
		"N is 1 to 1000",
		"active only",
		"completed is terminal",
		"caps only with queue or concurrent",
		"terminal until delete",
		"permanent",
		"one request, 60 seconds, 64 KiB response",
	}
	for id, i in ROUTINE_REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, int(e.op), ROUTINE_BASE + i)
		by_index, aok := at(ROUTINE_BASE + i)
		testing.expect(t, aok && by_index == e)
		testing.expect_value(t, e.group, Group.Routine)
		testing.expect_value(t, e.limit, limits[i])
		testing.expect(t, .Launches not_in e.effect && .Writes_Profile not_in e.effect)
		testing.expect(t, strings.has_prefix(e.syntax, "noko routine "))
		testing.expect(t, strings.contains(e.syntax, "--routine-store ROOT"))
		serve := id == "noko.routine.serve"
		read := id == "noko.routine.inspect" || id == "noko.routine.list"
		testing.expect_value(t, .Reads_Store in e.effect, true)
		testing.expect_value(t, .Listens in e.effect, serve)
		testing.expect_value(t, .Writes_Store in e.effect, !read)
		testing.expect_value(t, e.grant, serve ? Grant.Loopback : read ? Grant.None : Grant.Store_Write)
		testing.expect_value(t, e.result, serve ? Result.Stream : Result.Json)
		block: [4096]u8
		out, bok := render_operation(id, block[:])
		root: [ROOT_BUF_CAP]u8
		text, rok := render_root(root[:])
		testing.expect(t, bok && rok && strings.contains(string(text), string(out)))
		size := len(out)
		exact, eok := render_operation(id, block[:size])
		testing.expect(t, eok && len(exact) == size)
		short, sok := render_operation(id, block[:size - 1])
		testing.expect(t, !sok && len(short) == 0)
	}
}

@(test)
managed_entries_are_appended_without_launch :: proc(t: ^testing.T) {
	testing.expect_value(t, SERVE_BASE + len(SERVE_REFERENCE), MANAGED_BASE)
	testing.expect_value(t, group_title(.Managed), "managed loopback grants (expiring, revocable; local only)")
	results := [5]Result{.Line, .Json, .Line, .Stream, .Stream}
	for id, i in MANAGED_REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, int(e.op), MANAGED_BASE + i)
		by_index, aok := at(MANAGED_BASE + i)
		testing.expect(t, aok && by_index == e)
		testing.expect_value(t, e.group, Group.Managed)
		testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store, .Listens} if i >= 3 else Effects{.Reads_Store, .Writes_Store})
		testing.expect_value(t, e.grant, Grant.Loopback if i >= 3 else Grant.Store_Write)
		testing.expect_value(t, e.result, results[i])
	}
}

@(test)
delegation_entries_are_appended_private_store_writers :: proc(t: ^testing.T) {
	testing.expect_value(t, MANAGED_BASE + len(MANAGED_REFERENCE), DELEGATION_BASE)
	testing.expect_value(t, group_title(.Delegation), "local specialist delegation (one board and one topic policy directory, offline, no provider, never launches)")
	for id, i in DELEGATION_REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, int(e.op), DELEGATION_BASE + i)
		by_index, aok := at(DELEGATION_BASE + i)
		testing.expect(t, aok && by_index == e)
		testing.expect_value(t, e.group, Group.Delegation)
		testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store})
		testing.expect_value(t, e.grant, Grant.Store_Write)
		testing.expect_value(t, e.result, Result.Json)
		testing.expect(t, strings.contains(e.condition, "--profile local --target local"))
	}
	next_entry, hit := at(DELEGATION_BASE + len(DELEGATION_REFERENCE))
	testing.expect(t, hit && next_entry.id == WORKER_REFERENCE[0])
}

// Session events, appended after result export.
@(private, rodata)
HISTORY_REFERENCE := [1]string {
	"noko.session.events",
}

// Session comparison, appended last after session events.
@(private, rodata)
COMPARE_REFERENCE := [1]string {
	"noko.session.diff",
}

// Versioned durable memory, appended after Git finalization: ordinal 78.
@(private, rodata)
MEMORY_REFERENCE := [1]string {
	"noko.memory",
}
MEMORY_BASE :: GIT_FINALIZE_BASE + len(GIT_FINALIZE_REFERENCE)

// Local topic policy control and activity, appended after the lineage report: ordinal 98.
@(private, rodata)
TOPIC_REFERENCE := [1]string {
	"noko.topic",
}
TOPIC_BASE :: LINEAGE_BASE + len(LINEAGE_REFERENCE)

// Local object storage verbs in the order of the storagecli verb table, appended
// after worker placement: ordinals 119 to 123. The list is authored here, apart from the table.
@(private, rodata)
STORAGE_REFERENCE := [5]string {
	"noko.storage.put",
	"noko.storage.get",
	"noko.storage.head",
	"noko.storage.list",
	"noko.storage.delete",
}
STORAGE_BASE :: WORKER_BASE + len(WORKER_REFERENCE)

@(private)
total :: proc() -> int {
	return prefix_total() + len(CONNECTOR_REFERENCE)
}

@(private)
prefix_total :: proc() -> int {
	return REFERENCE_COUNT + len(KNOWLEDGE_REFERENCE) + len(SEARCH_REFERENCE) + len(DOCUMENT_REFERENCE) + len(RUNTIME_REFERENCE) + len(WORK_SERVICE_REFERENCE) + len(QUOTA_REFERENCE) + len(RESULT_REFERENCE) + len(HISTORY_REFERENCE) + len(COMPARE_REFERENCE) + len(GIT_FINALIZE_REFERENCE) + len(MEMORY_REFERENCE) + len(FAMILY_REFERENCE) + len(HANDOVER_REFERENCE) + len(EVENTS_REFERENCE) + len(DERIVE_REFERENCE) + len(LINEAGE_REFERENCE) + len(TOPIC_REFERENCE) + len(GENERATION_REFERENCE) + len(OCCURRENCE_REFERENCE) + len(SERVE_REFERENCE) + len(MANAGED_REFERENCE) + len(DELEGATION_REFERENCE) + len(WORKER_REFERENCE) + len(STORAGE_REFERENCE) + AFTER_STORAGE
}

@(test)
topic_operation_is_a_private_store_writer_without_launch_after_memory :: proc(t: ^testing.T) {
	e, ok := lookup(TOPIC_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, int(e.op), TOPIC_BASE)
	testing.expect_value(t, e.group, Group.Topic)
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store})
	testing.expect_value(t, e.grant, Grant.Store_Write)
	testing.expect(t, strings.contains(e.condition, "--profile local --target local --operation noko.topic.ACTION --write --expected R"))
	testing.expect(t, strings.contains(e.offline, "noko topic --help"))
	testing.expect_value(t, TOPIC_BASE + len(TOPIC_REFERENCE), GENERATION_BASE)
	testing.expect_value(t, int(e.op), TOPIC_BASE + len(TOPIC_REFERENCE) - 1)
	testing.expect_value(t, int(Operation.Memory), MEMORY_BASE)
	testing.expect_value(t, TOPIC_BASE, 98)
	testing.expect_value(t, int(e.op), LINEAGE_BASE + 1)
}

// Generation-controlled local serving, appended after the topic entry: ordinal 99.
@(private, rodata)
GENERATION_REFERENCE := [1]string {
	"noko.workflow.serve.generation",
}
GENERATION_BASE :: TOPIC_BASE + len(TOPIC_REFERENCE)

@(test)
generation_serving_is_a_loopback_read_only_host_appended_last :: proc(t: ^testing.T) {
	e, ok := lookup("noko.workflow.serve.generation")
	testing.expect(t, ok)
	testing.expect_value(t, int(e.op), GENERATION_BASE)
	testing.expect_value(t, int(e.op), 99)
	testing.expect_value(t, int(e.op), GENERATION_BASE + len(GENERATION_REFERENCE) - 1)
	testing.expect_value(t, int(e.op), int(Operation.Topic) + 1)
	testing.expect_value(t, e.group, Group.Generation)
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Listens})
	testing.expect_value(t, e.grant, Grant.Loopback)
	testing.expect_value(t, e.result, Result.Stream)
	testing.expect_value(t, e.syntax, "noko workflow serve --generation G --runtime N --store ROOT")
	testing.expect(t, strings.contains(e.offline, "noko workflow serve --generation --help"))
	// The one-shot runtime entry stays where it was.
	run, run_ok := lookup("noko.workflow.serve.runtime")
	testing.expect(t, run_ok && int(run.op) == RUNTIME_BASE)
}

@(test)
git_finalize_operations_are_appended_and_scoped :: proc(t: ^testing.T) {
	run, ok := lookup("noko.workflow.git-finalize")
	testing.expect(t, ok)
	testing.expect_value(t, int(run.op), GIT_FINALIZE_BASE)
	testing.expect_value(t, run.group, Group.Git_Final)
	testing.expect_value(t, run.effect, Effects{.Reads_Local, .Reads_Store, .Writes_Store})
	testing.expect_value(t, run.grant, Grant.Store_Write)
	testing.expect(t, strings.contains(run.syntax, "--authorize-local-repo PATH --ref REF --predecessor P --commit C"))
	status, sok := lookup("noko.workflow.git-finalize.status")
	testing.expect(t, sok)
	testing.expect_value(t, int(status.op), GIT_FINALIZE_BASE + 1)
	testing.expect_value(t, status.effect, Effects{.Reads_Store})
	testing.expect_value(t, status.grant, Grant.None)
	testing.expect_value(t, int(status.op), GIT_FINALIZE_BASE + len(GIT_FINALIZE_REFERENCE) - 1)
	testing.expect_value(t, int(status.op), 77)
	testing.expect_value(t, int(status.op) + 1, MEMORY_BASE)
	// The quota and durable run entries keep their ordinals.
	testing.expect_value(t, int(Operation.Ai_Quota), QUOTA_BASE)
	testing.expect_value(t, int(Operation.Workflow_Run_Durable), 6)
}

@(test)
quota_operation_is_offline_and_reads_stdin_only :: proc(t: ^testing.T) {
	e, ok := lookup("noko.ai.quota")
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Quota)
	testing.expect_value(t, e.effect, Effects{.Reads_Local})
	testing.expect_value(t, e.grant, Grant.None)
	testing.expect_value(t, e.result, Result.Json)
	testing.expect_value(t, int(e.op), QUOTA_BASE)
	testing.expect_value(t, int(e.op), QUOTA_BASE + len(QUOTA_REFERENCE) - 1)
	testing.expect_value(t, int(e.op), 72)
	testing.expect_value(t, e.syntax, "noko ai quota --route ROUTE --source SOURCE < RESPONSE")
	testing.expect(t, strings.contains(e.offline, "noko ai quota --help"))
	testing.expect(t, strings.contains(e.limit, "65536"))
	// The document projection never claims it.
	testing.expect_value(t, document_count(), len(DOCUMENT_REFERENCE))
	run, rok := lookup("noko.ai.run")
	testing.expect(t, rok && run.grant == .Launch && int(run.op) == 14)
	block: [4096]u8
	out, bok := render_operation("noko.ai.quota", block[:])
	root: [ROOT_BUF_CAP]u8
	text, rok2 := render_root(root[:])
	testing.expect(t, bok && rok2 && strings.contains(string(text), string(out)))
	testing.expect(t, strings.contains(string(text), "noko ai quota --help"))
}

@(private)
reference_id :: proc(i: int) -> string {
	offset := i
	for group in ([][]string{
		REFERENCE[:], LOCAL_REFERENCE[:], WORK_REFERENCE[:], CATALOG_REFERENCE[:],
		KNOWLEDGE_REFERENCE[:], SEARCH_REFERENCE[:], DOCUMENT_REFERENCE[:], RUNTIME_REFERENCE[:], WORK_SERVICE_REFERENCE[:], QUOTA_REFERENCE[:], RESULT_REFERENCE[:], HISTORY_REFERENCE[:], COMPARE_REFERENCE[:], GIT_FINALIZE_REFERENCE[:], MEMORY_REFERENCE[:], FAMILY_REFERENCE[:], HANDOVER_REFERENCE[:], EVENTS_REFERENCE[:], DERIVE_REFERENCE[:], LINEAGE_REFERENCE[:], TOPIC_REFERENCE[:], GENERATION_REFERENCE[:], OCCURRENCE_REFERENCE[:], SERVE_REFERENCE[:], MANAGED_REFERENCE[:], DELEGATION_REFERENCE[:], WORKER_REFERENCE[:], STORAGE_REFERENCE[:], RECONCILE_REFERENCE[:], HOOK_REFERENCE[:], INDEX_REFERENCE[:], ROUTINE_REFERENCE[:], DELIVERABLE_REFERENCE[:], TREE_REFERENCE[:], WORKFLOW_RECONCILE_REFERENCE[:], SERVICE_REFERENCE[:], KEY_LIST_REFERENCE[:], CLIENT_REFERENCE[:], CONNECTOR_REFERENCE[:],
	}) {
		if offset < len(group) {return group[offset]}
		offset -= len(group)
	}
	return ""
}

@(test)
search_operation_reads_stores_only :: proc(t: ^testing.T) {
	e, ok := lookup("noko.search")
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Search)
	testing.expect_value(t, e.effect, Effects{.Reads_Store})
	testing.expect_value(t, e.grant, Grant.None)
	testing.expect(t, strings.contains(e.syntax, "--board") && strings.contains(e.syntax, "--knowledge"))
	testing.expect(t, strings.contains(e.example, "--board-topic") && strings.contains(e.offline, "noko search --help"))
	testing.expect(t, strings.contains(e.limit, "local lexical"))
}

@(test)
knowledge_operations_are_honest_and_local :: proc(t: ^testing.T) {
	testing.expect_value(t, REFERENCE_COUNT + len(KNOWLEDGE_REFERENCE) + len(SEARCH_REFERENCE), DOCUMENT_BASE)
	for id in KNOWLEDGE_REFERENCE {
		e, ok := lookup(id)
		testing.expectf(t, ok, "%s missing", id)
		testing.expect_value(t, e.group, Group.Knowledge)
		testing.expect(t, .Launches not_in e.effect && .Listens not_in e.effect && .Writes_Profile not_in e.effect)
		writes := .Writes_Store in e.effect
		testing.expect_value(t, e.grant == .Store_Write, writes)
		testing.expect_value(t, writes, !(strings.contains(id, "show") || strings.contains(id, "export") || strings.contains(id, "list") || strings.contains(id, "find") || strings.contains(id, "read-attachment") || strings.contains(id, "related")))
		testing.expect(t, strings.contains(e.syntax, "SCOPE") && strings.contains(e.example, "--store"))
		// No entry promises chat, system, index, research or remote access.
		for bad in ([]string{"chat", "system", "research", "remote"}) {
			testing.expectf(t, !strings.contains(e.syntax, bad), "%s syntax mentions %s", id, bad)
		}
	}
}

@(test)
document_operations_are_a_catalog_projection :: proc(t: ^testing.T) {
	testing.expect_value(t, document_count(), len(DOCUMENT_REFERENCE))
	for i in 0 ..< document_count() {
		d, dok := catalog.at(i)
		e, ok := lookup(DOCUMENT_REFERENCE[i])
		testing.expect(t, dok && ok)
		testing.expect_value(t, e.id, d.id)
		testing.expect_value(t, e.syntax, d.syntax)
		testing.expect_value(t, e.example, d.example)
		testing.expect_value(t, e.effect_in, d.effect_in)
		testing.expect_value(t, e.condition, d.authorization)
		testing.expect_value(t, e.group, Group.Document)
		testing.expect_value(t, e.grant, Grant.Read_Directory)
		testing.expect_value(t, e.effect, Effects{.Reads_Local})
		testing.expect_value(t, int(e.op), DOCUMENT_BASE + i)
		block: [4096]u8
		out, bok := render_operation(e.id, block[:])
		testing.expect(t, bok)
		root: [ROOT_BUF_CAP]u8
		text, rok := render_root(root[:])
		testing.expect(t, rok && strings.contains(string(text), string(out)))
	}
	_, miss := render_operation("noko.document", nil)
	testing.expect(t, !miss)

}

REFERENCE_COUNT :: 19 + 9 + 13 + 15

// Written independently of clispec: the 14 verbs in descriptor order, then the host.
@(private, rodata)
CATALOG_REFERENCE := [15]string {
	"noko.workflow.catalog.init",
	"noko.workflow.catalog.import",
	"noko.workflow.catalog.update",
	"noko.workflow.catalog.restore",
	"noko.workflow.catalog.delete",
	"noko.workflow.catalog.list",
	"noko.workflow.catalog.versions",
	"noko.workflow.catalog.show",
	"noko.workflow.catalog.export",
	"noko.workflow.catalog.compare",
	"noko.workflow.catalog.receipt",
	"noko.workflow.catalog.inspect",
	"noko.workflow.catalog.validate",
	"noko.workflow.catalog.run",
	"noko.workflow.serve.catalog",
}

@(test)
reference_count_matches_parts :: proc(t: ^testing.T) {
	testing.expect_value(t, REFERENCE_COUNT, len(REFERENCE) + len(LOCAL_REFERENCE) + len(WORK_REFERENCE) + len(CATALOG_REFERENCE))
	testing.expect_value(t, count(), 181)
	testing.expect_value(t, prefix_total(), 159)
	testing.expect_value(t, total(), 181)
	testing.expect_value(t, DELIVERABLE_BASE, 139)
	testing.expect_value(t, int(Operation.Work_Deliverable_Record), DELIVERABLE_BASE)
	testing.expect_value(t, int(Operation.Work_Deliverable_Verify), DELIVERABLE_BASE + len(DELIVERABLE_REFERENCE) - 1)
	testing.expect_value(t, TREE_BASE, 142)
	testing.expect_value(t, int(Operation.Work_Tree), TREE_BASE)
	testing.expect_value(t, int(Operation.Work_Unblock), TREE_BASE + len(TREE_REFERENCE) - 1)
	testing.expect_value(t, int(Operation.Events_Reconcile), 124)
	testing.expect_value(t, int(Operation.Hook_Intake), 125)
	testing.expect_value(t, int(Operation.Search_Index_Rebuild), INDEX_BASE)
	testing.expect_value(t, int(Operation.Search_Index_Query), INDEX_BASE + len(INDEX_REFERENCE) - 1)
	testing.expect_value(t, INDEX_BASE, 126)
	testing.expect_value(t, int(Operation.Routine_Create), ROUTINE_BASE)
	testing.expect_value(t, int(Operation.Serve_Routine), ROUTINE_BASE + len(ROUTINE_REFERENCE) - 1)
	testing.expect_value(t, ROUTINE_BASE, 130)
	testing.expect_value(t, int(Operation.Storage_Put), STORAGE_BASE)
	testing.expect_value(t, int(Operation.Storage_Delete), STORAGE_BASE + len(STORAGE_REFERENCE) - 1)
	testing.expect_value(t, STORAGE_BASE, 119)
	testing.expect_value(t, int(Operation.Worker_Classify), WORKER_BASE)
	testing.expect_value(t, int(Operation.Worker_Resume), 116)
	testing.expect_value(t, int(Operation.Worker_Cancel), 117)
	testing.expect_value(t, int(Operation.Worker_Inspect), 118)
	testing.expect_value(t, int(Operation.Service_Key_Issue), 108)
	testing.expect_value(t, int(Operation.Service_Key_Inspect), 109)
	testing.expect_value(t, int(Operation.Service_Key_Revoke), 110)
	testing.expect_value(t, int(Operation.Serve_Managed_Catalog), 111)
	testing.expect_value(t, int(Operation.Serve_Managed_Runtime), 112)
	testing.expect_value(t, int(Operation.Specialist), 113)
	testing.expect_value(t, int(Operation.Drone), 114)
	testing.expect_value(t, int(Operation.Session_Lineage), 97)
	testing.expect_value(t, int(Operation.Serve_Session_Diff), SERVE_BASE)
	testing.expect_value(t, SERVE_BASE, 101)
	testing.expect_value(t, int(Operation.Workflow_Continue), 107)
	testing.expect_value(t, int(Operation.Events_Init), EVENTS_BASE)
	testing.expect_value(t, int(Operation.Events_Ack), EVENTS_BASE + len(EVENTS_REFERENCE) - 1)
	testing.expect_value(t, int(Operation.Topic), TOPIC_BASE)
	testing.expect_value(t, int(Operation.Serve_Generation), GENERATION_BASE)
	testing.expect_value(t, GENERATION_BASE, 99)
	testing.expect_value(t, int(Operation.Events_Occurrence), OCCURRENCE_BASE)
	testing.expect_value(t, OCCURRENCE_BASE, 100)
	testing.expect_value(t, count(), total())
	testing.expect_value(t, int(Operation.Workflow_Rerun), DERIVE_BASE)
	testing.expect_value(t, int(Operation.Session_Lineage), LINEAGE_BASE)
	testing.expect_value(t, int(Operation.Work_Assign), HANDOVER_BASE)
	testing.expect_value(t, int(Operation.Work_Handover_Show), HANDOVER_BASE + len(HANDOVER_REFERENCE) - 1)
	testing.expect_value(t, int(Operation.Workflow_Reconcile), WORKFLOW_RECONCILE_BASE)
	testing.expect_value(t, WORKFLOW_RECONCILE_BASE, TREE_BASE + len(TREE_REFERENCE))
	testing.expect_value(t, WORKFLOW_RECONCILE_BASE, 148)
	testing.expect_value(t, SERVICE_BASE, 149)
	testing.expect_value(t, int(Operation.Service_Discover), 149)
	testing.expect_value(t, int(Operation.Service_Serve), 150)
	testing.expect_value(t, int(Operation.Serve_Work), WORK_SERVICE_BASE)
	testing.expect_value(t, int(Operation.Session_Events), HISTORY_BASE)
	testing.expect_value(t, int(Operation.Session_Diff), COMPARE_BASE)
	testing.expect_value(t, int(Operation.Document_Detect), 68)
	testing.expect_value(t, int(Operation.Document_Convert), 69)
	testing.expect_value(t, int(Operation.Serve_Runtime), RUNTIME_BASE)
	testing.expect_value(t, int(Operation.Ai_Quota), QUOTA_BASE)
	testing.expect_value(t, int(Operation.Session_Result), RESULT_BASE)
	testing.expect_value(t, int(Operation.Memory), MEMORY_BASE)
}

@(test)
memory_operation_is_a_private_store_writer_without_launch :: proc(t: ^testing.T) {
	e, ok := lookup(MEMORY_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Memory)
	testing.expect_value(t, e.effect, Effects{.Reads_Local, .Reads_Store, .Writes_Store})
	testing.expect_value(t, e.grant, Grant.Store_Write)
	testing.expect(t, strings.contains(e.offline, "noko memory --help"))
	testing.expect_value(t, int(e.op), MEMORY_BASE + len(MEMORY_REFERENCE) - 1)
	testing.expect_value(t, int(e.op), 78)
	testing.expect_value(t, int(e.op), MEMORY_BASE)
}

@(test)
result_operation_is_an_explicit_read_only_export :: proc(t: ^testing.T) {
	e, ok := lookup(RESULT_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Export)
	testing.expect_value(t, e.effect, Effects{.Reads_Store})
	testing.expect_value(t, e.grant, Grant.None)
	testing.expect_value(t, e.syntax, "noko session result N --store ROOT")
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	text := string(out)
	testing.expect(t, strings.index(text, "noko.session.result  ") > strings.index(text, "noko.ai.quota  "))
}

@(test)
session_diff_is_a_read_only_store_comparison_after_every_earlier_id :: proc(t: ^testing.T) {
	e, ok := lookup(COMPARE_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Compare)
	testing.expect_value(t, e.effect, Effects{.Reads_Store})
	testing.expect_value(t, e.grant, Grant.None)
	testing.expect_value(t, e.syntax, "noko session diff LEFT RIGHT --store ROOT [--output json]")
	testing.expect_value(t, int(e.op), COMPARE_BASE)
	testing.expect_value(t, int(e.op), COMPARE_BASE + len(COMPARE_REFERENCE) - 1)
	testing.expect_value(t, int(e.op), 75)
	// The status operation and its exact text are unchanged.
	status, status_ok := lookup("noko.session.status")
	testing.expect(t, status_ok && status.syntax == "noko session status N --store ROOT [--output json]")
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	text := string(out)
	testing.expect(t, strings.contains(text, "\nlocal session comparison (two saved runs, read-only, one shared store lock; no launch, no write):\n  noko.session.diff  "))
	testing.expect(t, strings.index(text, "noko.session.diff  ") > strings.index(text, "noko.workflow.serve.runtime  "))
	testing.expect(t, strings.index(text, "noko.session.diff  ") > strings.index(text, "noko.session.events  "))
}

@(test)
family_operations_are_appended_after_git_finalization :: proc(t: ^testing.T) {
	testing.expect_value(t, int(Operation.Workflow_Run_Child), FAMILY_BASE)
	testing.expect_value(t, int(Operation.Session_Family), HANDOVER_BASE - 1)
	testing.expect_value(t, int(Operation.Work_Assign), HANDOVER_BASE)
	testing.expect_value(t, int(Operation.Work_Assign), 83)
	testing.expect_value(t, int(Operation.Memory), FAMILY_BASE - 1)
	testing.expect_value(t, int(Operation.Git_Finalize_Status), FAMILY_BASE - 2)
}

@(test)
family_operations_are_local_and_exact :: proc(t: ^testing.T) {
	for id, i in FAMILY_REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, e.group, Group.Family)
		testing.expect_value(t, int(e.op), FAMILY_BASE + i)
		testing.expect(t, .Launches not_in e.effect)
	}
	e, _ := lookup("noko.session.family")
	testing.expect_value(t, e.grant, Grant.None)
	testing.expect_value(t, e.effect, Effects{.Reads_Store})
	testing.expect_value(t, e.syntax, "noko session family N --store ROOT [--output json]")
	run, _ := lookup("noko.workflow.run-child")
	testing.expect_value(t, run.grant, Grant.Store_Write)
}

@(test)
reconcile_operation_is_a_store_write_without_launch :: proc(t: ^testing.T) {
	e, ok := lookup(WORKFLOW_RECONCILE_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Durable)
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store})
	testing.expect_value(t, e.grant, Grant.Store_Write)
	testing.expect_value(t, e.result, Result.Json)
	for flag in ([]string{"--revision REV", "--digest HEAD", "--operation OP", "--dispatch-revision D", "--dispatch-digest HASH", "--confirm-failure"}) {
		testing.expectf(t, strings.contains(e.syntax, flag), "%s missing", flag)
	}
	// The flags keep the exact order the parser requires.
	testing.expect(t, strings.index(e.syntax, "--revision") < strings.index(e.syntax, "--digest"))
	testing.expect(t, strings.index(e.syntax, "--dispatch-digest") < strings.index(e.syntax, "--confirm-failure"))
	testing.expect(t, strings.contains(e.offline, "noko workflow reconcile --help"))
	testing.expect_value(t, int(e.op), WORKFLOW_RECONCILE_BASE)
	testing.expect_value(t, int(e.op), prefix_total() - 1 - len(SERVICE_REFERENCE) - len(KEY_LIST_REFERENCE) - len(CLIENT_REFERENCE))
}

@(test)
runtime_operation_is_a_loopback_read_with_exact_text :: proc(t: ^testing.T) {
	e, ok := lookup(RUNTIME_REFERENCE[0])
	testing.expect(t, ok)
	testing.expect_value(t, e.group, Group.Runtime)
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Listens})
	testing.expect_value(t, e.grant, Grant.Loopback)
	testing.expect_value(t, e.syntax, "noko workflow serve --runtime N --store ROOT --once")
	testing.expect_value(t, group_title(.Runtime), "local workflow runtime (one loopback GraphQL read of one saved run; no launch, no write)")
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	text := string(out)
	testing.expect(t, strings.contains(text, "\nlocal workflow runtime (one loopback GraphQL read of one saved run; no launch, no write):\n  noko.workflow.serve.runtime  "))
	testing.expect(t, strings.contains(text, "\n  RUNTIME  N is the run id, ROOT a private store; token and bearer as for --catalog\n"))
	testing.expect(t, strings.contains(text, "noko workflow serve --catalog --help, noko workflow serve --runtime --help,\n"))
	// The runtime group follows the documents and the work list host follows the runtime.
	testing.expect(t, strings.index(text, "noko.workflow.serve.runtime  ") > strings.index(text, "noko.document.convert  "))
	// The work list host, appended at 71 with its own group, grant and exact text.
	w, wok := lookup(WORK_SERVICE_REFERENCE[0])
	testing.expect(t, wok)
	testing.expect_value(t, w.group, Group.Work_Service)
	testing.expect_value(t, w.effect, Effects{.Reads_Store, .Listens})
	testing.expect_value(t, w.grant, Grant.Loopback)
	testing.expect_value(t, w.result, Result.Stream)
	testing.expect_value(t, w.syntax, "noko work serve --store ROOT --topic TOPIC --once")
	testing.expect_value(t, group_title(.Work_Service), "local work list over loopback GraphQL")
	testing.expect(t, strings.contains(text, "\nlocal work list over loopback GraphQL:\n  noko.work.serve  "))
	testing.expect(t, strings.index(text, "noko.work.serve  ") > strings.index(text, "noko.workflow.serve.runtime  "))
	testing.expect(t, strings.index(text, "noko.workflow.reconcile  ") > strings.index(text, "noko.work.serve  "))
	testing.expect(t, strings.contains(text, "noko work --help, noko work serve --help,\n"))
	testing.expect(t, strings.contains(w.offline, "noko work list --store"))
	// The quota group is last, after the work list host.
	testing.expect(t, strings.index(text, "noko.ai.quota  ") > strings.index(text, "noko.work.serve  "))
}

// Each catalog entry is built from the shared descriptor of the same verb, so
// the registry cannot advertise a verb, syntax or right the parser lacks.
@(test)
catalog_entries_derive_from_the_shared_table :: proc(t: ^testing.T) {
	table := clispec.TABLE
	for verb in clispec.Verb {
		d := table[verb]
		e, ok := at(len(REFERENCE) + len(LOCAL_REFERENCE) + len(WORK_REFERENCE) + int(verb))
		testing.expect(t, ok)
		testing.expect_value(t, e.id, strings.concatenate({"noko.workflow.catalog.", d.name}, context.temp_allocator))
		testing.expect_value(t, e.syntax, strings.concatenate({clispec.PREFIX, d.usage}, context.temp_allocator))
		testing.expect_value(t, e.example, strings.concatenate({clispec.PREFIX, d.example}, context.temp_allocator))
		testing.expect_value(t, e.label, d.label)
		testing.expect_value(t, e.group, Group.Catalog)
		testing.expect(t, .Launches not_in e.effect && .Listens not_in e.effect)
		testing.expect_value(t, .Writes_Store in e.effect, d.writes)
		testing.expect_value(t, .Reads_Local in e.effect, d.file)
		testing.expect(t, strings.contains(e.condition, "CAT"))
		testing.expect_value(t, d.verb, verb)
		testing.expect(t, strings.has_prefix(d.usage, d.name))
		testing.expect(t, strings.has_prefix(d.example, d.name))
		// Only the delete verb names the Delete right.
		testing.expect_value(t, strings.contains(e.condition, "Delete"), verb == .Delete)
	}
	host, ok := lookup("noko.workflow.serve.catalog")
	testing.expect(t, ok && host.grant == .Loopback && .Listens in host.effect)
	testing.expect(t, strings.contains(host.syntax, "--catalog"))
	// Legacy file serving keeps its own entry and loses nothing.
	file_serve, found := lookup("noko.workflow.serve")
	testing.expect(t, found && !strings.contains(file_serve.syntax, "--catalog"))
}

// Profile selection reaches durable run, resume, model inspect and model set
// in place, under their existing stable IDs.
@(test)
durable_entries_show_both_selection_forms :: proc(t: ^testing.T) {
	for id in ([]string{"noko.workflow.run.durable", "noko.workflow.resume"}) {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect(t, strings.contains(e.syntax, "PGRANT") && strings.contains(e.syntax, "--allow-model"))
		testing.expect(t, strings.contains(e.example2, "--default-profile") && strings.contains(e.example2, "--profile claude"))
		testing.expect(t, !strings.contains(e.example2, "--model"))
	}
	set, ok := lookup("noko.workflow.model.set")
	testing.expect(t, ok && strings.contains(set.syntax, "--model NAME | --profile ID") && strings.contains(set.example2, "--profile codex"))
	_, ok = lookup("noko.workflow.model.inspect")
	testing.expect(t, ok)
}

// The catalog snapshot selector is additive on durable run and carries only
// the bound inputs on resume. Legacy file runs keep their entry and ID.
@(test)
durable_entries_show_the_snapshot_selector :: proc(t: ^testing.T) {
	run, run_ok := lookup("noko.workflow.run.durable")
	testing.expect(t, run_ok)
	testing.expect(t, strings.contains(run.syntax, "(FILE | --catalog-snapshot AUTHORITY/ID/SEQ [--param K=V ...] [--allow-dependency ID ...])"))
	testing.expect_value(t, strings.count(run.syntax, "--catalog-snapshot"), 1)
	resume, resume_ok := lookup("noko.workflow.resume")
	testing.expect(t, resume_ok)
	testing.expect(t, strings.has_suffix(resume.syntax, "PGRANT] [--param K=V ...] [--allow-dependency ID ...]"))
	testing.expect(t, !strings.contains(resume.syntax, "--catalog-snapshot"))
	plain, plain_ok := lookup("noko.workflow.run")
	testing.expect(t, plain_ok && !strings.contains(plain.syntax, "--catalog-snapshot"))
}

@(test)
local_operations_are_local_and_honest ::proc(t: ^testing.T) {
	for id in LOCAL_REFERENCE {
		e, ok := lookup(id)
		testing.expectf(t, ok, "%s missing", id)
		testing.expect_value(t, e.group, Group.Local)
		testing.expect(t, .Launches not_in e.effect && .Listens not_in e.effect && .Writes_Store not_in e.effect)
		writes := .Writes_Profile in e.effect
		testing.expect_value(t, e.grant == .Profile_Write, writes)
		testing.expect(t, writes == (id == "noko.config.init" || id == "noko.config.set"))
	}
	e, _ := lookup("noko.cli.version")
	testing.expect(t, strings.contains(e.syntax, "--version") && strings.contains(e.syntax, "noko version"))
}

@(private, rodata)
WORK_REFERENCE := [13]string {
	"noko.work.register",
	"noko.work.create",
	"noko.work.retitle",
	"noko.work.move",
	"noko.work.locate",
	"noko.work.unlocate",
	"noko.work.status",
	"noko.work.link",
	"noko.work.comment",
	"noko.work.promote",
	"noko.work.list",
	"noko.work.lanes",
	"noko.work.show",
}

@(test)
table_matches_reference :: proc(t: ^testing.T) {
	testing.expect_value(t, count(), total())
	for i in 0 ..< count() {
		e, ok := at(i)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, reference_id(i))
		testing.expect_value(t, e.index, i)
		testing.expect_value(t, int(e.op), min(i, 159))
		testing.expect(t, strings.has_prefix(e.id, ID_PREFIX))
		testing.expect(t, len(e.label) > 0 && len(e.syntax) > 0 && len(e.example) > 0)
		testing.expect(t, len(e.effect_in) > 0 && len(e.condition) > 0 && len(e.offline) > 0)
	}
}

@(test)
reference_is_distinct :: proc(t: ^testing.T) {
	n := total()
	for a in 0 ..< n {
		for b in a + 1 ..< n {
			testing.expect(t, reference_id(a) != reference_id(b))
		}
	}
}

@(test)
lookup_is_exact_and_unambiguous :: proc(t: ^testing.T) {
	for i in 0 ..< total() {
		id := reference_id(i)
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, id)
		testing.expect_value(t, e.index, i)
		testing.expect_value(t, int(e.op), min(i, 159))
		by_index, aok := at(i)
		testing.expect(t, aok && by_index == e)
		// Every proper prefix, truncation and case change misses.
		_, hit := lookup(id[:len(id) - 1])
		testing.expect(t, !hit)
		_, hit = lookup(id[len(ID_PREFIX):])
		testing.expect(t, !hit)
	}
	for key in ([]string{"", "noko", "noko.", "noko.workflow", "noko.workflow.", "noko.pdf", "NOKO.PDF.INFO", "noko.ai.run ", " noko.ai.run", "noko.workflow.run.durable.x", "noko.catalog.list", "noko.work", "noko.work.", "noko.work.edit", "NOKO.WORK.LIST", "preview a workflow topology", "noko.service", "noko.service.key", "noko.workflow.serve.managed", "noko.specialist.delegate", "noko.drone.cancel", "noko.worker", "noko.worker.", "noko.worker.__child", "noko.worker.child", "noko.events.reconcil", "noko.events.reconcile.retry", "noko.events.reconciles", "noko.hook", "noko.hook.", "noko.hook.intake ", "noko.hook.intake.once", "noko.hook.intakes", "NOKO.HOOK.INTAKE", "noko.search-index", "noko.search-index.", "noko.search-index.query ", "noko.routine", "noko.routine.", "noko.routine.serve ", "NOKO.ROUTINE.SERVE"}) {
		_, hit := lookup(key)
		testing.expectf(t, !hit, "%q must miss", key)
	}
}

@(test)
at_rejects_out_of_range :: proc(t: ^testing.T) {
	for i in ([]int{-1, -1000, count(), count() + 1, 1 << 40}) {
		e, ok := at(i)
		testing.expect(t, !ok)
		testing.expect_value(t, e.id, "")
	}
	// The former segment ends and both new endpoints still hit.
	ends := [?]int{118, 123, 138, 147, 148, 149, 150, 151, 158, 159, 180}
	names := [?]string{"noko.worker.inspect", "noko.storage.delete", "noko.routine.serve", "noko.work.unblock", "noko.workflow.reconcile", "noko.service.discover", "noko.service.serve", "noko.service.key.list", "noko.serve.client.status", "noko.connector.google-service.projects.list", "noko.connector.google-service.billing.unlink"}
	for n, i in ends {
		e, ok := at(n)
		testing.expect(t, ok)
		testing.expect_value(t, e.id, names[i])
	}
}

@(test)
grants_match_effects :: proc(t: ^testing.T) {
	for i in 0 ..< count() {
		e, _ := at(i)
		if .Launches in e.effect {
			testing.expect(t, e.grant == .Launch || e.grant == .Store_Launch || e.grant == .Loopback_Store_Launch)
		}
		// The catalog loopback host may carry author and delete fields, so its
		// Listens grant outranks the plain store-write grant.
		if e.op == .Connector {
			testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store, .Network})
			testing.expect_value(t, e.grant, Grant.Connector_Operation)
			testing.expect_value(t, e.grant_text, e.id[len("noko.connector.google-service."):])
		} else {
			testing.expect_value(t, e.grant_text, "")
			if .Writes_Store in e.effect && .Launches not_in e.effect && .Listens not_in e.effect {
				testing.expect_value(t, e.grant, Grant.Store_Write)
			}
		}
		if .Listens in e.effect {
			want := Grant.Loopback
			if .Launches in e.effect {
				want = .Loopback_Store_Launch
			} else if .Writes_Store in e.effect && int(e.op) >= SERVE_BASE && int(e.op) < MANAGED_BASE {
				// Managed hosts write only grant state and keep the plain loopback grant.
				want = .Loopback_Write
			}
			testing.expect_value(t, e.grant, want)
		}
		if e.grant == .None {
			testing.expect(t, card(e.effect & Effects{.Launches, .Writes_Store, .Listens}) == 0)
		}
	}
}

@(test)
render_fits_exactly_and_fails_one_byte_short :: proc(t: ^testing.T) {
	size := root_size()
	testing.expectf(t, size > 65536 && size <= 131072, "root index is %d bytes, outside (65536, 131072]", size)
	buf := make([]u8, size + 8)
	defer delete(buf)
	out, ok := render_root(buf[:size])
	testing.expect(t, ok)
	testing.expect_value(t, len(out), size)
	text := string(out)
	// Table order, one block per ID, each ID listed exactly once.
	at_pos := 0
	for i in 0 ..< total() {
		id := reference_id(i)
		line := strings.concatenate({"\n  ", id, "  "}, context.temp_allocator)
		first := strings.index(text[at_pos:], line)
		testing.expectf(t, first >= 0, "%s missing or out of order", id)
		if first < 0 {
			return
		}
		at_pos += first + len(line)
		testing.expect_value(t, strings.count(text, line), 1)
	}
	testing.expect(t, strings.has_suffix(text, "\n"))
	testing.expect(t, strings.contains(text, "--help | noko -h"))
	for i in 0 ..< size {
		short, ok_short := render_root(buf[:i])
		testing.expect(t, !ok_short)
		testing.expect_value(t, len(short), 0)
	}
	short, ok_short := render_root(nil)
	testing.expect(t, !ok_short)
	testing.expect_value(t, len(short), 0)
	// Rendering is deterministic and ignores storage beyond the text.
	again, ok_again := render_root(buf)
	testing.expect(t, ok_again)
	testing.expect_value(t, string(again), text)
}

@(test)
render_has_no_machine_paths :: proc(t: ^testing.T) {
	buf: [ROOT_BUF_CAP]u8
	out, ok := render_root(buf[:])
	testing.expect(t, ok)
	text := string(out)
	for bad in ([]string{"/Users", "/Volumes", "/tmp", "/private", "~/"}) {
		testing.expectf(t, !strings.contains(text, bad), "%q leaked", bad)
	}
	for e in ([]string{"workflow.run.durable"}) {
		testing.expect(t, strings.contains(text, e))
	}
}

// Asserted against an independent literal, not against itself.
@(test)
root_buffer_capacity_is_fixed :: proc(t: ^testing.T) {
	testing.expect_value(t, ROOT_BUF_CAP, 131072)
}

// A caller still holding the earlier 64 KiB destination is refused outright:
// no bytes are published, so a truncated index can never be mistaken for help.
@(test)
earlier_root_capacity_is_rejected_without_partial_text :: proc(t: ^testing.T) {
	old := make([]u8, 65536)
	defer delete(old)
	rejected, old_ok := render_root(old)
	testing.expect(t, !old_ok)
	testing.expect_value(t, len(rejected), 0)

	size := root_size()
	exact := make([]u8, size)
	defer delete(exact)
	full := make([]u8, 131072)
	defer delete(full)
	exact_out, exact_ok := render_root(exact)
	full_out, full_ok := render_root(full)
	testing.expect(t, exact_ok && full_ok)
	testing.expect_value(t, len(exact_out), size)
	testing.expect_value(t, len(full_out), size)
	testing.expect(t, string(exact_out) == string(full_out), "exact and full capacity renders differ")
}

@(test)
project_rejects_unsupported_descriptors :: proc(t: ^testing.T) {
	good, found := catalog.at(0)
	testing.expect(t, found)
	_, ok := project_descriptor(.Document_Detect, good)
	testing.expect(t, ok)
	bad := good
	bad.scopes = {.Read_Private_Directory, .Write_Private_Directory}
	_, ok = project_descriptor(.Document_Detect, bad)
	testing.expect(t, !ok)
	bad = good
	bad.scopes = {}
	_, ok = project_descriptor(.Document_Detect, bad)
	testing.expect(t, !ok)
	bad = good
	bad.effect = {.Reads_Local, .Network}
	_, ok = project_descriptor(.Document_Detect, bad)
	testing.expect(t, !ok)
	bad = good
	bad.effect = {}
	_, ok = project_descriptor(.Document_Detect, bad)
	testing.expect(t, !ok)
}

// Written independently of clispec, so a drifting table fails here.
@(test)
catalog_compare_discovery_names_each_side_input :: proc(t: ^testing.T) {
	e, ok := lookup("noko.workflow.catalog.compare")
	testing.expect(t, ok)
	testing.expect_value(t, e.syntax, "noko workflow catalog compare ID SNAPSHOT SNAPSHOT [--left-param K=V ...] [--right-param K=V ...] [--left-allow-dependency ID ...] [--right-allow-dependency ID ...]")
	testing.expect(t, strings.contains(e.limit, "64 params and 64 dependencies per side"))
	testing.expect(t, .Launches not_in e.effect && .Writes_Store not_in e.effect)
	show, shown := lookup("noko.workflow.catalog.show")
	testing.expect(t, shown && !strings.contains(show.syntax, "--left"))
	// The runtime read stays discoverable with its sessionStatus-only limit.
	runtime, found := lookup("noko.workflow.serve.runtime")
	testing.expect(t, found && strings.contains(runtime.condition, "sessionStatus only"))
}

@(test)
events_leaves_are_offline_store_operations_after_every_earlier_id :: proc(t: ^testing.T) {
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	text := string(out)
	testing.expect(t, strings.contains(text, "\nlocal event ledger (one explicit private store; offline, explicit requests only, no schedule, network or run state):\n  noko.events.init  "))
	ids: [len(EVENTS_REFERENCE) + len(OCCURRENCE_REFERENCE) + len(RECONCILE_REFERENCE)]string
	copy(ids[:], EVENTS_REFERENCE[:])
	copy(ids[len(EVENTS_REFERENCE):], OCCURRENCE_REFERENCE[:])
	copy(ids[len(EVENTS_REFERENCE) + len(OCCURRENCE_REFERENCE):], RECONCILE_REFERENCE[:])
	ordinals := [len(EVENTS_REFERENCE) + len(OCCURRENCE_REFERENCE) + len(RECONCILE_REFERENCE)]int{91, 92, 93, 94, 95, 100, 124}
	for id, i in ids {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, e.group, Group.Events)
		testing.expect_value(t, int(e.op), ordinals[i])
		testing.expect(t, .Launches not_in e.effect && .Listens not_in e.effect && .Writes_Profile not_in e.effect)
		testing.expect(t, strings.has_prefix(e.syntax, "noko events "))
		testing.expect(t, strings.contains(e.syntax, "--store ROOT") && strings.contains(e.syntax, "--instance ID"))
		testing.expect_value(t, id == "noko.events.occurrence", strings.contains(e.example2, "--accept"))
		// Only replay is read only. Every other leaf names the store write grant.
		testing.expect_value(t, e.grant == .Store_Write, id != "noko.events.replay")
		testing.expect_value(t, .Writes_Store in e.effect, id != "noko.events.replay")
		testing.expect(t, strings.index(text, id) > strings.index(text, "noko.session.diff  "))
		// No leaf advertises a schedule, a webhook, a network sink or a run input.
		for bad in ([]string{"webhook", "schedule", "http", "socket", "daemon"}) {
			testing.expectf(t, !strings.contains(e.syntax, bad) && !strings.contains(e.effect_in, bad), "%s mentions %s", id, bad)
		}
	}
}

// The window overlay extends only durable run and resume. Every other entry
// passes through unchanged and the stable IDs and ordinals stay put.
@(test)
window_overlay_extends_only_run_and_resume :: proc(t: ^testing.T) {
	for i in 0 ..< prefix_total() {
		op := Operation(i)
		if op >= .Document_Detect && op <= .Document_Convert {
			continue
		}
		base := TABLE[op]
		got := with_window(base)
		extended := op == .Workflow_Run_Durable || op == .Workflow_Resume
		testing.expectf(t, (got != base) == extended, "%s overlay", base.id)
		testing.expect_value(t, got.op, base.op)
		testing.expect_value(t, got.id, base.id)
		testing.expect_value(t, got.group, base.group)
		testing.expect_value(t, got.effect, base.effect)
		testing.expect_value(t, got.grant, base.grant)
	}
	testing.expect_value(t, int(Operation.Workflow_Run_Durable), 6)
	testing.expect_value(t, int(Operation.Memory), 78)
}

@(test)
window_overlay_states_usage_ownership_and_limits :: proc(t: ^testing.T) {
	run := with_window(TABLE[.Workflow_Run_Durable])
	resume := with_window(TABLE[.Workflow_Resume])
	// Existing forms stay, with the flag only right after --run-id N.
	testing.expect(t, strings.contains(run.syntax, RUN_DURABLE_SYNTAX))
	testing.expect(t, strings.contains(run.syntax, "--run-id N --durable-window [--max-steps N] [--deadline-ms MS] [GRANT] FILE"))
	testing.expect(t, strings.contains(resume.syntax, RESUME_SYNTAX))
	testing.expect(t, strings.contains(resume.syntax, "--run-id N --durable-window [GRANT]"))
	testing.expect(t, strings.contains(run.example, "--run-id 7 --durable-window GRANT"))
	testing.expect(t, strings.contains(resume.example, "--run-id 7 --durable-window GRANT"))
	testing.expect_value(t, run.example2, TABLE[.Workflow_Run_Durable].example2)
	testing.expect_value(t, resume.example2, TABLE[.Workflow_Resume].example2)
	for e in ([]Entry{run, resume}) {
		testing.expect(t, strings.contains(e.condition, "never PGRANT"))
		testing.expect(t, strings.contains(e.condition, "status and cancel by ID take no flag and never launch"))
		testing.expect(t, strings.contains(e.condition, "once, and only on run or resume"))
		testing.expect(t, strings.contains(e.limit, "run id N is a positive decimal"))
	}
	testing.expect(t, strings.contains(run.limit, "0 to 254 items") && strings.contains(run.limit, "capacity 1 or 2") && strings.contains(run.limit, "4096 bytes per item") && strings.contains(run.limit, "1 MiB"))
	testing.expect(t, strings.contains(resume.limit, "no FILE or overrides") && strings.contains(resume.limit, "reopens the pinned source by ID"))
	testing.expect(t, strings.contains(resume.condition, "fresh matching single GRANT"))
	// Status and cancel never gain the flag.
	for id in ([]string{"noko.workflow.status", "noko.workflow.cancel"}) {
		e, ok := lookup(id)
		testing.expect(t, ok && !strings.contains(e.syntax, "--durable-window") && !strings.contains(e.example, "--durable-window"))
	}
}

// Every build lists the flag in the registry, the rendered index and the
// operation block.
@(test)
window_discovery_is_always_listed :: proc(t: ^testing.T) {
	buf: [ROOT_BUF_CAP]u8
	out, ok := render_root(buf[:])
	testing.expect(t, ok)
	testing.expect(t, strings.contains(string(out), "--durable-window"))
	for id in ([]string{"noko.workflow.run.durable", "noko.workflow.resume"}) {
		e, found := lookup(id)
		testing.expect(t, found)
		testing.expect(t, strings.contains(e.syntax, "--durable-window"))
		block, block_ok := render_operation(id, buf[:])
		testing.expect(t, block_ok)
		testing.expect(t, strings.contains(string(block), "--durable-window"))
	}
}

// Written apart from the table. The argv equals the storagecli help lines.
@(private)
STORAGE_COMMON :: "--dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B"

@(test)
storage_verbs_are_exact_local_entries_after_topic ::proc(t: ^testing.T) {
	testing.expect_value(t, len(STORAGE_REFERENCE), 5)
	testing.expect_value(t, STORAGE_BASE + len(STORAGE_REFERENCE), prefix_total() - AFTER_STORAGE)
	testing.expect_value(t, int(Operation.Worker_Inspect) + 1, int(Operation.Storage_Put))
	testing.expect_value(t, int(Operation.Storage_Delete) + 1, int(Operation.Events_Reconcile))
	want_syntax := [5]string {
		"noko storage put " + STORAGE_COMMON + " --key K < BODY",
		"noko storage get " + STORAGE_COMMON + " --key K",
		"noko storage head " + STORAGE_COMMON + " --key K",
		"noko storage list " + STORAGE_COMMON + " --prefix P [--limit N] [--cursor C]",
		"noko storage delete " + STORAGE_COMMON + " --key K",
	}
	want_effect := [5]Effects {
		{.Reads_Local, .Reads_Store, .Writes_Store},
		{.Reads_Store},
		{.Reads_Store},
		{.Reads_Store},
		{.Reads_Store, .Writes_Store},
	}
	want_grant := [5]Grant{.Store_Write, .Store_Read, .Store_Read, .Store_Read, .Store_Write}
	want_need := [5]string{"the write effect on KEY", "the read effect on KEY", "the metadata effect on KEY", "the enumerate effect on a P", "the remove effect on KEY"}
	for id, i in STORAGE_REFERENCE {
		e, ok := lookup(id)
		testing.expect(t, ok)
		testing.expect_value(t, int(e.op), STORAGE_BASE + i)
		testing.expect_value(t, e.group, Group.Storage)
		testing.expect_value(t, e.syntax, want_syntax[i])
		testing.expect_value(t, e.effect, want_effect[i])
		testing.expect_value(t, e.grant, want_grant[i])
		verb := id[len("noko.storage."):]
		testing.expect(t, strings.has_prefix(e.example, strings.concatenate({"noko storage ", verb, " --dir-fd "}, context.temp_allocator)))
		testing.expect(t, strings.contains(e.offline, strings.concatenate({"noko storage ", verb, " --help"}, context.temp_allocator)))
		// Authority is complete: both descriptors, the grant contents, revocation and the exact effect.
		testing.expect(t, strings.contains(e.condition, "private DIR on --dir-fd") && strings.contains(e.condition, "grant frame on --grant-fd"))
		testing.expect(t, strings.contains(e.condition, "owner, generation, bucket, prefix, verbs, byte ceiling and deadline"))
		testing.expect(t, strings.contains(e.condition, "end of stream or expiry revokes"))
		testing.expect(t, strings.contains(e.condition, want_need[i]))
		testing.expect(t, strings.contains(e.effect_in, "live S3 stays off"))
		// Nothing launches, listens, reaches a network or touches a profile.
		testing.expect(t, .Launches not_in e.effect && .Listens not_in e.effect && .Network not_in e.effect && .Writes_Profile not_in e.effect && .Reads_Profile not_in e.effect)
		// No override, credential, transport or live S3 option or word is offered.
		for bad in ([]string{"--endpoint", "--credential", "--access-key", "--secret", "--token", "--region", "--proxy", "--url", "--tls", "--redirect", "--retry", "--s3", "--store", "http", "env", "PATH"}) {
			for text in ([]string{e.syntax, e.example, e.example2, e.condition, e.effect_in, e.limit, e.offline}) {
				testing.expectf(t, !strings.contains(text, bad), "%s mentions %q", id, bad)
			}
		}
		// Only the verb's own option set appears.
		allowed: map[string]bool
		allowed.allocator = context.temp_allocator
		for flag in ([]string{"--dir-fd", "--grant-fd", "--attempt", "--owner", "--generation", "--bucket"}) {
			allowed[flag] = true
		}
		if id == "noko.storage.list" {
			for flag in ([]string{"--prefix", "--limit", "--cursor"}) {
				allowed[flag] = true
			}
		} else {
			allowed["--key"] = true
		}
		for text in ([]string{e.syntax, e.example, e.example2}) {
			for word in strings.fields(text, context.temp_allocator) {
				if strings.has_prefix(word, "--") {
					testing.expectf(t, word in allowed, "%s uses %q", id, word)
				}
			}
		}
		// Writes carry the store write grant and reads never claim it.
		testing.expect_value(t, e.grant == .Store_Write, .Writes_Store in e.effect)
		testing.expect_value(t, len(e.example2) > 0, id == "noko.storage.list")
		testing.expect_value(t, strings.contains(e.syntax, "--prefix"), id == "noko.storage.list")
		testing.expect_value(t, strings.contains(e.syntax, "--key K"), id != "noko.storage.list")
		// The block is the same text in the root index and needs its whole size.
		block: [4096]u8
		out, bok := render_operation(id, block[:])
		testing.expect(t, bok && len(out) > 0)
		_, small := render_operation(id, block[:len(out) - 1])
		testing.expect(t, !small)
	}
	get, _ := lookup("noko.storage.get")
	testing.expect_value(t, get.result, Result.Stream)
	list, _ := lookup("noko.storage.list")
	testing.expect_value(t, list.result, Result.Report)
	testing.expect(t, strings.contains(list.limit, "limit 1 to 100") && strings.contains(list.limit, "4096 entries and 64 MiB"))
	// Near misses and unrelated names do not name a storage verb.
	for key in ([]string{"noko.storage", "noko.storage.", "noko.storage.put ", "noko.storage.PUT", "noko.storage.puts", "noko.storage.s3", "noko.storage.list.next", "noko.s3.put", "noko.object.put"}) {
		_, hit := lookup(key)
		testing.expectf(t, !hit, "%q must miss", key)
	}
	testing.expect_value(t, group_title(.Storage), "local object storage (one private directory and one grant descriptor per process; no server, no credentials, live S3 stays off)")
	buf: [ROOT_BUF_CAP]u8
	out, ok := render_root(buf[:])
	testing.expect(t, ok)
	text := string(out)
	testing.expect(t, strings.contains(text, "\nlocal object storage (one private directory and one grant descriptor per process; no server, no credentials, live S3 stays off):\n  noko.storage.put  "))
	testing.expect(t, strings.index(text, "noko.storage.put  ") > strings.index(text, "noko.topic  "))
	testing.expect(t, strings.has_suffix(text, "noko workflow serve --managed --help, noko storage --help\n"))
	testing.expect(t, !strings.contains(text, "noko storage s3") && !strings.contains(text, "--s3"))
}

@(test)
ai_run_lists_every_http_provider_and_the_complete_http_usage :: proc(t: ^testing.T) {
	e, ok := lookup("noko.ai.run")
	testing.expect(t, ok)
	testing.expect_value(t, int(e.op), 14)
	testing.expect_value(t, e.effect, Effects{.Launches, .Network})
	testing.expect_value(t, e.grant, Grant.Launch)
	// The one HTTP usage line, whole and last, after the two earlier forms.
	HTTP_USAGE :: "noko ai run --authorize-launch --http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID --endpoint BASE --grant-endpoint BASE --credential-fd FD [--revoke-fd FD] --prompt-stdin"
	testing.expect(t, strings.has_suffix(e.syntax, " | " + HTTP_USAGE))
	testing.expect_value(t, strings.count(e.syntax, "noko ai run --authorize-launch"), 3)
	testing.expect(t, strings.has_prefix(e.syntax, "noko ai run --authorize-launch --claude ABS --workdir ABS --home ABS [--model NAME] --prompt-stdin | noko ai run --authorize-launch --protocol PROFILE"))
	// All five providers are named exactly once in the condition.
	for provider in ([]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}) {
		testing.expectf(t, strings.count(e.condition, provider) == 1, "%s listed %d times", provider, strings.count(e.condition, provider))
	}
	testing.expect(t, strings.contains(e.condition, "PROVIDER is cursor-api, openai, anthropic, gemini or openrouter with its own exact provider, model and endpoint grant and a private credential pipe (a public base sends over the internet)"))
	testing.expect(t, strings.contains(e.effect_in, "for --http, sends one request to the one granted endpoint"))
	buf: [ROOT_BUF_CAP]u8
	out, rok := render_root(buf[:])
	testing.expect(t, rok)
	testing.expect(t, strings.contains(string(out), HTTP_USAGE))
}

@(test)
service_catalog_operations_remain_read_only :: proc(t: ^testing.T) {
	reconcile, rok := at(148)
	testing.expect(t, rok && reconcile.id == WORKFLOW_RECONCILE_REFERENCE[0])
	first_connector, first_connector_ok := at(159)
	testing.expect(t, first_connector_ok && first_connector.id == "noko.connector.google-service.projects.list")
	_, past := at(181)
	testing.expect(t, !past)
	testing.expect_value(t, group_title(.Service), "local service catalog (read-only declarations and availability; never launches or writes)")
	root: [ROOT_BUF_CAP]u8
	text, text_ok := render_root(root[:])
	testing.expect(t, text_ok)
	after := strings.index(string(text), "\n  noko.workflow.reconcile  ")
	testing.expect(t, after >= 0)
	for id, i in SERVICE_REFERENCE {
		e, ok := lookup(id)
		testing.expectf(t, ok, "%s missing", id)
		by_index, aok := at(SERVICE_BASE + i)
		testing.expect(t, aok && by_index == e)
		testing.expect_value(t, int(e.op), SERVICE_BASE + i)
		testing.expect_value(t, e.group, Group.Service)
		testing.expect(t, !(.Launches in e.effect) && !(.Writes_Store in e.effect) && !(.Network in e.effect))
		testing.expect_value(t, .Listens in e.effect, i == 1)
		line := strings.concatenate({"\n  ", id, "  "}, context.temp_allocator)
		testing.expect(t, strings.index(string(text), line) > after)
		block: [8192]u8
		out, bok := render_operation(id, block[:])
		testing.expect(t, bok && len(out) > 0)
		exact, eok := render_operation(id, block[:len(out)])
		testing.expect(t, eok && len(exact) == len(out))
		short, sok := render_operation(id, block[:len(out) - 1])
		testing.expect(t, !sok && len(short) == 0)
	}
	discover, _ := lookup(SERVICE_REFERENCE[0])
	testing.expect_value(t, discover.effect, Effects{.Reads_Local})
	testing.expect_value(t, discover.grant, Grant.None)
	testing.expect_value(t, discover.result, Result.Json)
	testing.expect_value(t, discover.syntax, "noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]")
	testing.expect_value(t, discover.example, `noko service discover --profile inspect`)
	testing.expect_value(t, discover.example2, `noko service discover --root "$DIR" --profile reader --scope discover --scope read --executable-only`)
	testing.expect_value(t, discover.offline, "itself")
	testing.expect_value(t, discover.limit, "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total")
	serve, _ := lookup(SERVICE_REFERENCE[1])
	testing.expect_value(t, serve.effect, Effects{.Reads_Local, .Listens})
	testing.expect_value(t, serve.grant, Grant.Loopback)
	testing.expect_value(t, serve.result, Result.Stream)
	testing.expect_value(t, serve.syntax, "noko service serve --once --root DIR --profile inspect|reader")
	testing.expect_value(t, serve.example, `noko service serve --once --root "$DIR" --profile inspect < "$TOKEN"`)
	testing.expect_value(t, serve.example2, "")
	testing.expect_value(t, serve.offline, `noko service discover --root "$DIR" --profile inspect`)
	testing.expect_value(t, serve.limit, "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response")
	for key in ([]string{"noko.service", "noko.service.", "noko.service.discover ", "noko.service.serve ", "NOKO.SERVICE.DISCOVER", "NOKO.SERVICE.SERVE"}) {
		_, hit := lookup(key)
		testing.expectf(t, !hit, "%q must miss", key)
	}
}

@(test)
managed_key_list_stays_at_151 :: proc(t: ^testing.T) {
	e, ok := lookup(KEY_LIST_REFERENCE[0])
	indexed, iok := at(151)
	testing.expect(t, ok && iok && indexed == e)
	testing.expect_value(t, KEY_LIST_BASE, 151)
	testing.expect_value(t, e.op, Operation.Service_Key_List)
	testing.expect_value(t, e.group, Group.Managed)
	testing.expect_value(t, e.label, "list managed grants without tokens")
	testing.expect_value(t, e.syntax, "noko service key list --keys DIR")
	testing.expect_value(t, e.example, `noko service key list --keys "$KEYS"`)
	testing.expect_value(t, e.example2, "")
	testing.expect_value(t, e.effect, Effects{.Reads_Store, .Writes_Store})
	testing.expect_value(t, e.effect_in, "reads all grants and records the observed time")
	testing.expect_value(t, e.condition, "private initialized DIR")
	testing.expect_value(t, e.grant, Grant.Store_Write)
	testing.expect_value(t, e.offline, "noko service key list --help")
	testing.expect_value(t, e.limit, "4096 grants")
	testing.expect_value(t, e.result, Result.Json)
	for key in ([]string{"noko.service.key.list ", "NOKO.SERVICE.KEY.LIST"}) {
		_, hit := lookup(key)
		testing.expect(t, !hit)
	}
}

@(test)
managed_client_follows_the_registry_prefix :: proc(t: ^testing.T) {
	effects := [7]Effects{
		{.Reads_Profile, .Writes_Profile, .Network}, {.Reads_Profile, .Writes_Profile},
		{.Reads_Profile}, {.Reads_Profile}, {.Reads_Profile, .Writes_Profile},
		{.Reads_Profile, .Writes_Profile}, {.Reads_Profile, .Network},
	}
	grants := [7]Grant{.Profile_Write, .Profile_Write, .None, .None, .Profile_Write, .Profile_Write, .Loopback}
	for id, i in CLIENT_REFERENCE {
		entry, found := lookup(id)
		indexed, at_ok := at(152 + i)
		testing.expect(t, found && at_ok && entry == indexed && int(entry.op) == 152+i)
		testing.expect(t, entry.group == .Managed && entry.effect == effects[i] &&
			entry.grant == grants[i] && entry.result == .Json)
		testing.expect(t, strings.contains(entry.syntax, "--profile-dir P"))
		for bad in ([]string{"noko.serve.client", "noko.serve.client.status ", "NOKO.SERVE.CLIENT.STATUS"}) {
			_, hit := lookup(bad)
			testing.expect(t, !hit)
		}
	}
}
