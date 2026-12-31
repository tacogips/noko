#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:strings"
import auth "../../connectors/auth"
import office "../../connectors/googledocs/spec"
import review "../../connectors/productivityreview"
import fc "../../flowcore"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
DRIVE_USAGE :: "Saved Google Drive operations\n" +
	"List operations with noko connector drive --help --operations.\n" +
	"Show one operation with noko connector drive OP --help --operation.\n" +
	"Review a change with noko connector drive OP --account ACCOUNT --grant OP --plan --snapshot TOKEN --step STEP.\n" +
	"Check review status with noko connector drive OP --account ACCOUNT --grant OP --status ID.\n"

@(private)
drive_suffix :: proc(suffix: string) -> office.ID {
	for id in office.ID {
		row := office.identity(id)
		if row.product == .Drive && row.suffix == suffix {return id}
	}
	return .Invalid
}

@(private)
drive_workflow_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "drive" {return 0, false}
	if len(args) == 2 && args[1] == "--help" {return help_write(DRIVE_USAGE), true}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {
		buf: [4096]u8
		w := strings.builder_from_bytes(buf[:])
		for id in office.ID {
			row := office.identity(id)
			if row.product != .Drive {continue}
			fmt.sbprintf(&w, "%s %s\n", row.suffix, "change" if row.effect == .Change else "read")
		}
		return help_write(strings.to_string(w)), true
	}
	if len(args) != 4 || args[2] != "--help" || args[3] != "--operation" {return 0, false}
	id := drive_suffix(args[1])
	if id == .Invalid {return 2, true}
	identity := office.identity(id)
	row := office.drive_row(id)
	buf: [8192]u8
	w := strings.builder_from_bytes(buf[:])
	fmt.sbprintf(&w, "%s (version %d)\nRole: %s\nEffect: %s\n", identity.qualified, office.VERSION,
	             "drive:writer" if identity.role == .Writer else "drive:reader",
	             "remote change requiring review" if identity.effect == .Change else "read")
	for option in office.Option {
		if option not_in row.required && option not_in row.optional {continue}
		fmt.sbprintf(&w, "  %s%s%s\n", office.drive_option_name(option),
		             " = true" if office.drive_flag(option) else "", " (required)" if option in row.required else " (optional)")
	}
	if .Input in row.required {
		fmt.sbprintf(&w, "  inputSha256 (required, lowercase SHA-256 over the exact input bytes)\n")
		fmt.sbprintf(&w, "Pass --connector-read-grant with the exact input path.\n")
	}
	if .Output in row.optional {
		fmt.sbprintf(&w, "An output path requires --connector-create-grant. An existing target also requires overwrite=true and --connector-overwrite-grant.\n")
	}
	if identity.effect == .Change {
		fmt.sbprintf(&w, "Review: noko connector drive %s --account fixture --grant %s --plan --snapshot TOKEN --step use\n",
		             identity.suffix, identity.suffix)
	}
	fmt.sbprintf(&w, "Offline fixture grant: --connector-grant %s@fixture\n", identity.qualified)
	return help_write(strings.to_string(w)), true
}

@(private)
Drive_CLI :: struct {
	grant: rh.Drive_Grant,
	snapshot, step, status: string,
	plan: bool,
}

@(private)
drive_cli_parse :: proc(args: []string) -> (Drive_CLI, bool) {
	if len(args) < 2 || args[0] != "drive" {return {}, false}
	id := drive_suffix(args[1])
	if id == .Invalid || office.identity(id).effect != .Change {return {}, false}
	options := [?]string{"--account", "--grant", "--snapshot", "--step", "--status",
	                     "--connector-read-grant", "--connector-create-grant", "--connector-overwrite-grant", "--plan"}
	values: [len(options)]string
	seen: bit_set[0 ..< len(options)]
	for i := 2; i < len(args); i += 1 {
		index := -1
		for field, j in options {
			if field == args[i] {index = j; break}
		}
		if index < 0 || index in seen {return {}, false}
		seen += {index}
		if index == len(options)-1 {continue}
		i += 1
		if i == len(args) || args[i] == "" || strings.has_prefix(args[i], "--") {return {}, false}
		values[index] = args[i]
	}
	if !office.drive_account(values[0]) || values[1] != args[1] {return {}, false}
	out := Drive_CLI{
		grant = {
			operation = id, account = values[0], read_grant = values[5], create_grant = values[6], overwrite_grant = values[7],
			has_read = 5 in seen, has_create = 6 in seen, has_overwrite = 7 in seen,
		},
		snapshot = values[2], step = values[3], status = values[4], plan = 8 in seen,
	}
	if out.plan {
		if 4 in seen || out.snapshot == "" || !rh.catalog_id_valid(out.step) {return {}, false}
	} else {
		status: review.ID
		if seen != {0, 1, 4} || !drive_decode_hex(out.status, status[:]) {return {}, false}
	}
	return out, true
}

@(private)
drive_workflow_run_cli :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != "drive" {return 0, false}
	if code, handled := drive_workflow_help(args); handled {return code, true}
	request, ok := drive_cli_parse(args)
	if !ok {return service_error("noko: drive: invalid saved operation arguments\n", 2), true}
	// lifetime: the catalog visitor borrows request through this synchronous call.
	if request.plan {return with_service_step(request.snapshot, request.step, &request, drive_review_visit), true}
	return drive_review_status(request), true
}

@(private)
drive_review_visit :: proc(ctx: rawptr, pinned: rh.Native_Connector_Preview, op: fp.Native_Op, raw: fp.Native_View) -> int {
	request := (^Drive_CLI)(ctx)
	view, typed := raw.(fp.Drive_View)
	if op != .Drive || !typed || !rh.drive_rights_match(request.grant, view) ||
	   office.identity(view.operation).effect != .Change || pinned.step != request.step {
		return service_error("noko: drive: review selection refused\n", 3)
	}
	home, found := os.lookup_env_alloc("HOME", context.allocator)
	if !found {return 3}
	defer delete(home)
	w := Drive_Work{home = home}
	defer drive_work_close(&w)
	if !drive_prepare_work(&w, &view, request.grant, pinned, true, context.allocator) || !drive_work_linked(&w) {return 3}
	frozen := review.Frozen{w.prepared.body, w.prepared.upload}
	body_size, upload_size := len(frozen.body), len(frozen.upload)
	request_digest := w.subject.request
	reviews, opened := review.open_at(w.store.app, true)
	if !opened {return 3}
	w.reviews, w.review_open = reviews, true
	approval, ok := review.save(&w.reviews, w.subject, frozen, drive_now(nil))
	linked := drive_account_live(&w.store, home, w.account, w.scope)
	closed := drive_work_close(&w)
	if !ok || !linked || !closed {return service_error("noko: drive: review could not be saved\n", 1)}
	return drive_show_review(view, &approval, &request_digest, body_size, upload_size)
}

@(private)
drive_show_review :: proc(view: fp.Drive_View, approval: ^review.Approval, request_digest: ^review.Digest,
                          body_size, upload_size: int) -> int {
	buffer: [fc.MAX_RESULT_BYTES]u8
	w := strings.builder_from_bytes(buffer[:])
	id: [32]u8
	digest: [64]u8
	fmt.sbprintf(&w, "Operation: %s\nAccount: %s\nRole: drive:writer\nEffect: remote change\n",
	             office.identity(view.operation).qualified, view.account)
	selected := view
	selection := fp.drive_selection(&selected)
	for arg in selection.operands {
		name := office.drive_option_name(arg.option)
		if arg.flag {
			fmt.sbprintf(&w, "%s: true\n", name)
		} else if arg.option == .Content || len(arg.value) > 1024 {
			checksum := drive_hash(transmute([]u8)arg.value)
			hex: [64]u8
			fmt.sbprintf(&w, "%s: %d bytes sha256=%s\n", name, len(arg.value), drive_hex(checksum[:], hex[:]))
		} else {
			fmt.sbprintf(&w, "%s: %q\n", name, arg.value)
		}
	}
	if view.input_sha256 != "" {fmt.sbprintf(&w, "Input SHA-256: %s\n", view.input_sha256)}
	request_hex: [64]u8
	fmt.sbprintf(&w, "Request SHA-256: %s\nBody: %d bytes\nUpload: %d bytes\n",
	             drive_hex(request_digest[:], request_hex[:]), body_size, upload_size)
	fmt.sbprintf(&w, "Apply: %s\nConfirm: %s\nExpires: %d\n",
	             drive_hex(approval.id[:], id[:]), drive_hex(approval.confirmation[:], digest[:]), approval.expires)
	return help_write(strings.to_string(w))
}

@(private)
drive_review_status :: proc(request: Drive_CLI) -> int {
	_, scope, registered := drive_registry(request.grant.operation)
	id: review.ID
	if !registered || !drive_decode_hex(request.status, id[:]) {return 3}
	home, found := os.lookup_env_alloc("HOME", context.allocator)
	if !found {return 3}
	defer delete(home)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return 3}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	summary, st := saved_google_account_inspect(&store.credentials, request.grant.account, drive_now(nil))
	defer auth.summary_destroy(&summary)
	if st != .Ok || !drive_summary_ok(summary, scope) {return 3}
	store.binding.login = ([16]u8)(summary.login)
	binding := drive_authority(&store, request.grant.operation, request.grant.account, scope)
	row := office.identity(request.grant.operation)
	reviews, ready := review.open_at(store.app, false)
	if !ready {return 3}
	_, state := review.status(&reviews, id, {.Drive, row.qualified, binding}, drive_now(nil))
	review_closed := review.close(&reviews)
	linked := drive_account_live(&store, home, request.grant.account, scope)
	closed := gmail_workflow_store_close(&store)
	if state == .Unavailable || !review_closed || !linked || !closed {return 3}
	line: [128]u8
	return help_write(fmt.bprintf(line[:], "%v\n", state))
}
