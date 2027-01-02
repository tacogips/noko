package main

// An independent consumer, as a future TUI or desktop would be: it imports
// only odin/operator and reads entries by value. Exits 0 and prints one line
// on success; any failure prints the reason to stderr and exits 1.

import "core:fmt"
import "core:os"
import "core:strings"
import catalog "../../odin/connectors/catalog"
import operator "../../odin/operator"

WANT :: [?]string {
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
	"noko.config.path",
	"noko.config.init",
	"noko.config.show",
	"noko.config.validate",
	"noko.config.set",
	"noko.environment.status",
	"noko.environment.reload",
	"noko.environment.session",
	"noko.doctor",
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
	"noko.search",
	"noko.document.detect",
	"noko.document.convert",
	"noko.workflow.serve.runtime",
	"noko.work.serve",
	"noko.ai.quota",
	"noko.session.result",
	"noko.session.events",
	"noko.session.diff",
	"noko.workflow.git-finalize",
	"noko.workflow.git-finalize.status",
	"noko.memory",
	"noko.workflow.run-child",
	"noko.workflow.resume-child",
	"noko.workflow.cancel-child",
	"noko.session.family",
	"noko.work.assign",
	"noko.work.deliver",
	"noko.work.reject",
	"noko.work.retry",
	"noko.work.supersede",
	"noko.work.accept",
	"noko.work.reopen",
	"noko.work.handover-show",
	"noko.events.init",
	"noko.events.receive",
	"noko.events.replay",
	"noko.events.deliver",
	"noko.events.ack",
	"noko.workflow.rerun",
	"noko.session.lineage",
	"noko.topic",
	"noko.workflow.serve.generation",
	"noko.events.occurrence",
	"noko.workflow.serve.session-diff",
	"noko.workflow.serve.runtime.events",
	"noko.workflow.serve.runtime.models",
	"noko.workflow.serve.control.cancel",
	"noko.workflow.serve.control.resume",
	"noko.workflow.serve.control.continue",
	"noko.workflow.continue",
}

// Pinned ordinals: the document operations keep 68 and 69; runtime is 70,
// the work list host is 71, quota is 72, the explicit result export is 73, session events is 74,
// session diff is 75, Git finalization is 76 and 77, memory is 78, the four family entries
// are 79 to 82, the eight signed handover entries are 83 to 90, the five event ledger
// leaves are 91 to 95, workflow rerun is 96, session lineage is 97, topic is 98, serve
// generation is 99 and the event occurrence leaf is 100. The installed loopback hosts and
// local continue are 101 to 107. These 108 are the base. Managed grants are 108 to 112
// and local delegation is 113 and 114. Worker placement is 115 to 118. The five local storage
// verbs are 119 to 123 in the storagecli verb order. Event reconciliation is 124,
// hook intake 125, the search index 126 to 129 and the routine registry 130 to
// 138. Work deliverables are 139 to 141, the work hierarchy and prerequisite actions
// 142 to 147, manual workflow reconcile is 148 and the two service catalog commands are
// 149 and 150, followed by managed key list at 151. The seven service client rows run through 158.
DOCUMENT_BASE :: 68
EVENTS_ORDINAL :: HANDOVER_ORDINAL + HANDOVER_COUNT
EVENTS_COUNT :: 5
RUNTIME_ORDINAL :: 70
WORK_SERVICE_ORDINAL :: 71
QUOTA_ORDINAL :: 72
RESULT_ORDINAL :: 73
HISTORY_ORDINAL :: 74
DIFF_ORDINAL :: 75
GIT_FINALIZE_ORDINAL :: 76
// Versioned durable memory is appended after Git finalization at 78.
MEMORY_ORDINAL :: GIT_FINALIZE_ORDINAL + 2
FAMILY_ORDINAL :: MEMORY_ORDINAL + 1
// Signed task handover entries follow the four family entries, last.
HANDOVER_ORDINAL :: FAMILY_ORDINAL + 4
HANDOVER_COUNT :: 8
// Derived rerun and lineage follow the event ledger leaves, last.
RERUN_ORDINAL :: EVENTS_ORDINAL + EVENTS_COUNT
LINEAGE_ORDINAL :: RERUN_ORDINAL + 1
// Local topic policy control follows the lineage report at 98.
TOPIC_ORDINAL :: LINEAGE_ORDINAL + 1
TOPIC_COUNT :: 1
// Generation-controlled serving is appended after the topic entry at 99.
GENERATION_ORDINAL :: TOPIC_ORDINAL + TOPIC_COUNT
// The event occurrence leaf is appended after generation serving at 100.
OCCURRENCE_ORDINAL :: GENERATION_ORDINAL + 1
// Installed loopback hosts and local continue are appended at 101 to 107.
SERVE_ORDINAL :: 101
BASE_COUNT :: 108
PRIOR_COUNT :: 159
TOTAL_COUNT :: 181
WORKER_ORDINAL :: 115
STORAGE_ORDINAL :: 119
STORAGE_COUNT :: 5
// The segments appended behind storage.
RECONCILE_ORDINAL :: 124
HOOK_ORDINAL :: 125
INDEX_ORDINAL :: 126
INDEX_COUNT :: 4
ROUTINE_ORDINAL :: 130
ROUTINE_COUNT :: 9
// Typed local work deliverables follow routine serving at 139 to 141.
DELIVERABLE_ORDINAL :: 139
DELIVERABLE_COUNT :: 3
// Work hierarchy and prerequisite actions follow at 142 to 147.
TREE_ORDINAL :: DELIVERABLE_ORDINAL + DELIVERABLE_COUNT
TREE_COUNT :: 6
// Manual workflow reconcile follows the hierarchy actions.
WORKFLOW_RECONCILE_ORDINAL :: TREE_ORDINAL + TREE_COUNT
// The service catalog commands precede managed key list.
SERVICE_ORDINAL :: WORKFLOW_RECONCILE_ORDINAL + 1
SERVICE_COUNT :: 2

// The appended rows, authored here apart from the registry, in index order from 108.
Extension_Row :: struct {
	index:  int,
	op:     operator.Operation,
	id:     string,
	group:  operator.Group,
	effect: operator.Effects,
	grant:  operator.Grant,
	result: operator.Result,
}

@(rodata)
EXTENSION := [51]Extension_Row {
	{108, .Service_Key_Issue, "noko.service.key.issue", .Managed, {.Reads_Store, .Writes_Store}, .Store_Write, .Line},
	{109, .Service_Key_Inspect, "noko.service.key.inspect", .Managed, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{110, .Service_Key_Revoke, "noko.service.key.revoke", .Managed, {.Reads_Store, .Writes_Store}, .Store_Write, .Line},
	{111, .Serve_Managed_Catalog, "noko.workflow.serve.managed.catalog", .Managed, {.Reads_Store, .Writes_Store, .Listens}, .Loopback, .Stream},
	{112, .Serve_Managed_Runtime, "noko.workflow.serve.managed.runtime", .Managed, {.Reads_Store, .Writes_Store, .Listens}, .Loopback, .Stream},
	{113, .Specialist, "noko.specialist", .Delegation, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{114, .Drone, "noko.drone", .Delegation, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{115, .Worker_Classify, "noko.worker.classify", .Worker, {.Reads_Local, .Writes_Store, .Launches}, .Store_Launch, .Json},
	{116, .Worker_Resume, "noko.worker.resume", .Worker, {.Reads_Store, .Writes_Store, .Launches}, .Store_Launch, .Json},
	{117, .Worker_Cancel, "noko.worker.cancel", .Worker, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{118, .Worker_Inspect, "noko.worker.inspect", .Worker, {.Reads_Store}, .None, .Json},
	{119, .Storage_Put, "noko.storage.put", .Storage, {.Reads_Local, .Reads_Store, .Writes_Store}, .Store_Write, .Line},
	{120, .Storage_Get, "noko.storage.get", .Storage, {.Reads_Store}, .Store_Read, .Stream},
	{121, .Storage_Head, "noko.storage.head", .Storage, {.Reads_Store}, .Store_Read, .Line},
	{122, .Storage_List, "noko.storage.list", .Storage, {.Reads_Store}, .Store_Read, .Report},
	{123, .Storage_Delete, "noko.storage.delete", .Storage, {.Reads_Store, .Writes_Store}, .Store_Write, .Line},
	{124, .Events_Reconcile, "noko.events.reconcile", .Events, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{125, .Hook_Intake, "noko.hook.intake", .Hook, {.Reads_Store, .Writes_Store, .Listens}, .Loopback, .Json},
	{126, .Search_Index_Rebuild, "noko.search-index.rebuild", .Search_Index, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{127, .Search_Index_Sync, "noko.search-index.sync", .Search_Index, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{128, .Search_Index_Status, "noko.search-index.status", .Search_Index, {.Reads_Store}, .None, .Report},
	{129, .Search_Index_Query, "noko.search-index.query", .Search_Index, {.Reads_Store}, .None, .Report},
	{130, .Routine_Create, "noko.routine.create", .Routine, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{131, .Routine_Inspect, "noko.routine.inspect", .Routine, {.Reads_Store}, .None, .Json},
	{132, .Routine_List, "noko.routine.list", .Routine, {.Reads_Store}, .None, .Json},
	{133, .Routine_Disable, "noko.routine.disable", .Routine, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{134, .Routine_Set_Status, "noko.routine.set-status", .Routine, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{135, .Routine_Set_Overlap_Policy, "noko.routine.set-overlap-policy", .Routine, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{136, .Routine_Complete, "noko.routine.complete", .Routine, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{137, .Routine_Delete, "noko.routine.delete", .Routine, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{138, .Serve_Routine, "noko.routine.serve", .Routine, {.Reads_Store, .Writes_Store, .Listens}, .Loopback, .Stream},
	{139, .Work_Deliverable_Record, "noko.work.deliverable-record", .Handover, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{140, .Work_Deliverable_List, "noko.work.deliverable-list", .Handover, {.Reads_Store}, .None, .Report},
	{141, .Work_Deliverable_Verify, "noko.work.deliverable-verify", .Handover, {.Reads_Store}, .None, .Report},
	{142, .Work_Tree, "noko.work.tree", .Work, {.Reads_Store}, .None, .Report},
	{143, .Work_Dependencies, "noko.work.dependencies", .Work, {.Reads_Store}, .None, .Report},
	{144, .Work_Unlink, "noko.work.unlink", .Work, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{145, .Work_Depend, "noko.work.depend", .Work, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{146, .Work_Undepend, "noko.work.undepend", .Work, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{147, .Work_Unblock, "noko.work.unblock", .Work, {.Reads_Store, .Writes_Store}, .Store_Write, .Report},
	{148, .Workflow_Reconcile, "noko.workflow.reconcile", .Durable, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{149, .Service_Discover, "noko.service.discover", .Service, {.Reads_Local}, .None, .Json},
	{150, .Service_Serve, "noko.service.serve", .Service, {.Reads_Local, .Listens}, .Loopback, .Stream},
	{151, .Service_Key_List, "noko.service.key.list", .Managed, {.Reads_Store, .Writes_Store}, .Store_Write, .Json},
	{152, .Serve_Client_Enroll, "noko.serve.client.enroll", .Managed, {.Reads_Profile, .Writes_Profile, .Network}, .Profile_Write, .Json},
	{153, .Serve_Client_Save, "noko.serve.client.save", .Managed, {.Reads_Profile, .Writes_Profile}, .Profile_Write, .Json},
	{154, .Serve_Client_List, "noko.serve.client.list", .Managed, {.Reads_Profile}, .None, .Json},
	{155, .Serve_Client_Show, "noko.serve.client.show", .Managed, {.Reads_Profile}, .None, .Json},
	{156, .Serve_Client_Use, "noko.serve.client.use", .Managed, {.Reads_Profile, .Writes_Profile}, .Profile_Write, .Json},
	{157, .Serve_Client_Remove, "noko.serve.client.remove", .Managed, {.Reads_Profile, .Writes_Profile}, .Profile_Write, .Json},
	{158, .Serve_Client_Status, "noko.serve.client.status", .Managed, {.Reads_Profile, .Network}, .Loopback, .Json},
}

// The fourteen catalog verbs, written here independently of the registry.
CATALOG_VERBS :: [14]string{"init", "import", "update", "restore", "delete", "list", "versions", "show", "export", "compare", "receipt", "inspect", "validate", "run"}

// Root discovery must fit the host's fixed stack buffer.
ROOT_LIMIT :: 131072

failed := false

expect :: proc(cond: bool, what: string, args: ..any) {
	if !cond {
		failed = true
		fmt.eprintf("operator consumer: ")
		fmt.eprintfln(what, ..args)
	}
}

main :: proc() {
	want := WANT
	expect(len(want) == BASE_COUNT && operator.count() == TOTAL_COUNT, "count %d", operator.count())
	for id, i in want {
		e, ok := operator.at(i)
		expect(ok && e.id == id, "at(%d) = %q", i, e.id)
		by_id, found := operator.lookup(id)
		expect(found && by_id.op == e.op && by_id.syntax == e.syntax, "lookup %q", id)
		// A prefix that names several entries, a trailing byte and a case change are misses.
		_, hit := operator.lookup(id[:len(id) - 1])
		expect(!hit, "truncated %q matched", id)
		_, hit = operator.lookup(strings.to_upper(id, context.temp_allocator))
		expect(!hit, "upper %q matched", id)
	}
	// Every verb has its own action with its own verb in syntax and example;
	// a family summary never stands in for an action.
	verbs := CATALOG_VERBS
	for verb, i in verbs {
		entry, found := operator.lookup(strings.concatenate({"noko.workflow.catalog.", verb}, context.temp_allocator))
		expect(found && int(entry.op) == 41 + i, "catalog verb %q at %d", verb, 41 + i)
		expect(strings.has_prefix(entry.syntax, "noko workflow catalog ") && strings.has_prefix(entry.syntax[len("noko workflow catalog "):], verb), "syntax of %q: %q", verb, entry.syntax)
		expect(strings.has_prefix(entry.example, "noko workflow catalog ") && strings.has_prefix(entry.example[len("noko workflow catalog "):], verb), "example of %q: %q", verb, entry.example)
		expect(len(entry.effect_in) > 0 && len(entry.condition) > 0 && len(entry.offline) > 0, "fields of %q", verb)
		// Catalog verbs never launch or listen; run holds no launch right.
		expect(.Launches not_in entry.effect && .Listens not_in entry.effect, "%q must not launch or listen", verb)
		expect(entry.grant == .Store_Write || entry.grant == .None, "%q grant", verb)
	}
	host, host_found := operator.lookup("noko.workflow.serve.catalog")
	expect(host_found && host.grant == .Loopback && .Listens in host.effect, "catalog host entry")
	file_host, file_found := operator.lookup("noko.workflow.serve")
	expect(file_found && file_host.op != host.op && !strings.contains(file_host.syntax, "--catalog"), "file serving stays separate")
	for key in ([]string{"", "noko", "noko.", "noko.workflow", "noko.workflow.", "noko.pdf", "noko.workflow.run.", "unknown",
		"noko.workflow.catalog", "noko.workflow.catalog.", "noko.workflow.catalog.import ", "noko.workflow.catalog.IMPORT",
		"noko.workflow.catalog.exports", "noko.workflow.serve.", "noko.workflow.serve.catalog.x", "noko.catalog.import",
		// Family prefixes and edit-operation names are not registry entries.
		"noko.service", "noko.service.key", "noko.workflow.serve.managed", "noko.specialist.delegate", "noko.drone.cancel",
		"noko.worker", "noko.worker.", "noko.worker.__child", "noko.worker.child",
		"noko.events.reconcile.retry", "noko.events.reconciles", "noko.hook", "noko.hook.", "noko.hook.intake.once",
		"noko.search-index", "noko.search-index.", "noko.search-index.query ",
		"noko.routine", "noko.routine.", "noko.routine.serve ",
		"noko.service.", "noko.service.discover ", "noko.service.serve ", "NOKO.SERVICE.DISCOVER", "NOKO.SERVICE.SERVE"}) {
		_, hit := operator.lookup(key)
		expect(!hit, "ambiguous or unknown %q matched", key)
	}
	for i in ([]int{-1, operator.count(), operator.count() + 1}) {
		e, ok := operator.at(i)
		expect(!ok && e.id == "", "at(%d) must miss", i)
	}
	// Returned entries are copies: mutating one never changes the registry.
	e, _ := operator.at(0)
	e.id = "changed"
	again, _ := operator.at(0)
	expect(again.id == want[0], "entry copy aliased the table")

	// The document operations are exactly the catalog's, in the catalog's order, at the pinned base.
	first := DOCUMENT_BASE
	for i in 0 ..< catalog.count() {
		d, dok := catalog.at(i)
		pe, eok := operator.at(first + i)
		expect(dok && eok && pe.id == d.id && pe.syntax == d.syntax && pe.condition == d.authorization, "catalog %d not projected", i)
		expect(eok && pe.effect == {.Reads_Local} && pe.grant == .Read_Directory && pe.group == .Document, "document grant or effect of %q", d.id)
		expect(first + i == 68 + i && want[first + i] == d.id, "catalog %d is not at its pinned ordinal", i)
	}
	rt, rt_ok := operator.at(RUNTIME_ORDINAL)
	expect(rt_ok && rt.id == "noko.workflow.serve.runtime" && rt.group == .Runtime && rt.grant == .Loopback, "runtime entry at %d", RUNTIME_ORDINAL)
	expect(rt_ok && rt.effect == {.Reads_Store, .Listens} && int(rt.op) == RUNTIME_ORDINAL, "runtime effects or ordinal")
	expect(want[RUNTIME_ORDINAL] == "noko.workflow.serve.runtime", "runtime ID is not at its pinned ordinal")
	ws, ws_ok := operator.at(WORK_SERVICE_ORDINAL)
	expect(ws_ok && ws.id == "noko.work.serve" && ws.group == .Work_Service && ws.grant == .Loopback, "work service entry at %d", WORK_SERVICE_ORDINAL)
	expect(ws_ok && ws.effect == {.Reads_Store, .Listens} && int(ws.op) == WORK_SERVICE_ORDINAL, "work service effects or ordinal")
	expect(ws_ok && ws.syntax == "noko work serve --store ROOT --topic TOPIC --once", "work service syntax")
	expect(want[WORK_SERVICE_ORDINAL] == "noko.work.serve", "work service ID is not at its pinned ordinal")
	rc, rc_ok := operator.at(WORKFLOW_RECONCILE_ORDINAL)
	expect(rc_ok && rc.id == "noko.workflow.reconcile" && rc.group == .Durable && rc.grant == .Store_Write, "workflow reconcile entry at %d", WORKFLOW_RECONCILE_ORDINAL)
	expect(rc_ok && rc.effect == {.Reads_Store, .Writes_Store} && int(rc.op) == WORKFLOW_RECONCILE_ORDINAL, "workflow reconcile effects or ordinal")
	expect(rc_ok && WORKFLOW_RECONCILE_ORDINAL == 148 && WORKFLOW_RECONCILE_ORDINAL + 1 == SERVICE_ORDINAL, "workflow reconcile does not precede the service commands")
	expect(SERVICE_ORDINAL + SERVICE_COUNT == 151 && 151 == PRIOR_COUNT - 8, "managed list follows service commands")
	keys, keys_ok := operator.at(151)
	expect(keys_ok && keys.label == "list managed grants without tokens" && keys.syntax == "noko service key list --keys DIR", "managed list syntax and label")
	expect(keys_ok && keys.example == `noko service key list --keys "$KEYS"` && keys.example2 == "", "managed list examples")
	expect(keys_ok && keys.effect_in == "reads all grants and records the observed time" && keys.condition == "private initialized DIR", "managed list authority")
	expect(keys_ok && keys.offline == "noko service key list --help" && keys.limit == "4096 grants", "managed list offline and limit")
	client_status, client_status_ok := operator.at(158)
	expect(client_status_ok && client_status.syntax == "noko serve client status --profile-dir P (--endpoint U --instance I --generation G --ref R --run-id N | --remote NAME | --selected)", "managed client status syntax")
	expect(client_status_ok && client_status.limit == "four exchanges, 5 seconds per exchange, 64 KiB response", "managed client exchange limit")

	expect(operator.group_title(.Service) == "local service catalog (read-only declarations and availability; never launches or writes)", "service group title")
	sd, sd_ok := operator.at(SERVICE_ORDINAL)
	expect(sd_ok && sd.syntax == "noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]", "service discover syntax")
	expect(sd_ok && sd.offline == "itself" && sd.limit == "root path up to 1024 bytes, up to 16 --scope operands, 128 operations, 32 sources, 4 MiB total", "service discover offline and limit")
	ss, ss_ok := operator.at(SERVICE_ORDINAL + 1)
	expect(ss_ok && ss.syntax == "noko service serve --once --root DIR --profile inspect|reader", "service serve syntax")
	expect(ss_ok && ss.offline == `noko service discover --root "$DIR" --profile inspect` && ss.limit == "one request, 5 seconds (hard alarm 6), 16 KiB body, 8 KiB document, depth 7, 64 selections, 256 KiB response", "service serve offline and limit")
	expect(operator.group_title(.Work_Service) == "local work list over loopback GraphQL", "work service group title")
	q, q_ok := operator.at(QUOTA_ORDINAL)
	expect(q_ok && q.id == "noko.ai.quota" && q.group == .Quota && q.grant == .None && int(q.op) == QUOTA_ORDINAL, "quota entry at %d", QUOTA_ORDINAL)
	expect(want[QUOTA_ORDINAL] == "noko.ai.quota" && len(want) == BASE_COUNT, "quota ID is not at its pinned ordinal")
	res, res_ok := operator.at(RESULT_ORDINAL)
	expect(res_ok && res.id == "noko.session.result" && res.group == .Export && res.grant == .None && res.effect == {.Reads_Store} && int(res.op) == RESULT_ORDINAL, "result export entry")
	expect(want[RESULT_ORDINAL] == "noko.session.result", "result export is not at its pinned ordinal")
	ev, ev_ok := operator.at(HISTORY_ORDINAL)
	expect(ev_ok && ev.id == "noko.session.events" && ev.group == .History && ev.effect == {.Reads_Store} && ev.grant == .None && int(ev.op) == HISTORY_ORDINAL && want[HISTORY_ORDINAL] == ev.id, "session events entry")
	diff, diff_ok := operator.at(DIFF_ORDINAL)
	expect(diff_ok && diff.id == "noko.session.diff" && diff.group == .Compare && diff.grant == .None, "diff entry at %d", DIFF_ORDINAL)
	expect(diff_ok && diff.effect == {.Reads_Store} && int(diff.op) == DIFF_ORDINAL, "diff effects or ordinal")
	expect(want[DIFF_ORDINAL] == "noko.session.diff" && len(want) == BASE_COUNT, "diff ID is not at its pinned ordinal")
	expect(want[EVENTS_ORDINAL - 1] == "noko.work.handover-show" && want[HANDOVER_ORDINAL] == "noko.work.assign", "handover IDs do not precede the events leaves")
	expect(want[RERUN_ORDINAL - 1] == "noko.events.ack", "events leaves do not precede rerun")
	expect(want[GENERATION_ORDINAL - 1] == "noko.topic" && GENERATION_ORDINAL == 99, "topic does not directly precede generation serving")
	gen, gen_ok := operator.at(GENERATION_ORDINAL)
	expect(gen_ok && gen.id == "noko.workflow.serve.generation" && gen.group == .Generation && gen.grant == .Loopback, "generation entry at %d", GENERATION_ORDINAL)
	expect(gen_ok && gen.effect == {.Reads_Store, .Listens} && int(gen.op) == GENERATION_ORDINAL && want[SERVE_ORDINAL - 2] == gen.id, "generation effects, ordinal or position")
	for i in 0 ..< HANDOVER_COUNT {
		he, hok := operator.at(HANDOVER_ORDINAL + i)
		expect(hok && he.id == want[HANDOVER_ORDINAL + i] && he.group == .Handover && int(he.op) == HANDOVER_ORDINAL + i, "handover entry %d", i)
		expect(hok && (he.grant == .Store_Write) == (i < HANDOVER_COUNT - 1) && (.Writes_Store in he.effect) == (i < HANDOVER_COUNT - 1), "handover grant %d", i)
	}
	expect(want[SERVE_ORDINAL - 1] == "noko.events.occurrence", "the occurrence leaf does not directly precede the serve entries")
	oc, oc_ok := operator.at(OCCURRENCE_ORDINAL)
	expect(oc_ok && oc.id == want[OCCURRENCE_ORDINAL] && oc.group == .Events && int(oc.op) == OCCURRENCE_ORDINAL, "occurrence leaf at %d", OCCURRENCE_ORDINAL)
	expect(oc_ok && oc.grant == .Store_Write && OCCURRENCE_ORDINAL == 100, "occurrence grant or ordinal")
	for i in 0 ..< EVENTS_COUNT {
		leaf, leaf_ok := operator.at(EVENTS_ORDINAL + i)
		expect(leaf_ok && leaf.id == want[EVENTS_ORDINAL + i] && leaf.group == .Events && int(leaf.op) == EVENTS_ORDINAL + i, "events leaf %d", i)
		expect(leaf_ok && (leaf.grant == .None) == (leaf.id == "noko.events.replay"), "events leaf %d grant", i)
	}
	expect(operator.group_title(.Events) == "local event ledger (one explicit private store; offline, explicit requests only, no schedule, network or run state)", "events group title")
	rerun, rerun_ok := operator.at(RERUN_ORDINAL)
	expect(rerun_ok && rerun.id == "noko.workflow.rerun" && rerun.group == .Derive && rerun.grant == .Store_Launch && int(rerun.op) == RERUN_ORDINAL, "rerun entry at %d", RERUN_ORDINAL)
	expect(rerun_ok && rerun.effect == {.Reads_Store, .Writes_Store, .Launches} && want[RERUN_ORDINAL] == rerun.id, "rerun effects or ordinal")
	lineage, lineage_ok := operator.at(LINEAGE_ORDINAL)
	expect(lineage_ok && lineage.id == "noko.session.lineage" && lineage.group == .Lineage && lineage.grant == .None && int(lineage.op) == LINEAGE_ORDINAL, "lineage entry at %d", LINEAGE_ORDINAL)
	expect(lineage_ok && lineage.effect == {.Reads_Store} && want[LINEAGE_ORDINAL] == lineage.id && want[TOPIC_ORDINAL - 1] == lineage.id && LINEAGE_ORDINAL == 97 && len(want) == BASE_COUNT, "lineage effects or position")
	expect(operator.group_title(.Compare) == "local session comparison (two saved runs, read-only, one shared store lock; no launch, no write)", "compare group title")
	gf, gf_ok := operator.at(GIT_FINALIZE_ORDINAL)
	expect(gf_ok && gf.id == "noko.workflow.git-finalize" && gf.group == .Git_Final && gf.grant == .Store_Write && int(gf.op) == GIT_FINALIZE_ORDINAL, "git finalize entry at %d", GIT_FINALIZE_ORDINAL)
	gs, gs_ok := operator.at(GIT_FINALIZE_ORDINAL + 1)
	expect(gs_ok && gs.id == "noko.workflow.git-finalize.status" && gs.effect == {.Reads_Store} && gs.grant == .None, "git finalize status entry")
	expect(want[GIT_FINALIZE_ORDINAL + 1] == "noko.workflow.git-finalize.status" && GIT_FINALIZE_ORDINAL + 2 == MEMORY_ORDINAL, "git finalize status ID is not directly before memory")
	entry, entry_ok := operator.at(MEMORY_ORDINAL)
	expect(entry_ok && entry.id == "noko.memory" && entry.group == .Memory && entry.grant == .Store_Write && int(entry.op) == MEMORY_ORDINAL, "memory entry at %d", MEMORY_ORDINAL)
	expect(want[MEMORY_ORDINAL] == "noko.memory" && FAMILY_ORDINAL == MEMORY_ORDINAL + 1, "memory is not directly before the family entries")
	expect(want[HANDOVER_ORDINAL - 1] == "noko.session.family" && HANDOVER_ORDINAL == FAMILY_ORDINAL + 4, "family IDs do not follow git finalization")
	for id, i in ([]string{"noko.workflow.run-child", "noko.workflow.resume-child", "noko.workflow.cancel-child", "noko.session.family"}) {
		f, f_ok := operator.at(FAMILY_ORDINAL + i)
		expect(f_ok && f.id == id && f.group == .Family && int(f.op) == FAMILY_ORDINAL + i, "family entry %q at %d", id, FAMILY_ORDINAL + i)
		expect(f_ok && .Launches not_in f.effect && .Listens not_in f.effect, "family entry %q must not launch or listen", id)
	}
	fs, fs_ok := operator.lookup("noko.session.family")
	expect(fs_ok && fs.grant == .None && fs.effect == {.Reads_Store}, "session family is a plain store read")
	te, tok := operator.at(TOPIC_ORDINAL)
	expect(tok && te.id == "noko.topic" && te.group == .Topic && int(te.op) == TOPIC_ORDINAL, "topic entry at %d", TOPIC_ORDINAL)
	expect(tok && te.effect == {.Reads_Store, .Writes_Store} && te.grant == .Store_Write, "topic effects and grant")
	expect(want[SERVE_ORDINAL - 3] == "noko.topic" && TOPIC_ORDINAL == 98, "topic is not directly before generation serving")
	expect(operator.group_title(.Generation) == "generation-controlled local serving (one trusted parent over private pipes; read-only, no write route)", "generation group title")
	expect(STORAGE_ORDINAL == WORKER_ORDINAL + 4 && STORAGE_ORDINAL + STORAGE_COUNT == RECONCILE_ORDINAL, "storage ordinals")
	expect(RECONCILE_ORDINAL + 1 == HOOK_ORDINAL && HOOK_ORDINAL + 1 == INDEX_ORDINAL && INDEX_ORDINAL + INDEX_COUNT == ROUTINE_ORDINAL && ROUTINE_ORDINAL + ROUTINE_COUNT == DELIVERABLE_ORDINAL, "appended segments are not contiguous")
	for id, i in ([]string{"noko.work.deliverable-record", "noko.work.deliverable-list", "noko.work.deliverable-verify"}) {
		de, dok := operator.at(DELIVERABLE_ORDINAL + i)
		expect(dok && de.id == id && de.group == .Handover && int(de.op) == DELIVERABLE_ORDINAL + i, "deliverable entry %q at %d", id, DELIVERABLE_ORDINAL + i)
		expect(dok && .Launches not_in de.effect && .Listens not_in de.effect && (de.grant == .Store_Write) == (i == 0), "deliverable entry %q effects and grant", id)
	}
	for id, i in ([]string{"noko.work.tree", "noko.work.dependencies", "noko.work.unlink", "noko.work.depend", "noko.work.undepend", "noko.work.unblock"}) {
		te_entry, te_ok := operator.at(TREE_ORDINAL + i)
		expect(te_ok && te_entry.id == id && te_entry.group == .Work && int(te_entry.op) == TREE_ORDINAL + i, "tree entry %q at %d", id, TREE_ORDINAL + i)
		expect(te_ok && .Launches not_in te_entry.effect && .Listens not_in te_entry.effect && (te_entry.grant == .Store_Write) == (i >= 2), "tree entry %q effects and grant", id)
		expect(te_ok && strings.has_prefix(te_entry.syntax, "noko work "), "tree entry %q syntax", id)
	}
	expect(TREE_ORDINAL + TREE_COUNT == WORKFLOW_RECONCILE_ORDINAL, "tree entries do not precede workflow reconcile")
	rec, rec_ok := operator.at(RECONCILE_ORDINAL)
	expect(rec_ok && rec.id == "noko.events.reconcile" && int(rec.op) == RECONCILE_ORDINAL && strings.contains(rec.syntax, "--action retry|quarantine"), "reconcile entry")
	expect(rec_ok && rec.limit == "one event per request; retry needs verified absence and no possible effect, quarantine seals a dead letter; an exact repeat returns the stored decision", "reconcile limit")
	hook, hook_ok := operator.at(HOOK_ORDINAL)
	expect(hook_ok && hook.id == "noko.hook.intake" && int(hook.op) == HOOK_ORDINAL, "hook intake entry")
	expect(hook_ok && hook.limit == "header at most 8192 bytes, body at most 32768; skew 0 to 300 seconds; whole exchange at most 10 seconds; one reply with an empty body", "hook intake limit")
	expect(operator.group_title(.Hook) == "verified local hook intake (one request on literal loopback into one private event ledger; no outbound call, no delivery, no schedule)", "hook group title")
	for i in 0 ..< INDEX_COUNT {
		ie, iok := operator.at(INDEX_ORDINAL + i)
		writes := i < 2
		expect(iok && (.Writes_Store in ie.effect) == writes && (ie.grant == .Store_Write) == writes && .Reads_Store in ie.effect, "search index entry %d writes only for rebuild and sync", i)
		expect(iok && .Launches not_in ie.effect && .Listens not_in ie.effect && .Network not_in ie.effect, "search index entry %d effects", i)
		want_limit := "query 1..4096 bytes, limit 1..50, local lexical coverage only" if i == INDEX_COUNT - 1 else "derived and rebuildable; no network"
		expect(iok && ie.limit == want_limit, "search index entry %d limit", i)
	}
	expect(operator.group_title(.Search_Index) == "local persistent search index (one explicit private index directory; derived, rebuildable, no network, no provider)", "search index group title")
	plain_search, plain_ok := operator.lookup("noko.search")
	expect(plain_ok && plain_search.effect == {.Reads_Store} && plain_search.grant == .None && !strings.contains(plain_search.syntax, "--index"), "plain search stays disposable")
	routine_limits := [ROUTINE_COUNT]string{"N divides 60", "one record", "N is 1 to 1000", "active only", "completed is terminal", "caps only with queue or concurrent", "terminal until delete", "permanent", "one request, 60 seconds, 64 KiB response"}
	for limit, i in routine_limits {
		re, rok := operator.at(ROUTINE_ORDINAL + i)
		expect(rok && re.group == .Routine && re.limit == limit && .Launches not_in re.effect, "routine entry %d", i)
	}
	expect(operator.group_title(.Routine) == "local routine registry (records intent; active routines fire only under noko events serve --routine-store)", "routine group title")
	storage_verbs := [STORAGE_COUNT]string{"put", "get", "head", "list", "delete"}
	for verb, i in storage_verbs {
		se, sok := operator.at(STORAGE_ORDINAL + i)
		id := strings.concatenate({"noko.storage.", verb}, context.temp_allocator)
		expect(sok && se.id == id && se.group == .Storage && int(se.op) == STORAGE_ORDINAL + i, "storage entry %q at %d", id, STORAGE_ORDINAL + i)
		prefix := strings.concatenate({"noko storage ", verb, " --dir-fd N --grant-fd N --attempt N --owner N --generation N --bucket B --"}, context.temp_allocator)
		expect(sok && strings.has_prefix(se.syntax, prefix) && strings.has_prefix(se.example, strings.concatenate({"noko storage ", verb, " --dir-fd "}, context.temp_allocator)), "storage syntax of %q: %q", id, se.syntax)
		// Reads and writes name different grants; nothing launches, listens, uses a network or a profile.
		writes := verb == "put" || verb == "delete"
		expect(sok && (se.grant == .Store_Write) == writes && (se.grant == .Store_Read) == !writes && (.Writes_Store in se.effect) == writes, "storage grant of %q", id)
		expect(sok && .Launches not_in se.effect && .Listens not_in se.effect && .Network not_in se.effect && .Reads_Profile not_in se.effect && .Writes_Profile not_in se.effect, "storage effect of %q", id)
		expect(sok && strings.contains(se.condition, "--dir-fd") && strings.contains(se.condition, "--grant-fd") && strings.contains(se.condition, "end of stream or expiry revokes"), "storage authority of %q", id)
		for bad in ([]string{"--endpoint", "--credential", "--region", "--proxy", "--access-key", "--secret", "http"}) {
			expect(sok && !strings.contains(se.syntax, bad) && !strings.contains(se.example, bad) && !strings.contains(se.condition, bad) && !strings.contains(se.effect_in, bad), "storage %q mentions %q", id, bad)
		}
	}
	expect(operator.group_title(.Storage) == "local object storage (one private directory and one grant descriptor per process; no server, no credentials, live S3 stays off)", "storage group title")
	nrun, nok := operator.lookup("noko.ai.run")
	expect(nok && nrun.effect == {.Launches, .Network} && strings.has_suffix(nrun.syntax, "--http PROVIDER --grant-provider PROVIDER --model ID --grant-model ID --endpoint BASE --grant-endpoint BASE --credential-fd FD [--revoke-fd FD] --prompt-stdin"), "ai run HTTP usage line")
	for provider in ([]string{"cursor-api", "openai", "anthropic", "gemini", "openrouter"}) {
		expect(nok && strings.count(nrun.condition, provider) == 1, "ai run provider %q", provider)
	}
	expect(operator.group_title(.Topic) == "local topic policy (one private store directory, one MainBot; offline, no provider, never launches)", "topic group title")
	expect(operator.group_title(.Runtime) == "local workflow runtime (one loopback GraphQL read of one saved run; no launch, no write)", "runtime group title")
	expect(operator.count() == TOTAL_COUNT && SERVE_ORDINAL == OCCURRENCE_ORDINAL + 1 && SERVE_ORDINAL == 101, "total %d", operator.count())
	expect(want[SERVE_ORDINAL + 6] == "noko.workflow.continue" && want[BASE_COUNT - 1] == "noko.workflow.continue", "last base ID")
	// The extension: exact address, position and public effect, then uniqueness across all 181.
	expect(WORKER_ORDINAL == BASE_COUNT + 7 && WORKER_ORDINAL + 4 == STORAGE_ORDINAL, "worker entries do not precede storage")
	expect(operator.group_title(.Worker) == "offline worker placement (private local batches and enrolled loopback peers; native header classification with no provider)", "worker group title")
	last_entry, last_ok := operator.at(118)
	expect(last_ok && last_entry.id == "noko.worker.inspect", "at(118) is not worker inspect")
	expect(strings.has_suffix(last_entry.condition, "--peer ID needs a separate scoped read grant on fd 3") &&
	       strings.contains(last_entry.effect_in, "reads one enrolled peer and its lease from the controller store"),
	       "worker inspect scoped read semantics")
	all_ids: [TOTAL_COUNT]string
	copy(all_ids[:], want[:])
	for row, i in EXTENSION {
		expect(row.index == BASE_COUNT + i && int(row.op) == row.index, "extension order at %d", row.index)
		x, x_ok := operator.at(row.index)
		expect(x_ok && x.id == row.id && x.op == row.op && x.group == row.group, "extension entry %d", row.index)
		expect(x_ok && x.effect == row.effect && x.grant == row.grant && x.result == row.result, "extension entry %d authority", row.index)
		by_id, found := operator.lookup(row.id)
		expect(found && by_id == x, "extension lookup %q", row.id)
		_, hit := operator.lookup(row.id[:len(row.id) - 1])
		expect(!hit, "truncated %q matched", row.id)
		all_ids[row.index] = row.id
	}
	expect(BASE_COUNT + len(EXTENSION) == PRIOR_COUNT, "legacy prefix must end at 158")
	connector_grants := [22]string{
		"projects.list", "projects.get", "services.list", "services.get", "keys.list", "keys.get",
		"iam.test", "quotas.list", "overrides.list", "services.enable", "overrides.create", "overrides.update",
		"overrides.delete", "keys.create", "keys.restrict", "projects.delete", "projects.restore",
		"keys.delete", "keys.restore", "billing.get", "billing.link", "billing.unlink",
	}
	for grant, i in connector_grants {
		ordinal := PRIOR_COUNT + i
		id := strings.concatenate({"noko.connector.google-service.", grant}, context.temp_allocator)
		all_ids[ordinal] = id
		connector, at_ok := operator.at(ordinal)
		found, lookup_ok := operator.lookup(id)
		expect(at_ok && lookup_ok && connector == found && connector.id == id && connector.index == ordinal,
		       "connector selection at %d", ordinal)
		expect(connector.op == .Connector && int(connector.op) == 159 && connector.group == .Connector &&
		       connector.grant == .Connector_Operation && connector.grant_text == grant &&
		       connector.effect == {.Reads_Store, .Writes_Store, .Network} && connector.result == .Json,
		       "connector metadata at %d", ordinal)
	}

	for id, i in all_ids {
		for other in all_ids[i + 1:] {
			expect(id != other, "duplicate %q", id)
		}
	}
	former, former_ok := operator.at(RECONCILE_ORDINAL - 1)
	expect(former_ok && former.id == "noko.storage.delete", "the former last entry moved")
	last_routine, last_routine_ok := operator.at(DELIVERABLE_ORDINAL - 1)
	expect(last_routine_ok && last_routine.id == "noko.routine.serve", "routine serve does not precede deliverables")
	for i in ([]int{TOTAL_COUNT, TOTAL_COUNT + 1}) {
		past, past_ok := operator.at(i)
		expect(!past_ok && past.id == "", "at(%d) must miss", i)
	}
	expect(operator.group_title(.Managed) == "managed loopback grants (expiring, revocable; local only)", "managed group title")
	expect(operator.group_title(.Delegation) == "local specialist delegation (one board and one topic policy directory, offline, no provider, never launches)", "delegation group title")
	Serve_Row :: struct {
		group:  operator.Group,
		effect: operator.Effects,
		grant:  operator.Grant,
		result: operator.Result,
		syntax: string,
	}
	rows := [7]Serve_Row {
		{.Serve_Compare, {.Reads_Store, .Listens}, .Loopback, .Stream, "noko workflow serve --session-diff LEFT RIGHT --store ROOT --once"},
		{.Serve_Read, {.Reads_Store, .Listens}, .Loopback, .Stream, "noko workflow serve --runtime N --store ROOT --once --events"},
		{.Serve_Read, {.Reads_Store, .Listens}, .Loopback, .Stream, "noko workflow serve --runtime N --store ROOT --once --models"},
		{.Serve_Control, {.Reads_Store, .Writes_Store, .Listens}, .Loopback_Write, .Stream, "noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R"},
		{.Serve_Control, {.Reads_Store, .Writes_Store, .Launches, .Listens}, .Loopback_Store_Launch, .Stream, "noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]"},
		{.Serve_Control, {.Reads_Store, .Writes_Store, .Launches, .Listens}, .Loopback_Store_Launch, .Stream, "noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT"},
		{.Continue, {.Reads_Store, .Writes_Store, .Launches}, .Store_Launch, .Report, "noko workflow continue --store ROOT --run-id ID --question-id Q --if-revision R --answer true|false GRANT"},
	}
	for row, i in rows {
		se, se_ok := operator.at(SERVE_ORDINAL + i)
		expect(se_ok && se.id == want[SERVE_ORDINAL + i] && int(se.op) == SERVE_ORDINAL + i, "serve entry %d", i)
		expect(se_ok && se.group == row.group && se.effect == row.effect && se.grant == row.grant && se.result == row.result && se.syntax == row.syntax, "serve entry %d fields", i)
		expect(se_ok && .Network not_in se.effect && strings.contains(se.offline, "--help"), "serve entry %d offline", i)
	}
	expect(operator.group_title(.Continue) == "local answer and resume (one parked question of one saved run; the answer is consumed once)", "continue group title")
	size := operator.root_size()
	expect(size > 65536 && size <= ROOT_LIMIT, "root index %d bytes outside (65536, %d]", size, ROOT_LIMIT)
	old := make([]u8, 65536)
	rejected, old_ok := operator.render_root(old)
	expect(!old_ok && len(rejected) == 0, "earlier 64 KiB storage must publish nothing")
	buf := make([]u8, size)
	out, ok := operator.render_root(buf)
	expect(ok && len(out) == size, "exact storage must render")
	// Each of the 181 blocks appears once, in static order.
	cursor := 0
	for id in all_ids {
		line := strings.concatenate({"\n  ", id, "  "}, context.temp_allocator)
		pos := strings.index(string(out)[cursor:], line)
		expect(pos >= 0 && strings.count(string(out), line) == 1, "%q missing, repeated or out of order", id)
		if pos >= 0 {cursor += pos + len(line)}
	}
	short, short_ok := operator.render_root(buf[:size - 1])
	expect(!short_ok && len(short) == 0, "one byte short must publish nothing")
	// The window form is always discovered, on the existing run and resume
	// entries, with its example and limits from the registry.
	flag := "--durable-window"
	expect(strings.contains(string(out), flag), "window flag must be in the index")
	for id in ([]string{"noko.workflow.run.durable", "noko.workflow.resume"}) {
		ent, found := operator.lookup(id)
		expect(found, "%q missing", id)
		expect(strings.contains(ent.syntax, flag), "window syntax of %q", id)
		expect(strings.contains(ent.example, flag), "window example of %q", id)
		expect(strings.contains(ent.syntax, "[GRANT [--allow-model NAME] | PGRANT]"), "existing form of %q kept", id)
		expect(strings.contains(ent.example2, "--default-profile"), "profile example of %q kept", id)
		expect(strings.contains(ent.syntax, "--run-id N --durable-window"), "flag position of %q", id)
		expect(strings.contains(ent.example, "--run-id 7 --durable-window GRANT"), "example of %q", id)
		expect(strings.contains(ent.condition, "never PGRANT") && strings.contains(ent.condition, "status and cancel by ID take no flag"), "ownership of %q", id)
		expect(strings.contains(ent.limit, "capacity 1 or 2") || strings.contains(ent.limit, "reopens the pinned source by ID"), "limits of %q", id)
	}
	for id in ([]string{"noko.workflow.status", "noko.workflow.cancel"}) {
		ent, found := operator.lookup(id)
		expect(found && !strings.contains(ent.syntax, flag), "%q must not take the flag", id)
	}
	if failed {
		os.exit(1)
	}
	fmt.println("operator consumer ok")
}
