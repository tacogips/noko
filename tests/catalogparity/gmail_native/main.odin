#+build darwin
package main

import "core:os"
import "core:time"
import fp "../../../odin/flowplan"
import fr "../../../odin/flowrun"
import ph "../../../odin/planhost"
import rh "../../../odin/runhost"

APPLY :: "01010101010101010101010101010101"
CONFIRM :: "abababababababababababababababababababababababababababababababab"
MAIL_HASH :: "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd"

World :: struct {
	catalog: rh.Catalog_Selected,
	login: string,
	cut: string,
	released: bool,
}

begin :: proc(ctx: rawptr, out: ^rh.Catalog_Selected) -> rh.Catalog_Status {
	out^ = (^World)(ctx).catalog
	return .Ok
}

revalidate :: proc(_: rawptr) -> rh.Catalog_Status {return .Ok}

release :: proc(ctx: rawptr) -> bool {
	(^World)(ctx).released = true
	return true
}

accepts :: proc(_: rawptr, op: fp.Native_Op, view: fp.Gmail_View) -> bool {
	return fp.gmail_view_valid(op, view) && view.account == ("drafter" if op == .Gmail_Draft_Create else "reader")
}

binding :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Gmail_View) -> (rh.Native_Gmail_Binding, bool) {
	if !fr.native_write(.Err, "fixture-binding\n") {return {}, false}
	world := (^World)(ctx)
	if !accepts(ctx, op, view) || world.login == "" {return {}, false}
	return {login = [16]u8{0 = world.login[0]}, app_device = 1, app_inode = 2,
	        credential_device = 1, credential_inode = 3, google_device = 1, google_inode = 4}, true
}

work_ok :: proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> bool {
	world := (^World)(ctx)
	dispatch := work.dispatch
	ticket := dispatch.ticket
	return world.released && ticket.run_id != 0 && ticket.step == 1 && ticket.serial != 0 &&
	       ticket.wave == 0 && ticket.item == 0 && dispatch.policy != {} && dispatch.inode != 0 &&
	       dispatch.preview.source != {} && dispatch.preview.instance != {} && dispatch.preview.step == "mail" &&
	       work.binding.login[0] == world.login[0] && work.cancel != nil &&
	       time.tick_diff(work.started, work.deadline) <= rh.GMAIL_INVOCATION_LIMIT &&
	       work.active(work.live_ctx) && work.live(work.live_ctx)
}

collect :: proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Collection, rh.Native_Result) {
	if !work_ok(ctx, work) || work.view.first != 2 || work.view.query != "in:inbox" ||
	   work.apply != "" || work.confirm != "" || work.approval != {} {return {}, .Refused}
	#partial switch work.view.operation {
	case .Gmail_Collect:
		if fr.native_write(.Err, "fixture-collect\n") {return {2, 3, true}, .Ok}
	case .Gmail_Resume:
		if fr.native_write(.Err, "fixture-resume\n") {return {1, 3, true}, .Ok}
	case:
	}
	return {}, .Failed
}

approval :: proc(_: rawptr, view: fp.Gmail_View, pinned: rh.Native_Gmail_Binding, preview: rh.Native_Connector_Preview,
                 apply, confirm: string, fresh: bool) -> ([32]u8, bool) {
	if !fp.gmail_view_valid(.Gmail_Draft_Create, view) || view.mail_sha256 != MAIL_HASH || pinned.login == {} ||
	   preview.step != "mail" || apply != APPLY || confirm != CONFIRM {return {}, false}
	return [32]u8{0 = 9}, true
}

draft :: proc(ctx: rawptr, work: ^rh.Native_Gmail_Work) -> (rh.Native_Gmail_Draft, rh.Native_Result) {
	if !work_ok(ctx, work) || work.view.operation != .Gmail_Draft_Create ||
	   work.apply != APPLY || work.confirm != CONFIRM || work.approval != ([32]u8{0 = 9}) {return {}, .Refused}
	if !fr.native_write(.Err, "fixture-draft\n") {return {}, .Failed}
	if (^World)(ctx).cut == "lost" {return {}, .Lost}
	receipt: rh.Native_Gmail_Draft
	id: string = "d-fixture"
	receipt.length = copy(receipt.id[:], transmute([]u8)id)
	return receipt, .Ok
}

cancel :: proc(_: rawptr, _: ^rh.Native_Cancel) {}

run :: proc(args: []string) -> int {
	if len(args) < 6 {return 2}
	world := World{cut = args[2], login = args[3]}
	req, parsed := rh.parse_request(args[4], args[5:])
	if parsed != .Ok {return 2}
	adapter := rh.Native_Adapter{
		version = fp.PUBLIC_NATIVE_VERSION, cancel = cancel,
		gmail = {ctx = &world, accepts = accepts, binding = binding, collect = collect, approval = approval, draft = draft},
	}
	if req.op == .Run {
		data, read := os.read_entire_file(args[1], context.allocator)
		if read != nil {return 91}
		defer delete(data)
		plan, diagnostic := ph.open_inputs(data, {}, ph.stored_native_caps(), context.allocator)
		defer fp.release(&plan)
		if diagnostic.code != .None {return 92}
		summary, known := fp.summary(&plan)
		if !known {return 92}
		_, view, pinned := rh.native_gmail_preview(&plan, req.snapshot, 1)
		if !pinned || view.account == "" {return 92}
		world.catalog = {coord = req.snapshot, source = data, revision = summary.revision, instance = summary.instance}
		host := rh.Catalog_Host{ctx = &world, begin = begin, revalidate = revalidate, release = release}
		return rh.catalog_main(req, &host, public_native = adapter)
	}
	world.released = true
	return rh.process_main(args[4], args[5:], public_native = adapter)
}

main :: proc() {
	os.exit(run(os.args))
}
