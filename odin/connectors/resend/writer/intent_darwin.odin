package resend_writer

import "core:crypto"
import "core:mem"
import "core:sys/posix"
import "../account"
import "../model"
import "../spec"
import "../storage"

TTL :: 300
Intent_ID :: [16]u8
Digest :: storage.Digest

Preview_Context :: struct {
	source, snapshot, instance, owner, step: string,
}
Dispatch_Context :: struct {
	preview: Preview_Context,
	run, ticket: string,
	authority: Digest,
}

Records :: struct {
	app, dir: posix.FD,
}

State :: enum u8 {Invalid, Planned, Outcome_Unknown, Pre_Send_Failure, Auth_Rejected, Rejected, Accepted_Pending, Confirmed}

Plan_View :: struct {
	intent: Intent_ID,
	confirmation: Digest,
	issued, expires: i64,
	payload: Payload,
}

@(private)
Plan :: struct #packed {
	version: u8,
	op: spec.ID,
	intent: Intent_ID,
	issued, expires: i64,
	scope, bound, request, preview, observation: Digest,
	target_len: u16,
	target: [512]u8,
	tag: Digest,
}

@(private)
prepared :: proc(session: ^account.Session, args: ^spec.Selection, file: ^storage.File,
                  url: ^model.URL, payload: ^Payload) -> bool {
	if !spec.operation_valid(args) || args.input == "" || args.read_grant != args.input || !spec.file_path(args.input) ||
				file.bytes == nil {return false}
	if !account.session_live(session) ||
				!model.api_url(url, args.id, args.target, "") ||
				args.key != "" && !spec.visible(args.key, 256) {return false}
	data, valid := validate_payload(args, file.bytes, &session.policy, account.wall_now(session.env))
	if !valid {return false}
	payload^ = data
	return true
}

@(private)
scope_of :: proc(session: ^account.Session) -> Digest {
	o := session.env.owner
	return storage.writer_scope(session.name, session.policy.subject, o.uid, o.device, o.inode)
}

@(private)
bound_of :: proc(session: ^account.Session) -> Digest {
	b := session.binding
	login := b.login
	numbers := [2]u64be{u64be(b.generation), u64be(session.seen.expires_at)}
	return storage.frame_hash("resend/binding/v1", session.name, b.subject, b.policy, string(login[:]),
		string((cast(^[16]u8)&numbers)[:]))
}

@(private)
request_of :: proc(args: ^spec.Selection, file: ^storage.File, url: ^model.URL,
                   preview, reader_binding: Digest) -> Digest {
	numbers := [5]u64be{u64be(file.identity.device), u64be(file.identity.inode), u64be(file.parent.device),
                      u64be(file.parent.inode), u64be(len(file.bytes))}
	method := "PATCH" if args.id == .Emails_Update else "POST"
	request := storage.frame_hash("resend/request/v1", method, string(url.buffer[:url.used]), spec.get(args.id).name,
		args.input, args.read_grant, args.state_account, args.state_grant, args.key, "paid" if args.paid else "unpaid",
		string((cast(^[40]u8)&numbers)[:]), string(file.digest[:]))
	if preview != {} && args.id == .Emails_Update {
		if reader_binding == {} {return {}}
		reader := reader_binding
		return storage.frame_hash("resend/workflow-update-request/v1", string(request[:]), string(reader[:]))
	}
	return request
}

@(private)
preview_hash :: proc(preview: Preview_Context) -> (Digest, bool) {
	if preview == {} {return {}, true}
	fields := [?]string{preview.source, preview.snapshot, preview.instance, preview.owner, preview.step}
	for value in fields {
		if !spec.plain(value, 512) {return {}, false}
	}
	return storage.frame_hash("resend/workflow-preview/v1", preview.source, preview.snapshot, preview.instance,
		preview.owner, preview.step), true
}

@(private)
plan_bytes :: proc(plan: ^Plan) -> []u8 {return (cast(^[size_of(Plan)]u8)plan)[:]}

@(private)
plan_tag :: proc(p: ^Plan, key: ^storage.Key) -> Digest {
	return storage.tag(key, "resend/plan/v1", plan_bytes(p)[:offset_of(Plan, tag)])
}

@(private)
records_ok :: proc(records: Records, session: ^account.Session) -> bool {
	return account.session_live(session) && storage.records_live(records.app, records.dir)
}

preview :: proc(records: Records, session: ^account.Session, args: ^spec.Selection, file: ^storage.File,
                workflow: Preview_Context = {}, observation: Observation = {}) -> (Plan_View, bool) {
	if args.mode != .Plan || !records_ok(records, session) || !observation_live(args.id, observation) {return {}, false}
	url: model.URL
	payload: Payload
	if !prepared(session, args, file, &url, &payload) {return {}, false}
	frozen, good := preview_hash(workflow)
	if !good {return {}, false}
	issued := account.wall_now(session.env)
	if issued <= 0 || issued > max(i64) - TTL {return {}, false}
	key: storage.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !storage.signing_key(records.dir, true, &key) {return {}, false}
	plan := Plan{version = spec.VERSION, op = args.id, issued = issued, expires = issued + TTL,
		scope = scope_of(session), bound = bound_of(session), request = request_of(args, file, &url, frozen, observation.binding),
		preview = frozen, observation = observation.digest, target_len = u16(len(args.target))}
	copy(plan.target[:], args.target)
	crypto.rand_bytes(plan.intent[:])
	if plan.intent == {} || plan.request == {} || !records_ok(records, session) {return {}, false}
	plan.tag = plan_tag(&plan, &key)
	name: [96]u8
	if storage.write_once(records.dir, storage.leaf(&name, "plan-", plan.intent[:]), plan_bytes(&plan)) != .Durable ||
				!records_ok(records, session) || !observation_live(args.id, observation) {return {}, false}
	return {plan.intent, plan.tag, issued, issued + TTL, payload}, true
}

@(private)
load_plan :: proc(records: Records, session: ^account.Session, args: ^spec.Selection, key: ^storage.Key) -> (Plan, bool) {
	id: Intent_ID
	if !spec.hex_value(args.intent, 32) || !model.hex_read(id[:], args.intent) || id == {} ||
				!storage.signing_key(records.dir, false, key) {return {}, false}
	name: [96]u8
	file, status := storage.read_record(records.dir, storage.leaf(&name, "plan-", id[:]), size_of(Plan))
	defer storage.file_destroy(&file)
	if status != .Durable || len(file.bytes) != size_of(Plan) {return {}, false}
	plan: Plan
	copy(plan_bytes(&plan), file.bytes)
	computed := plan_tag(&plan, key)
	if !storage.equal(&computed, &plan.tag) || plan.version != spec.VERSION || plan.intent != id ||
				plan.op != args.id || plan.scope != scope_of(session) || plan.issued <= 0 ||
				plan.issued > max(i64) - TTL || plan.expires != plan.issued + TTL ||
				int(plan.target_len) > len(plan.target) {return {}, false}
	if !account.allows(&session.policy, args.id, string(plan.target[:plan.target_len]), "") {return {}, false}
	return plan, true
}

@(private)
within_time :: proc(plan: ^Plan, session: ^account.Session) -> bool {
	now := account.wall_now(session.env)
	return now >= plan.issued && now < plan.expires
}

@(private)
confirmed :: proc(plan: ^Plan, session: ^account.Session, args: ^spec.Selection, file: ^storage.File,
                  url: ^model.URL, dispatch: Dispatch_Context, reader_binding: Digest) -> (Digest, bool) {
	confirmation: Digest
	request := request_of(args, file, url, plan.preview, reader_binding)
	if !model.hex_read(confirmation[:], args.confirm) || !storage.equal(&confirmation, &plan.tag) ||
				plan.bound != bound_of(session) || request == {} || plan.request != request ||
				!within_time(plan, session) {return {}, false}
	expected, good := preview_hash(dispatch.preview)
	if !good || expected != plan.preview {return {}, false}
	if plan.preview == {} {
		if dispatch != {} {return {}, false}
		return {}, true
	}
	if !spec.plain(dispatch.run, 512) || !spec.plain(dispatch.ticket, 512) || dispatch.authority == {} {return {}, false}
	authority := dispatch.authority
	return storage.frame_hash("resend/workflow-dispatch/v1", dispatch.run, dispatch.ticket, string(authority[:])), true
}

@(private)
input_live :: proc(args: ^spec.Selection, file: ^storage.File) -> bool {
	actual, read := storage.read_file(args.input, len(file.bytes))
	defer storage.file_destroy(&actual)
	return read && actual.parent == file.parent && actual.identity == file.identity &&
		actual.digest == file.digest && len(actual.bytes) == len(file.bytes)
}

// Fresh dispatch requires an unused, unexpired approval. Reopening a
// submitted run can reconstruct the same fingerprint after consumption or
// expiry. Apply always repeats the strict fresh admission.
workflow_approval :: proc(records: Records, session: ^account.Session, args: ^spec.Selection,
                           file: ^storage.File, preview: Preview_Context, fresh: bool,
                           reader_binding: Digest) -> (Digest, bool) {
	if !spec.operation_valid(args) || preview == {} || !records_ok(records, session) {return {}, false}
	url: model.URL
	if !model.api_url(&url, args.id, args.target, "") {return {}, false}
	key: storage.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan, found := load_plan(records, session, args, &key)
	if !found {return {}, false}
	expected, good := preview_hash(preview)
	confirmation: Digest
	request := request_of(args, file, &url, expected, reader_binding)
	if !good || expected != plan.preview || !model.hex_read(confirmation[:], args.confirm) ||
				!storage.equal(&confirmation, &plan.tag) || plan.bound != bound_of(session) ||
				request == {} || plan.request != request {return {}, false}
	name: [96]u8
	claim, consumed := storage.read_record(records.dir, storage.leaf(&name, "claim-", plan.intent[:]), size_of(Claim))
	defer storage.file_destroy(&claim)
	if fresh && (consumed != .Absent || !within_time(&plan, session)) {return {}, false}
	if consumed != .Absent && (consumed != .Durable || !claim_valid(&key, &plan, claim.bytes)) {
		return {}, false
	}
	return plan.tag, records_ok(records, session)
}


// A checked read of the exact scheduled email, including the independent
// reader's binding. The callback keeps that reader live through dispatch.
Observation :: struct {
	digest: Digest,
	ctx: rawptr,
	live: proc(rawptr) -> bool,
	binding: Digest,
}

@(private)
observation_live :: proc(id: spec.ID, state: Observation) -> bool {
	if id != .Emails_Update {return state == {}}
	return state.digest != {} && state.live != nil && state.live(state.ctx)
}

// Check an update approval locally before opening its independent API read.
update_approval_ready :: proc(records: Records, session: ^account.Session, args: ^spec.Selection,
                               file: ^storage.File, dispatch: Dispatch_Context, reader_binding: Digest) -> bool {
	if args.mode != .Apply || args.id != .Emails_Update || !records_ok(records, session) {return false}
	url: model.URL
	payload: Payload
	if !prepared(session, args, file, &url, &payload) {return false}
	key: storage.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan, found := load_plan(records, session, args, &key)
	if !found || plan.observation == {} {return false}
	_, allowed := confirmed(&plan, session, args, file, &url, dispatch, reader_binding)
	if !allowed {return false}
	name: [96]u8
	claim, consumed := storage.read_record(records.dir, storage.leaf(&name, "claim-", plan.intent[:]), size_of(Claim))
	defer storage.file_destroy(&claim)
	return consumed == .Absent
}


@(private)
Claim :: struct #packed {
	dispatch, authentication: Digest,
}

@(private)
claim_bytes :: proc(claim: ^Claim) -> []u8 {return (cast(^[size_of(Claim)]u8)claim)[:]}

@(private)
claim_tag :: proc(key: ^storage.Key, plan: ^Plan, dispatch: ^Digest) -> Digest {
	scope := storage.frame_hash("resend/claim/v1", string(plan.tag[:]), string(dispatch[:]))
	return storage.tag(key, "resend/claim/v1", scope[:])
}

@(private)
claim_valid :: proc(key: ^storage.Key, plan: ^Plan, bytes: []u8) -> bool {
	if len(bytes) != size_of(Claim) {return false}
	actual: Claim
	copy(claim_bytes(&actual), bytes)
	expected := claim_tag(key, plan, &actual.dispatch)
	return storage.equal(&expected, &actual.authentication)
}
