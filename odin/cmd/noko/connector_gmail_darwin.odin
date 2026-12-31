package main

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import catalog "../../catalog"
import spec "../../connectors/googleservice/spec"
import gmailwrite "../../connectors/gmailwrite"
import intent "../../connectors/gmailwrite/intent"
import fp "../../flowplan"
import fr "../../flowrun"
import ph "../../planhost"
import rh "../../runhost"

@(private)
GMAIL_CONNECTOR_HELP :: "Gmail reviewed drafts\n\n" +
	"  noko connector gmail draft_create --account A --grant draft_create --plan --snapshot TOKEN --step STEP --mail -\n" +
	"  noko connector gmail draft_create --account A --grant draft_create --status ID\n\n" +
	"Preview reads one JSON mail object from stdin and pins it to a saved workflow step.\n" +
	"Use the exact gmail:draft account with the Gmail readonly and compose scopes.\n" +
	"After review, authorize workflow run with gmail.draft_create@A, --connector-apply ID and\n" +
	"--connector-confirm DIGEST. A preview expires after five minutes and authorizes one draft only.\n" +
	"Status uses local evidence. For outcome_unknown, reconcile in Gmail before creating a new approval.\n"

// The new saved actions share the Gmail CLI family with the original draft route.
@(private)
connector_gmail_action :: proc(operation: string) -> bool {
	qualified: [128]u8
	prefix :: "gmail."
	if len(operation) == 0 || len(operation) > len(qualified) - len(prefix) {return false}
	switch operation {
	case "collect", "resume", "draft_create", "send": return false
	}
	copy(qualified[:], prefix)
	copy(qualified[len(prefix):], operation)
	return fp.gmail_action_operation(string(qualified[:len(prefix) + len(operation)])) != .Invalid
}

@(private)
connector_gmail_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != "gmail" {return 0, false}
	if connector_gmail_action(args[1]) || (len(args) == 3 && args[1] == "--help" && args[2] == "--operations") {
		return gmail_action_workflow_help(args)
	}
	tail := args[1:]
	if len(tail) == 2 && tail[0] == "draft_create" {tail = tail[1:]}
	if len(tail) != 1 || (tail[0] != "--help" && tail[0] != "-h") {return 0, false}
	fr.native_ignore_sigpipe()
	return help_write(GMAIL_CONNECTOR_HELP), true
}

@(private)
Gmail_Draft_Selection :: struct {
	account, snapshot, step: string,
	id: intent.ID,
	plan: bool,
}

@(private)
Gmail_Draft_Flag :: enum {Account, Grant, Plan, Snapshot, Step, Mail, Status}

@(private)
connector_gmail_parse :: proc(args: []string) -> (Gmail_Draft_Selection, bool) {
	if len(args) < 1 || args[0] != "draft_create" {return {}, false}
	selection: Gmail_Draft_Selection
	seen: bit_set[Gmail_Draft_Flag]
	for i := 1; i < len(args); i += 1 {
		flag: Gmail_Draft_Flag
		switch args[i] {
		case "--account":  flag = .Account
		case "--grant":    flag = .Grant
		case "--plan":     flag = .Plan
		case "--snapshot": flag = .Snapshot
		case "--step":     flag = .Step
		case "--mail":     flag = .Mail
		case "--status":   flag = .Status
		case: return {}, false
		}
		if flag in seen {return {}, false}
		seen += {flag}
		if flag == .Plan {continue}
		i += 1
		if i >= len(args) {return {}, false}
		value := args[i]
		switch flag {
		case .Account:
			if !spec.account_name(value) {return {}, false}
			selection.account = value
		case .Grant:
			if value != "draft_create" {return {}, false}
		case .Snapshot:
			if _, valid := rh.catalog_token_parse(value); !valid {return {}, false}
			selection.snapshot = value
		case .Step:
			if !rh.catalog_id_valid(value) {return {}, false}
			selection.step = value
		case .Mail:
			if value != "-" {return {}, false}
		case .Status:
			if !intent.hex_decode(value, selection.id[:]) || selection.id == {} {return {}, false}
		case .Plan:
		}
	}
	selection.plan = seen == {.Account, .Grant, .Plan, .Snapshot, .Step, .Mail}
	if !selection.plan && seen != {.Account, .Grant, .Status} {return {}, false}
	return selection, true
}

@(private)
connector_gmail_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "gmail" {return 0, false}
	if len(args) > 1 && connector_gmail_action(args[1]) {return gmail_action_workflow_run_cli(args)}
	selection, valid := connector_gmail_parse(args[1:])
	if !valid {return service_error("noko: gmail: invalid connector arguments; see --help\n", 2), true}
	fr.native_ignore_sigpipe()
	if selection.plan {return connector_gmail_preview(selection), true}
	return connector_gmail_status(selection), true
}

@(private)
connector_gmail_preview :: proc(selection: Gmail_Draft_Selection) -> int {
	coord, valid := rh.catalog_token_parse(selection.snapshot)
	if !valid {return 2}
	root, bound := catalog_read_root()
	if !bound {return service_error("noko: catalog root unavailable\n", 1)}
	state := Catalog_Run_State{
		root = root, expected = catalog.Snapshot{authority = coord.authority, id = coord.id, sequence = coord.sequence},
	}
	root_open := true
	defer if root_open && !state.retained {_ = catalog_close_root_checked(root)}
	selected: rh.Catalog_Selected
	if catalog_run_begin(&state, &selected) != .Ok {
		if state.retained {_ = catalog_run_close_owner(&state)}
		return 3
	}
	plan, diagnostic := ph.open_inputs(selected.source, {}, ph.stored_native_caps(), context.allocator)
	defer fp.release(&plan)
	released := catalog_run_release(&state)
	if state.retained {_ = catalog_run_close_owner(&state)}
	if !released || state.retained {return 1}
	root_open = false
	if !catalog_close_root_checked(root) {return 1}
	if diagnostic.code != .None {return 3}
	sum, known := fp.summary(&plan)
	if !known || sum.revision != selected.revision || sum.instance != selected.instance {return 3}
	for i in 0..<sum.steps {
		index := fp.Step_Index(i)
		step, found := fp.step(&plan, index)
		if !found || step.id != selection.step {continue}
		pinned, view, admitted := rh.native_gmail_preview(&plan, coord, index)
		if !admitted || view.operation != .Gmail_Draft_Create || view.account != selection.account {break}
		return connector_gmail_save(view, pinned)
	}
	return service_error("noko: gmail: snapshot step refused\n", 3)
}

@(private)
connector_gmail_read :: proc(buf: []u8) -> (int, bool) {
	used := 0
	for used < len(buf) {
		dst := buf[used:]
		got := posix.read(posix.FD(0), raw_data(dst), uint(len(dst)))
		if got < 0 && posix.errno() == .EINTR {continue}
		if got < 0 || got > len(dst) {return 0, false}
		if got == 0 {return used, used > 0}
		used += int(got)
	}
	return 0, false
}

@(private)
connector_gmail_save :: proc(view: fp.Gmail_View, preview: rh.Native_Connector_Preview) -> int {
	binding, bound := gmail_workflow_binding(nil, .Gmail_Draft_Create, view)
	if !bound {return service_error("noko: gmail: draft account refused\n", 3)}
	subject, valid := gmail_draft_subject(view, binding, preview)
	if !valid {return 3}
	mail: [gmailwrite.REVIEWED_MAIL_LIMIT + 1]u8
	defer mem.zero_explicit(&mail, size_of(mail))
	size, read := connector_gmail_read(mail[:])
	if !read || !intent.equal(intent.digest(mail[:size]), intent.Digest(subject.mail)) {
		return service_error("noko: gmail: stdin mail does not match the saved draft step\n", 3)
	}
	body, trouble := gmailwrite.prepare_reviewed(mail[:size], context.allocator)
	if trouble.problem != .None {return service_error("noko: gmail: invalid reviewed mail\n", 3)}
	defer gmail_draft_wipe(body)
	// A local binding inspection uses no lease or OAuth refresh.
	current_binding, still_bound := gmail_workflow_binding(nil, .Gmail_Draft_Create, view)
	if !still_bound || current_binding != binding {return 3}
	store, opened := gmail_draft_open(true, &binding)
	if !opened {return 1}
	defer if store.app >= 0 {_ = gmail_draft_close(&store)}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !intent.key_at(store.dir, true, &key) {return 1}
	id: intent.ID
	crypto.rand_bytes(id[:])
	plan, signed := intent.sign(id, subject, intent.storage_at(store.dir), body, gmail_workflow_now(nil), &key)
	if !signed || !intent.save(store.dir, &plan, &key, body) {return 1}
	linked := intent.linked(store.app, store.dir)
	if !gmail_draft_close(&store) || !linked {return 1}
	id_text: [32]u8
	confirmation, request: [64]u8
	line: [768]u8
	return help_write(fmt.bprintf(line[:],
		"{{\"account\":\"%s\",\"operation\":\"draft_create\",\"step\":\"%s\",\"mailSha256\":\"%s\",\"requestSha256\":\"%s\",\"expiresAt\":%d,\"id\":\"%s\",\"confirmation\":\"%s\"}}\n",
		view.account, preview.step, view.mail_sha256, intent.hex_encode(plan.request[:], request[:]), i64(plan.expires),
		intent.hex_encode(id[:], id_text[:]), intent.hex_encode(plan.confirmation[:], confirmation[:])))
}

@(private)
connector_gmail_status :: proc(selection: Gmail_Draft_Selection) -> int {
	store, opened := gmail_draft_open(false)
	if !opened {return service_error("noko: gmail: approval unavailable\n", 3)}
	defer if store.app >= 0 {_ = gmail_draft_close(&store)}
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan: intent.Plan
	account: [64]u8
	copy(account[:], selection.account)
	if !intent.key_at(store.dir, false, &key) || !intent.load(store.dir, selection.id, &key, &plan) ||
	   plan.subject.account != account {return service_error("noko: gmail: approval unavailable\n", 3)}
	info: posix.stat_t
	if posix.fstat(store.app, &info) != .OK || u64be(info.st_dev) != plan.subject.store[0] ||
	   u64be(info.st_ino) != plan.subject.store[1] {return 3}
	receipt, state := intent.status(store.dir, &plan, &key, gmail_workflow_now(nil))
	if state == .Ready {
		body, intact := gmail_draft_read_body(&store, &plan)
		if intact {gmail_draft_wipe(body)}
		receipt, state = intent.status(store.dir, &plan, &key, gmail_workflow_now(nil))
		if !intact && state == .Ready {state = .Unavailable}
	}
	linked := intent.linked(store.app, store.dir)
	if !gmail_draft_close(&store) || !linked {return 1}
	label: string
	switch state {
	case .Unavailable: return service_error("noko: gmail: approval unavailable\n", 3)
	case .Ready: label = "ready"
	case .Expired: label = "expired"
	case .Outcome_Unknown: label = "outcome_unknown"
	case .Rejected: label = "rejected"
	case .Created: label = "created"
	}
	id_text: [32]u8
	approval := selection.id
	id := intent.hex_encode(approval[:], id_text[:])
	line: [512]u8
	if state == .Created {
		return help_write(fmt.bprintf(line[:],
			"{{\"account\":\"%s\",\"operation\":\"draft_create\",\"id\":\"%s\",\"status\":\"%s\",\"draftId\":\"%s\"}}\n",
			selection.account, id, label, string(receipt.id[:int(receipt.length)])))
	}
	return help_write(fmt.bprintf(line[:], "{{\"account\":\"%s\",\"operation\":\"draft_create\",\"id\":\"%s\",\"status\":\"%s\"}}\n",
		selection.account, id, label))
}
