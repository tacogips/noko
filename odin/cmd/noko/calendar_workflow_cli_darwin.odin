#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import catalog "../../catalog"
import clispec "../../catalog/clispec"
import auth "../../connectors/auth"
import cal "../../connectors/calendar"
import spec "../../connectors/calendar/spec"
import review "../../connectors/productivityreview"
import fp "../../flowplan"
import fr "../../flowrun"
import rh "../../runhost"

@(private, rodata)
CALENDAR_EXAMPLES := #partial [spec.ID]string{
	.Calendars = `{}`,
	.Events = `{"calendar":"primary"}`,
	.Event = `{"calendar":"primary","id":"E"}`,
	.Free_Busy = `{"body":"{\"timeMin\":\"2026-01-01T00:00:00Z\",\"timeMax\":\"2026-01-02T00:00:00Z\",\"items\":[{\"id\":\"primary\"}]}"}`,
	.Create = `{"calendar":"primary","body":"{\"summary\":\"Planning\",\"start\":{\"date\":\"2026-01-01\"},\"end\":{\"date\":\"2026-01-02\"}}"}`,
	.Update = `{"calendar":"primary","id":"E","body":"{\"summary\":\"Planning\"}"}`,
	.Delete = `{"calendar":"primary","id":"E"}`,
	.Raw_Read = `{"method":"GET","path":"calendars/primary/events?pageToken=next","access":"read"}`,
	.Raw_Write = `{"method":"PATCH","path":"calendars/primary/events/E?sendUpdates=none","access":"write","body":"{\"summary\":\"Planning\"}"}`,
	.Raw_Delete = `{"method":"DELETE","path":"calendars/primary/events/E","access":"write"}`,
}

@(private)
calendar_workflow_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {
		fr.native_ignore_sigpipe()
		for id in spec.ID {
			row := spec.get(id)
			if row.id == .Invalid {continue}
			if help_write(row.name) != 0 || help_write("\n") != 0 {return 1, true}
		}
		return 0, true
	}
	if len(args) != 4 || args[2] != "--help" || args[3] != "--operation" {return 0, false}
	row := spec.get(spec.resolve(args[1]))
	if row.id == .Invalid {return calendar_workflow_error("Unknown saved Calendar operation.", 2), true}
	fr.native_ignore_sigpipe()
	role, effect, account := "writer", "write", "cw"
	if row.effect == .Delete {effect = "delete"}
	if row.effect == .Read {role, effect, account = "reader", "read", "cr"}
	if row.id == .Raw_Read {role = "reader for auto/read, writer for write"}
	line := fmt.aprintf("calendar.%s (role %s, effect %s)\nGrant: --connector-grant calendar.%s@%s\nOperands:",
		row.name, role, effect, row.name, account)
	defer delete(line)
	if line == "" || help_write(line) != 0 {return 1, true}
	if row.allowed == {} && help_write(" none") != 0 {return 1, true}
	for name, key in spec.NAMES {
		if key not_in row.allowed {continue}
		if help_write(" ") != 0 || help_write(name) != 0 {return 1, true}
		if key not_in row.required && help_write(" (optional)") != 0 {return 1, true}
	}
	example := fmt.aprintf("\nOffline fixture native object:\n{{\"op\":\"calendar.%s\",\"version\":1,\"account\":\"%s\",\"operands\":%s}}\n",
		row.name, account, CALENDAR_EXAMPLES[row.id])
	defer delete(example)
	if example == "" || help_write(example) != 0 {return 1, true}
	if row.effect == .Read {return help_write("Run with the exact Calendar grant.\n"), true}
	tail := fmt.aprintf("Review: noko connector calendar %s --account %s --grant %s --plan --snapshot TOKEN --step STEP\n" +
		"Run and resume with --connector-apply ID --connector-confirm DIGEST.\n" +
		"Status: noko connector calendar %s --account %s --grant %s --status ID\n",
		row.name, account, row.name, row.name, account, row.name)
	defer delete(tail)
	if tail == "" {return 1, true}
	return help_write(tail), true
}

@(private)
Calendar_CLI_Options :: struct {
	id: spec.ID,
	account, snapshot, step, status: string,
}

@(private)
calendar_cli_options :: proc(args: []string) -> (Calendar_CLI_Options, bool) {
	if len(args) < 2 {return {}, false}
	row := spec.get(spec.resolve(args[1]))
	if row.id == .Invalid || row.effect == .Read {return {}, false}
	options := Calendar_CLI_Options{id = row.id}
	grant: string
	plan := false
	for i := 2; i < len(args); i += 1 {
		flag := args[i]
		if flag == "--plan" {
			if plan {return {}, false}
			plan = true
			continue
		}
		field: ^string
		switch flag {
		case "--account": field = &options.account
		case "--grant": field = &grant
		case "--snapshot": field = &options.snapshot
		case "--step": field = &options.step
		case "--status": field = &options.status
		case: return {}, false
		}
		i += 1
		if i >= len(args) || args[i] == "" || strings.has_prefix(args[i], "--") || field^ != "" {return {}, false}
		field^ = args[i]
	}
	if grant != row.name || !spec.account_valid(options.account) {return {}, false}
	if options.status != "" {
		id: review.ID
		return options, !plan && options.snapshot == "" && options.step == "" && cal.review_unhex(options.status, id[:]) && id != {}
	}
	return options, plan && options.snapshot != "" && rh.catalog_id_valid(options.step)
}

@(private)
calendar_workflow_run_cli :: proc(args: []string) -> (int, bool) {
	if code, handled := calendar_workflow_help(args); handled {return code, true}
	options, ok := calendar_cli_options(args)
	if !ok {return calendar_workflow_error("Invalid saved Calendar arguments. See --help --operations.", 2), true}
	fr.native_ignore_sigpipe()
	if options.status != "" {return calendar_workflow_status(options), true}
	return with_service_step(options.snapshot, options.step, &options, calendar_review_visit), true
}

@(private)
calendar_workflow_error :: proc(text: string, code: int) -> int {
	_, _ = os.write_string(os.stderr, "noko: Calendar: ")
	_, _ = os.write_string(os.stderr, text)
	_, _ = os.write_string(os.stderr, "\n")
	return code
}

@(private)
calendar_review_visit :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, view: fp.Native_View) -> int {
	options := (^Calendar_CLI_Options)(ctx)
	v, ok := view.(fp.Calendar_View)
	if op != .Calendar || !ok || !fp.calendar_view_valid(v) ||
	   v.account != options.account || v.selection.id != options.id ||
	   spec.get(v.selection.id).effect == .Read {return calendar_workflow_error("Snapshot operation or account refused.", 3)}
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return calendar_workflow_error("Account unavailable.", 3)}
	defer delete(home)
	return calendar_review_at(home, v, preview)
}

@(private)
calendar_review_at :: proc(home: string, v: fp.Calendar_View, preview: rh.Native_Connector_Preview) -> int {
	if !calendar_preview_shape(preview) || !fp.calendar_view_valid(v) {
		return calendar_workflow_error("Snapshot refused.", 3)
	}
	a: mem.Dynamic_Arena
	mem.dynamic_arena_init(&a)
	defer mem.dynamic_arena_destroy(&a)
	allocator := mem.dynamic_arena_allocator(&a)
	prepared, st := cal.prepare_saved(v.selection, v.account, allocator)
	if st != .Ok || spec.get(v.selection.id).effect == .Read {
		return calendar_workflow_error("Invalid saved request.", 2)
	}
	if _, valid := cal.saved_registry(v.selection); !valid {return calendar_workflow_error("Invalid registry row.", 3)}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return calendar_workflow_error("Account unavailable.", 3)}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	sum, inspected := saved_google_account_inspect(&store.credentials, v.account, gmail_workflow_now(nil))
	defer auth.summary_destroy(&sum)
	if inspected != .Ok || !calendar_summary_valid(v, sum) {return calendar_workflow_error("Writer sign-in required.", 3)}
	subject := calendar_subject(v, preview, cal.saved_request_digest(&prepared), calendar_binding(v, &store, sum.login))
	if subject.family == .Invalid {return calendar_workflow_error("Snapshot refused.", 3)}
	subject.operation = fmt.aprintf("calendar.%s", spec.get(v.selection.id).name, allocator = allocator)
	frozen, frozen_st := cal.freeze_saved(&prepared, allocator)
	if frozen_st != .Ok {return calendar_workflow_error("Cannot freeze request.", 2)}
	details, summarized := cal.saved_summary(&frozen, context.allocator)
	if !summarized {return calendar_workflow_error("Cannot summarize request.", 2)}
	defer delete(details)
	if !calendar_account_current(home, &store, v, sum.login) {return calendar_workflow_error("Account changed.", 3)}
	if !calendar_preview_current(preview.snapshot) {return calendar_workflow_error("Snapshot changed.", 3)}
	r: cal.Review_Store
	if !cal.review_open(store.app, true, &r) {return calendar_workflow_error("Review store unavailable.", 1)}
	p, saved := cal.review_save(&r, subject, &frozen, gmail_workflow_now(nil))
	review_closed := cal.review_close(&r)
	root_live := calendar_account_current(home, &store, v, sum.login)
	root_closed := gmail_workflow_store_close(&store)
	if !saved || !review_closed || !root_live || !root_closed || !calendar_preview_current(preview.snapshot) {return calendar_workflow_error("Review could not be saved.", 1)}
	method, uri, body := cal.saved_request(&frozen)
	id_hex: [32]u8
	confirm_hex, request_hex, body_hex: [64]u8
	body_digest := cal.saved_bytes_digest(body)
	text := fmt.aprintf("Operation: %s\nAccount: %s\nRole: writer\nRequest: %s %q\n" +
		"Body bytes: %d\nBody SHA-256: %s\nRequest SHA-256: %s\n%s" +
		"ID: %s\nConfirmation: %s\nExpires: %d\n",
		subject.operation, v.account, method, uri, len(body), cal.review_hex(body_digest[:], body_hex[:]),
		cal.review_hex(p.frozen[:], request_hex[:]), string(details[:]), cal.review_hex(p.id[:], id_hex[:]),
		cal.review_hex(p.confirmation[:], confirm_hex[:]), i64(p.expires), allocator = allocator)
	if text == "" {return calendar_workflow_error("Review could not be rendered.", 1)}
	return help_write(text)
}

@(private)
calendar_workflow_status :: proc(options: Calendar_CLI_Options) -> int {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return calendar_workflow_error("Account unavailable.", 3)}
	defer delete(home)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return calendar_workflow_error("Account unavailable.", 3)}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	v := fp.Calendar_View{version = spec.VERSION, account = options.account, selection = {id = options.id}}
	sum, inspected := saved_google_account_inspect(&store.credentials, options.account, gmail_workflow_now(nil))
	defer auth.summary_destroy(&sum)
	if inspected != .Ok || !calendar_summary_valid(v, sum) {return calendar_workflow_error("Account refused.", 3)}
	binding := calendar_binding(v, &store, sum.login)
	r: cal.Review_Store
	if !cal.review_open(store.app, false, &r) {return calendar_workflow_error("Review unavailable.", 3)}
	defer if r.dir >= 0 {_ = cal.review_close(&r)}
	id: review.ID
	if !cal.review_unhex(options.status, id[:]) {return calendar_workflow_error("Invalid review ID.", 2)}
	p, loaded := cal.review_load(&r, id)
	if !loaded || binding == {} || p.operation != options.id || p.binding != binding {
		return calendar_workflow_error("Review refused.", 3)
	}
	status, receipt := cal.review_status(&r, &p, gmail_workflow_now(nil))
	review_closed := cal.review_close(&r)
	root_live := calendar_account_current(home, &store, v, sum.login)
	root_closed := gmail_workflow_store_close(&store)
	if !review_closed || !root_live || !root_closed || status == .Unavailable {
		return calendar_workflow_error("Review unavailable.", 3)
	}
	var_id := receipt.id[:]
	for c, i in var_id {
		if c == 0 {var_id = var_id[:i]; break}
	}
	digest: [64]u8
	line := fmt.aprintf("Status: %v\nCount: %d\nResult bytes: %d\nResult SHA-256: %s\nEvent ID: %s\n",
		status, u64(receipt.count), u64(receipt.bytes), cal.review_hex(receipt.result[:], digest[:]), string(var_id))
	defer delete(line)
	if line == "" {return 1}
	return help_write(line)
}

@(private)
calendar_account_current :: proc(home: string, store: ^Gmail_Workflow_Store, v: fp.Calendar_View, login: auth.Login) -> bool {
	if !gmail_workflow_store_live(store, home) {return false}
	sum, st := saved_google_account_inspect(&store.credentials, v.account, gmail_workflow_now(nil))
	defer auth.summary_destroy(&sum)
	return st == .Ok && calendar_summary_valid(v, sum) && sum.login == login &&
	       gmail_workflow_store_live(store, home)
}

@(private)
calendar_preview_current :: proc(coord: rh.Catalog_Coord) -> bool {
	root, bound := catalog_read_root()
	if !bound {return false}
	rights := clispec.rights_of(.Export)
	caller := catalog.Caller{principal = rh.NATIVE_CATALOG_OWNER, read = rights.read, source = rights.source}
	a := context.allocator
	state := Catalog_Run_State{
		root = root,
		expected = catalog.Snapshot{authority = coord.authority, id = coord.id, sequence = coord.sequence},
	}
	owner, opened := catalog.open(root, .Existing, a)
	status := rh.Catalog_Status.Io
	if opened == .None {
		state.owner = owner
		owner = {}
		status = catalog_run_current_head(&state.owner, caller, state.expected, a)
		if !catalog_run_close_owner(&state) {status = .Io}
	}
	if state.retained {return false}
	closed := catalog_close_root_checked(root)
	return closed && status == .Ok
}
