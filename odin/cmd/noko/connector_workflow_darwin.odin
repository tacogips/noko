package main

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import admin "../../connectors/googleservice/admin"
import reader "../../connectors/googleservice/reader"
import spec "../../connectors/googleservice/spec"
import wire "../../connectors/googleservice/wire"
import registry "../../connectors/registry"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
connector_native_identity :: proc(view: fp.Google_Service_View) -> ([32]u8, bool) {
	row := spec.get(view.operation)
	if row.id == .Invalid || row.mutation || view.version != spec.VERSION ||
	   !spec.account_name(view.account) {return {}, false}
	operands := view.operands
	storage: wire.Storage
	request, built := wire.Request{}, false
	if row.id == .Billing_Get {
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
	if !ok {return {}, false}
	hash: sha2.Context_256
	sha2.init_256(&hash)
	login := binding.login
	sha2.update(&hash, login[:])
	numbers := [3]u64be{u64be(binding.generation), u64be(row.version), u64be(request.method)}
	sha2.update(&hash, (cast(^[24]u8)&numbers)[:])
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
	if !typed || job.op != .Google_Service || job.grant == nil || view.version != spec.VERSION ||
	   job.grant.connector != view.operation || job.grant.account != view.account ||
	   job.cancel == nil || job.live == nil || !job.live(job.live_ctx) {return 0, .Refused}
	row := spec.get(view.operation)
	if row.id == .Invalid || row.mutation {return 0, .Refused}
	family, registered := registry.find(spec.FAMILY)
	if !registered {return 0, .Refused}
	selection := spec.Selection{mode = .Read, id = row.id, account = view.account, grant = row.grant, operands = view.operands}
	work := Service_Read_Work{
		output = out, deadline = job.deadline, cancel = (^transport.Cancel)(job.cancel),
		live_ctx = job.live_ctx, live = job.live,
	}
	context.allocator = a
	code := connector_service_read(family, &selection, &work)
	if code == 0 && work.size > 0 {return work.size, .Ok}
	if code == 130 {return 0, .Stopped}
	return 0, .Failed
}
