package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:strconv"
import "core:sys/posix"
import "core:time"
import catalog "../../catalog"
import ph "../../planhost"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import execution "../../connectors/googleservice/execution"
import intent "../../connectors/googleservice/intent"
import policy "../../connectors/googleservice/policy"
import admin "../../connectors/googleservice/admin"
import reader "../../connectors/googleservice/reader"
import spec "../../connectors/googleservice/spec"
import wire "../../connectors/googleservice/wire"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
connector_boundary_accepts :: proc(_: rawptr, op: fp.Native_Op, native: fp.Native_View) -> bool {
	view, typed := native.(fp.Google_Service_View)
	if op != .Google_Service || !typed || view.version != spec.VERSION || !spec.account_name(view.account) {
		return false
	}
	args := view.operands
	return spec.valid(view.operation, &args) && spec.project_operand_valid(view.operation, args.project)
}

@(private)
connector_boundary_identity :: proc(_: rawptr, op: fp.Native_Op, native: fp.Native_View) -> ([32]u8, bool) {
	view, typed := native.(fp.Google_Service_View)
	if op != .Google_Service || !typed {return {}, false}
	return connector_native_identity(view)
}

@(private)
connector_native_identity :: proc(view: fp.Google_Service_View, expected: policy.Binding = {}) -> ([32]u8, bool) {
	row := spec.get(view.operation)
	if row.id == .Invalid || view.version != spec.VERSION ||
	   !spec.account_name(view.account) {return {}, false}
	operands := view.operands
	storage: wire.Storage
	request, built := wire.Request{}, false
	if row.mutation {
		request, built = execution.mutation_request(row.id, &operands, &storage)
	} else if row.id == .Billing_Get {
		request, built = admin.build(row.id, &operands, &storage)
	} else {
		request, built = reader.build(row.id, &operands, &storage)
	}
	if !built || !spec.project_operand_valid(row.id, operands.project) {return {}, false}

	root_buf: [approot.MAX_PATH]u8
	home := os.get_env("HOME", context.temp_allocator)
	root, located := approot.locate(home, .App, root_buf[:])
	if !located {return {}, false}
	path, joined := strings.concatenate({root, "/credentials"}, context.temp_allocator)
	if joined != nil {return {}, false}
	store, opened := auth.open(path, false)
	if opened != .Ok {return {}, false}
	defer auth.close(&store)
	env := google.Env{store = &store}
	binding, ok := google.service_binding(&env, view.account, row.role)
	if !ok || (expected != {} && binding != expected) {return {}, false}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	login := binding.login
	sha2.update(&hash, login[:])
	numbers := [3]u64be{u64be(binding.generation), u64be(row.version), u64be(request.method)}
	sha2.update(&hash, (cast(^[24]u8)&numbers)[:])
	if row.mutation {
		role := [1]u8{u8(row.role)}
		sha2.update(&hash, role[:])
	}
	for field in ([6]string{row.qualified, view.account, request.host, request.path, request.query, request.body}) {
		size := u64be(len(field))
		sha2.update(&hash, (cast(^[8]u8)&size)[:])
		sha2.update(&hash, transmute([]u8)field)
	}
	identity: [32]u8
	sha2.final(&hash, identity[:])
	return identity, true
}

@(private)
connector_native_run :: proc(ctx: rawptr, job: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	view, typed := job.view.(fp.Google_Service_View)
	if !typed || job.op != .Google_Service || job.grant == nil || job.grant.service != nil || view.version != spec.VERSION ||
	   job.grant.connector != view.operation || job.grant.account != view.account ||
	   job.cancel == nil || job.live == nil || !job.live(job.live_ctx) {return 0, .Refused}
	row := spec.get(view.operation)
	if row.id == .Invalid {return 0, .Refused}
	family, registered := registry.find(spec.FAMILY)
	if !registered {return 0, .Refused}
	selection := spec.Selection{mode = .Read, id = row.id, account = view.account, grant = row.grant, operands = view.operands}
	work := Service_Read_Work{
		output = out, deadline = job.deadline, cancel = (^transport.Cancel)(job.cancel),
		live_ctx = job.live_ctx, live = job.live,
	}
	context.allocator = a
	if row.mutation {return connector_native_apply(&selection, job, &work)}
	code := connector_service_read(family, &selection, &work)
	if code == 0 && work.size > 0 {return work.size, .Ok}
	if code == 130 {return 0, .Stopped}
	return 0, .Failed
}


// All text borrows these caller-owned buffers or the admitted plan. The
// workflow principal is the one used by the local catalog selection.
@(private = "file")
Connector_Preview_Text :: struct {
	snapshot: [rh.CATALOG_TOKEN_MAX]u8,
	source, instance: [64]u8,
}

@(private = "file")
connector_preview_context :: proc(preview: rh.Native_Connector_Preview, text: ^Connector_Preview_Text) -> (intent.Preview_Context, bool) {
	coord := preview.snapshot
	if !rh.catalog_coord_valid(coord) || !rh.catalog_id_valid(preview.step) {return {}, false}
	authority_bytes: [32]u8
	authority, ok := intent.format_hex(coord.authority[:], authority_bytes[:])
	source_bytes, instance_bytes := preview.source, preview.instance
	source, source_ok := intent.format_hex(source_bytes[:], text.source[:])
	instance, instance_ok := intent.format_hex(instance_bytes[:], text.instance[:])
	if !ok || !source_ok || !instance_ok {return {}, false}
	digits: [20]u8
	sequence := strconv.write_uint(digits[:], u64(coord.sequence), 10)
	token := wire.Buffer{data = text.snapshot[:]}
	wire.write(&token, authority, "/", coord.id, "/", sequence)
	if token.failed {return {}, false}
	return {string(text.snapshot[:token.used]), source, instance, rh.NATIVE_CATALOG_OWNER, preview.step}, true
}

@(private)
connector_workflow_plan :: proc(input: ^spec.Selection) -> int {
	selection := input^
	coord, valid := rh.catalog_token_parse(selection.snapshot)
	if !valid || selection.mode != .Plan || !rh.catalog_id_valid(selection.step) {return 2}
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
	// open_inputs takes its own copy, including the lowered operand bytes.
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
		pinned, admitted := rh.native_connector_preview(&plan, coord, index)
		if !admitted {return 3}
		op, native, typed := fp.native(&plan, step.node)
		view, google := native.(fp.Google_Service_View)
		if !typed || !google || op != .Google_Service || view.version != spec.VERSION ||
		   view.operation != selection.id || view.account != selection.account {return 3}
		text: Connector_Preview_Text
		preview, encoded := connector_preview_context(pinned, &text)
		if !encoded {return 3}
		selection.operands = view.operands
		return connector_service_mutation(&selection, preview = preview)
	}
	return service_error("noko: google-service: snapshot step refused\n", 3)
}

// Refuse a swapped or malformed approval before opening credentials. Reopen
// can inspect the original expired or consumed approval. The worker still
// requires a current, unused approval to cross the dispatch boundary.
@(private)
connector_native_approval :: proc(view: fp.Google_Service_View, grant: ^rh.Native_Grant, pinned: rh.Native_Connector_Preview,
                                  fresh: bool) -> ([32]u8, bool) {
	if grant == nil || grant.service != nil || view.operation != grant.connector || view.account != grant.account ||
	   view.version != spec.VERSION || !spec.get(view.operation).mutation {return {}, false}
	id: intent.ID
	confirmation: intent.Digest
	if !intent.parse_hex(grant.apply, id[:]) || !intent.parse_hex(grant.confirm, confirmation[:]) {return {}, false}
	text: Connector_Preview_Text
	preview, encoded := connector_preview_context(pinned, &text)
	if !encoded {return {}, false}
	operands := view.operands
	storage: wire.Storage
	request, built := execution.mutation_request(view.operation, &operands, &storage)
	if !built {return {}, false}
	home := os.get_env("HOME", context.temp_allocator)
	app, opened := approot.open(home, .App, false)
	if opened != .Ready {return {}, false}
	defer posix.close(posix.FD(app))
	dir := mutation_directory(posix.FD(app), false)
	if dir < 0 {return {}, false}
	defer posix.close(dir)
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	saved: intent.Durable_Plan
	if !intent.signing_key_at(dir, false, &key) || !intent.load_durable_at(dir, id, &saved) {return {}, false}
	plan, _, valid := intent.durable_plan_view(&saved)
	if !valid || plan.binding.account != view.account {return {}, false}
	at := time.time_to_unix(time.now()) if fresh else plan.issued
	if !intent.verify_preview(&plan, view.operation, preview, plan.binding, request, confirmation, at, &key) ||
	   (fresh && intent.marker_at(dir, id) != .Absent) {return {}, false}
	return connector_native_identity(view, plan.binding)
}

@(private = "file")
connector_native_apply :: proc(selection: ^spec.Selection, job: ^rh.Native_Dispatch,
                               work: ^Service_Read_Work) -> (int, rh.Native_Result) {
	dispatch := job.connector
	ticket := dispatch.ticket
	if ticket.run_id == 0 || ticket.serial == 0 || ticket.wave != 0 || ticket.item != 0 ||
	   dispatch.policy == {} || dispatch.inode == 0 {return 0, .Refused}
	text: Connector_Preview_Text
	preview, encoded := connector_preview_context(dispatch.preview, &text)
	if !encoded {return 0, .Refused}
	policy_text: [64]u8
	seal, valid := intent.format_hex(dispatch.policy[:], policy_text[:])
	if !valid {return 0, .Refused}
	numbers: [5][20]u8
	run_data: [128]u8
	run := wire.Buffer{data = run_data[:]}
	wire.write(&run, strconv.write_uint(numbers[0][:], dispatch.device, 10), "/",
	           strconv.write_uint(numbers[1][:], dispatch.inode, 10), "/",
	           strconv.write_uint(numbers[2][:], ticket.run_id, 10), "/", seal)
	ticket_data: [48]u8
	stamp := wire.Buffer{data = ticket_data[:]}
	wire.write(&stamp, strconv.write_uint(numbers[3][:], u64(ticket.step), 10), "/",
	           strconv.write_uint(numbers[4][:], u64(ticket.serial), 10))
	if run.failed || stamp.failed {return 0, .Refused}
	selection.mode, selection.intent, selection.confirmation = .Apply, job.grant.apply, job.grant.confirm
	code := connector_service_mutation(selection, work, preview, string(run_data[:run.used]), string(ticket_data[:stamp.used]))
	switch code {
	case 0:
		if work.size > 0 {return work.size, .Ok}
	case 4: return 0, .Lost
	case 130: return 0, .Stopped
	}
	return 0, .Failed
}
