#+build darwin
package main

// Thin host adapter of `noko workflow register|self-improve`. Grammar and
// decisions are in odin/workflowregister. Admission and edits go through the
// catalog service, session evidence through the verified runhost readers.
// See docs/migration/noko-legacy-workflow-register.md.

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import catalog "../../catalog"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import wc "../../workflowcopy"
import reg "../../workflowregister"

REGISTER_REASON :: "workflow register"
REGISTER_HELP :: reg.REGISTER_USAGE +
	"Read a complete JSON file from the project, or use - for standard input.\n" +
	"Catalog definitions include flow plans and the single-file noko/chat-reply-worker workflow.\n" +
	"Chat reply workers require an admitted live chat event and an exact reply grant to execute.\n"
SELF_IMPROVE_PREVIEW_REASON :: "self-improve dry-run"
SELF_IMPROVE_ACTOR :: "cli"
SELF_IMPROVE_ACTOR_KIND :: "self-improve"
SESSION_STORE_VARIABLE :: "NOKO_SESSION_STORE"

@(private = "file")
register_say :: proc(message: string) {
	_ = pdfcli.write_all(.Err, "noko: ")
	_ = pdfcli.write_all(.Err, message)
	_ = pdfcli.write_all(.Err, "\n")
}

@(private = "file")
register_usage :: proc(e: reg.Parse_Error, usage: string) -> int {
	register_say(reg.parse_message(e))
	_ = pdfcli.write_all(.Err, usage)
	return 2
}

@(private = "file")
register_wipe :: proc(bytes: []u8) {
	if bytes == nil {return}
	mem.zero_slice(bytes)
	delete(bytes)
}

// Stdin bounded by the catalog item limit. The caller wipes and frees.
@(private = "file")
register_stdin :: proc() -> ([]u8, bool) {
	limit := catalog.default_limits().max_item_bytes
	a := context.allocator
	buf, allocation := make([]u8, limit + 1, a)
	if allocation != nil {return nil, false}
	used := 0
	for used < len(buf) {
		n := posix.read(posix.FD(0), raw_data(buf[used:]), uint(int(len(buf)) - used))
		if n == 0 {break}
		if n < 0 {
			if posix.errno() == .EINTR {continue}
			register_wipe(buf)
			return nil, false
		}
		used += int(n)
	}
	if used > limit {
		register_wipe(buf)
		return nil, false
	}
	out, out_err := make([]u8, used, a)
	if out_err != nil {
		register_wipe(buf)
		return nil, false
	}
	copy(out, buf[:used])
	register_wipe(buf)
	return out, true
}

@(private = "file")
register_source :: proc(source: string) -> (catalog.Change_Source, int) {
	if source == "-" {
		bytes, ok := register_stdin()
		if !ok {
			register_say("cannot read the workflow from stdin")
			return {}, 1
		}
		return {bytes = bytes, allocator = context.allocator}, 0
	}
	cwd := catalog_input_directory()
	if cwd < 0 {
		register_say("the project directory is not available")
		return {}, 1
	}
	result, err := catalog.read_change_source(cwd, source, nil, context.allocator)
	if posix.close(posix.FD(cwd)) != {} {
		catalog.release_change_source(&result)
		return {}, catalog_exit(.Invalid_Input_File)
	}
	if err != .None {return {}, catalog_exit(err)}
	return result, 0
}

// The candidate document for the target ID. Only the root "id" token may
// change and a legacy or repeated identifier refuses. The caller owns it.
register_candidate :: proc(source: []u8, target: string) -> (bytes: []u8, id: string, ok: bool) {
	source_id := reg.document_id(source, context.allocator) or_return
	id = target if target != "" else source_id
	out, err := wc.render(source, source_id, id, context.allocator)
	if err != .None || !wc.rename_is_confined(source, out, source_id, id) {
		delete(out)
		delete(source_id)
		return nil, "", false
	}
	owned, clone_err := strings.clone(id)
	delete(source_id)
	if clone_err != nil {
		delete(out)
		return nil, "", false
	}
	return out, owned, true
}

// Current head facts. Deleted heads are told apart from absent workflows.
register_facts :: proc(owner: ^catalog.Owner, id: string, overwrite: bool) -> (facts: reg.Register_Facts, head: catalog.Snapshot, err: catalog.Error) {
	caller := catalog.Caller{principal = "local", read = true}
	facts.overwrite = overwrite
	detail, derr := catalog.detail(owner, caller, id, {}, false, context.allocator)
	defer catalog.release_detail(&detail)
	#partial switch derr {
	case .None:
		facts.exists = true
		facts.live = detail.kind != .Delete
		facts.user_owned = detail.current
		head = {authority = detail.authority, id = id, sequence = detail.sequence}
		return facts, head, .None
	case .Missing:
		reply, rerr := catalog.read(owner, caller, catalog.Query{kind = .Versions, id = id, limit = 1}, context.allocator)
		if rerr != .None {return {}, {}, rerr}
		defer catalog.release_reply(&reply)
		facts.exists = reply.count > 0
		return facts, {}, .None
	}
	return {}, {}, derr
}

workflow_register_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	if len(args) == 1 && (args[0] == "--help" || args[0] == "-h") {
		return 0 if pdfcli.write_all(.Out, REGISTER_HELP) else 1
	}
	parsed, perr := reg.parse_register(args)
	if perr != .None {return register_usage(perr, reg.REGISTER_USAGE)}
	source, code := register_source(parsed.source)
	if code != 0 {return code}
	defer catalog.release_change_source(&source)
	candidate, id, ok := register_candidate(source.bytes, parsed.id if parsed.has_id else "")
	if !ok {
		register_say("the workflow needs one valid top-level \"id\" that can be renamed safely")
		return 1
	}
	defer register_wipe(candidate)
	defer delete(id)

	access, found := catalog_cli_root(.Write)
	if found != .Ready {
		if !access.fallback {register_say("the catalog is not available")}
		return 1
	}
	root := access.root
	defer catalog_close_root(root)
	owner, open_err := catalog_cli_open(access, .Write)
	if open_err != .None {return catalog_exit(open_err)}
	open := true
	defer if open {_ = catalog.close(&owner)}

	facts, head, ferr := register_facts(&owner, id, parsed.overwrite)
	if ferr != .None {return catalog_exit(ferr)}
	intent: catalog.Intent
	expected: catalog.Snapshot
	switch reg.decide_register(facts) {
	case .Create:
		intent = .Import
	case .Overwrite:
		intent, expected = .Update, head
	case .Duplicate_Refused:
		register_say("workflow already exists; use --overwrite")
		return 1
	case .Ownership_Conflict:
		register_say("workflow is not owned by this user")
		return 1
	case .Deleted_Refused:
		register_say("workflow was deleted and cannot be registered")
		return 1
	}
	digest_key := catalog.Digest(reg.sha256(candidate))
	body: []u8
	if source.bundle_body != nil {
		body_err: catalog.Error
		body, body_err = catalog.replace_bundle_root(id, source.bundle_body, candidate, context.allocator)
		if body_err != .None {return catalog_exit(body_err)}
		digest_key = catalog.bundle_revision(body)
	}
	defer register_wipe(body)
	request := catalog.Request_ID(reg.register_request_id(owner.root.authority, id, expected.sequence, digest_key, parsed.overwrite))
	items := [1]catalog.Change_Item{{id = id, expected = expected, bytes = candidate, bundle_body = body}}
	receipt, apply_err := catalog.apply(&owner, catalog.Caller{principal = "local", author = true}, request, catalog.Change{intent = intent, items = items[:], reason = REGISTER_REASON}, context.allocator)
	if apply_err != .None {return catalog_exit(apply_err)}
	defer catalog.release_receipt(&receipt)
	if len(receipt.items) != 1 {return catalog_exit(.Corrupt)}
	detail, derr := catalog.detail(&owner, catalog.Caller{principal = "local", read = true}, id, receipt.items[0].key, false, context.allocator)
	if derr != .None {return catalog_exit(derr)}
	defer catalog.release_detail(&detail)
	open = false
	if cerr := catalog.close(&owner); cerr != .None {return catalog_exit(cerr)}
	digest: [64]u8
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	reg.register_render(&out, parsed.output, id, hex_digest(digest[:], detail.revision), detail.sequence)
	if !pdfcli.write_all(.Out, strings.to_string(out)) {return 1}
	return 0
}

@(private = "file")
Evidence_Capture :: struct {
	buf: []u8,
	n:   int,
}

@(private = "file")
evidence_capture :: proc(ctx: rawptr, data: []u8) -> bool {
	c := (^Evidence_Capture)(ctx)
	if len(data) > len(c.buf) {return false}
	c.n = copy(c.buf, data)
	return true
}

// The configured session store. Only its owner may hold it.
@(private = "file")
session_store :: proc() -> (string, bool) {
	path, found := os.lookup_env_alloc(SESSION_STORE_VARIABLE, context.allocator)
	if !found {return "", false}
	fd := catalog_directory(path)
	if fd < 0 {
		delete(path)
		return "", false
	}
	_ = posix.close(posix.FD(fd))
	return path, true
}

// A durable receipt for this exact change that already holds the expected bytes.
self_improve_settled :: proc(owner: ^catalog.Owner, workflow, change_set, expected: string) -> (bool, catalog.Error) {
	request := catalog.Request_ID(reg.self_improve_request_id(owner.root.authority, workflow, change_set, expected))
	reply, err := catalog.read(owner, catalog.Caller{principal = "local", read = true}, catalog.Query{kind = .Lookup, request = request}, context.allocator)
	if err == .Missing {return false, .None}
	if err != .None {return false, err}
	defer catalog.release_reply(&reply)
	for item in reply.receipt.items {
		if item.key.id != workflow {continue}
		document, _, derr := catalog.definition_content(owner, catalog.Caller{principal = "local", read = true, source = true}, workflow, item.key.sequence, context.allocator)
		if derr != .None {return false, derr}
		defer register_wipe(document)
		actual := reg.sha256(document)
		buf: [64]u8
		return reg.hex_text(buf[:], actual[:]) == expected, .None
	}
	return false, .None
}

@(private = "file")
self_improve_emit :: proc(report: reg.Self_Improve_Report, code: int) -> int {
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	reg.self_improve_render(&out, report)
	if !pdfcli.write_all(.Out, strings.to_string(out)) {return 1}
	return code
}

workflow_self_improve_main :: proc(args: []string) -> int {
	fr.native_ignore_sigpipe()
	parsed, perr := reg.parse_self_improve(args)
	if perr != .None {return register_usage(perr, reg.SELF_IMPROVE_USAGE)}
	store, store_ok := session_store()
	if !store_ok {
		register_say("NOKO_SESSION_STORE must name a private session store directory")
		return 1
	}
	defer delete(store)
	receipt, reason := runhost.session_read(store, parsed.session)
	if reason != .None || receipt.terminal.cause != .Succeeded {
		register_say("source session evidence is not available")
		return 1
	}
	capture := Evidence_Capture{buf = make([]u8, reg.EVIDENCE_MAX_BYTES)}
	defer register_wipe(capture.buf)
	if runhost.root_result_export(store, parsed.session, evidence_capture, &capture, context.allocator) != .Written {
		register_say("source session evidence is not available")
		return 1
	}
	evidence, evidence_ok := reg.parse_evidence(capture.buf[:capture.n], context.allocator)
	if !evidence_ok || evidence.workflow_id != parsed.workflow {
		reg.release_evidence(&evidence)
		register_say("source session evidence is malformed or for another workflow")
		return 1
	}
	defer reg.release_evidence(&evidence)
	proposal_buf: [reg.PROPOSAL_ID_BYTES]u8
	proposal := reg.proposal_id(&proposal_buf, parsed.session_text, receipt.chain, receipt.revision)
	change_set_buf: [reg.CHANGE_SET_ID_BYTES]u8
	change_set := reg.change_set_id(&change_set_buf, parsed.session_text, proposal, reg.sha256(capture.buf[:capture.n]), evidence.base_digest)

	root, valid_root := catalog_read_root()
	if !valid_root {
		register_say("the catalog is not available")
		return 1
	}
	defer catalog_close_root(root)
	owner, open_err := catalog.open(root, .Existing, context.allocator)
	if open_err != .None {return catalog_exit(open_err)}
	defer _ = catalog.close(&owner)
	reader := catalog.Caller{principal = "local", read = true}
	current, current_err := catalog.current_definition(&owner, reader, parsed.workflow, context.allocator)
	if current_err != .None {return catalog_exit(current_err)}
	defer catalog.release_definition_result(&current)
	detail, detail_err := catalog.detail(&owner, reader, parsed.workflow, {}, false, context.allocator)
	if detail_err != .None {return catalog_exit(detail_err)}
	defer catalog.release_detail(&detail)

	change_set_matches := parsed.change_set_id == change_set
	settled := false
	if parsed.yes && change_set_matches {
		found, serr := self_improve_settled(&owner, parsed.workflow, change_set, parsed.expected_digest)
		if serr != .None {return catalog_exit(serr)}
		settled = found
	}
	base: [64]u8
	base_matches := hex_digest(base[:], detail.revision) == evidence.base_digest && detail.sequence == current.revision
	available := detail.current && detail.active && detail.kind != .Delete

	session_tag := strings.concatenate({reg.SESSION_TAG_PREFIX, parsed.session_text})
	defer delete(session_tag)
	editor := catalog.Caller{principal = "local", read = true, source = true, author = true}
	request := catalog.Definition_Request {
		action = .Update,
		id = parsed.workflow,
		version = current.version,
		revision = current.revision,
		node = evidence.node_id,
		text = evidence.replacement_text,
		reason = parsed.reason if parsed.has_reason else SELF_IMPROVE_PREVIEW_REASON,
		actor = SELF_IMPROVE_ACTOR,
		actor_kind = SELF_IMPROVE_ACTOR_KIND,
		evidence = session_tag,
	}
	derived_buf: [64]u8
	derived: string
	if settled {
		derived = parsed.expected_digest
	} else if base_matches && available {
		preview, preview_err := catalog.preview_definition(&owner, editor, request, context.allocator)
		if preview_err != .None {return catalog_exit(preview_err)}
		actual := reg.sha256(preview.document)
		derived = reg.hex_text(derived_buf[:], actual[:])
		catalog.release_definition_result(&preview)
	}
	decision := reg.decide_self_improve({
		mode = .Dry_Run if parsed.dry_run else .Apply,
		session_confirmed = true,
		session_succeeded = true,
		evidence_matches = true,
		workflow_available = available,
		proposal_matches = parsed.proposal_id == "" || parsed.proposal_id == proposal,
		change_set_present = parsed.change_set_id != "",
		expected_present = parsed.expected_digest != "",
		reason_present = parsed.has_reason,
		change_set_matches = change_set_matches,
		expected_matches = derived != "" && parsed.expected_digest == derived,
		prior_settled = settled,
		base_revision_matches = base_matches,
	})
	report := reg.Self_Improve_Report {
		base_revision = evidence.base_digest,
		change_set_id = change_set,
		expected_digest = derived,
		operator_reason = parsed.reason,
		proposal_id = proposal,
		source_session_id = parsed.session_text,
	}
	switch decision {
	case .Propose:
		report.status = "proposed"
		return self_improve_emit(report, 0)
	case .Replayed_Applied:
		report.status, report.replayed = "applied", true
		return self_improve_emit(report, 0)
	case .Definition_Conflict:
		report.status, report.reason = "rejected", "definition_conflict"
		report.expected_digest = parsed.expected_digest
		return self_improve_emit(report, 1)
	case .Change_Set_Mismatch:
		register_say("--change-set-id does not match the source session evidence")
		return 1
	case .Proposal_Mismatch:
		register_say("--proposal-id does not match the source session evidence")
		return 1
	case .Digest_Mismatch:
		register_say("--expected-digest does not match the proposed definition")
		return 1
	case .Missing_Apply_Arguments:
		register_say("--yes requires --change-set-id, --expected-digest and --reason")
		return 1
	case .Session_Evidence_Missing:
		register_say("source session evidence is not available")
		return 1
	case .Workflow_Unavailable:
		register_say("workflow is not an active user-owned definition")
		return 1
	case .Apply_Commit:
	}
	request.request = catalog.Request_ID(reg.self_improve_request_id(owner.root.authority, parsed.workflow, change_set, derived))
	result, edit_err := catalog.edit_definition(&owner, editor, request, context.allocator)
	defer catalog.release_definition_result(&result)
	if edit_err == .Conflict {
		report.status, report.reason = "rejected", "definition_conflict"
		return self_improve_emit(report, 1)
	}
	if edit_err != .None {return catalog_exit(edit_err)}
	report.status, report.replayed = "applied", result.replayed
	return self_improve_emit(report, 0)
}
