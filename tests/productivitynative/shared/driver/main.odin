package main

import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../../../odin/connectors/auth"
import google "../../../../odin/connectors/google"
import office "../../../../odin/connectors/googledocs"
import spec "../../../../odin/connectors/googledocs/spec"
import review "../../../../odin/connectors/productivityreview"
import secret "../../../../odin/connectors/secret"
import transport "../../../../odin/connectors/transport"
import http "../../../../vendor/odin-http-client/odin/http"

Peer :: struct {host: string, port: u16}
Config :: struct {
	app, account, operation, action: string,
	input, input_digest, output: string,
	// Custody probes can vary the opened name and grant independently of the selection.
	opened_input, read_grant: string,
	apply, confirm, binding, scope: string,
	expires, clock: i64,
	swap: string,
	serial: u32,
	replace, unsynced: bool,
	roots: []string,
	peers: []Peer,
}

Context :: struct {
	config: ^Config,
	app: posix.FD,
	identity: posix.stat_t,
	deadline: time.Tick,
}

active :: proc(ctx: rawptr) -> bool {
	owner := (^Context)(ctx)
	return time.tick_diff(time.tick_now(), owner.deadline) > 0
}

linked :: proc(ctx: rawptr) -> bool {
	state := (^Context)(ctx)
	name, err := strings.clone_to_cstring(state.config.app, context.allocator)
	if err != nil {return false}
	defer delete(name)
	info: posix.stat_t
	return active(ctx) && posix.lstat(name, &info) == .OK && posix.S_ISDIR(info.st_mode) &&
	       info.st_ino == state.identity.st_ino && info.st_dev == state.identity.st_dev
}

wall :: proc(ctx: rawptr) -> i64 {
	n := (^Context)(ctx).config.clock
	return n if n != 0 else office.saved_wall_now(nil)
}

put :: proc(config: ^Config) -> bool {
	root, err := strings.concatenate({config.app, "/credentials"}, context.allocator)
	if err != nil {return false}
	defer delete(root)
	store, st := auth.open(root, true)
	if st != .Ok {return false}
	defer auth.close(&store)
	token, token_ok := secret.make_secret("canary-office-access")
	refresh, refresh_ok := secret.make_secret("canary-office-refresh")
	private, private_ok := secret.make_secret("canary-office-client")
	defer secret.destroy(&token)
	defer secret.destroy(&refresh)
	defer secret.destroy(&private)
	if !token_ok || !refresh_ok || !private_ok {return false}
	_, written := auth.put(&store, google.SERVICE, config.account, {
		access = token, refresh_key = refresh, client_private = private, client_id = "fixture-office",
		expires_at = config.expires, scopes = config.scope,
	})
	return written == .Ok
}

selection :: proc(c: ^Config, into: ^[5]spec.Operand) -> (spec.Selection, google.Need, bool) {
	op := spec.lookup(c.operation)
	n := 0
	need: google.Need
	#partial switch op {
	case .Document_Create:
		into[0] = {.Title, "Fixture", false}
		n, need = 1, {.Docs, .Writer}
	case .Document_Update:
		into[0], into[1] = {.Document_Id, "doc_A", false}, {.Json_File, c.input, false}
		n, need = 2, {.Docs, .Writer}
	case .Spreadsheet_Filter:
		into[0], into[1] = {.Spreadsheet_Id, "sheet_A", false}, {.Input_File, c.input, false}
		n, need = 2, {.Sheets, .Reader}
	case .Files_List:
		into[0], into[1], into[2] = {.Page_All, "", true}, {.Max_Pages, "2", false}, {.Page_Token, "seed", false}
		n, need = 3, {.Drive, .Reader}
	case .Files_Download:
		into[0], into[1] = {.File_Id, "file_A", false}, {.Output, c.output, false}
		n, need = 2, {.Drive, .Reader}
		if c.replace {
			into[2], n = {.Overwrite, "", true}, 3
		}
	case .Files_Upload:
		into[0], into[1] = {.Input, c.input, false}, {.Name, "fixture.bin", false}
		into[2], into[3] = {.Parent_Id, "parent_A", false}, {.Mime_Type, "application/octet-stream", false}
		n, need = 4, {.Drive, .Writer}
	case: return {}, {}, false
	}
	return {spec.VERSION, op, c.account, into[:n], c.input_digest}, need, true
}

print_status :: proc(state: review.State) {
	fmt.println(state)
}

run :: proc(config: ^Config) -> bool {
	name, err := strings.clone_to_cstring(config.app, context.allocator)
	if err != nil {return false}
	defer delete(name)
	fd := posix.open(name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {return false}
	defer posix.close(fd)
	owner := Context{config = config, app = fd, deadline = time.tick_add(time.tick_now(), 20 * time.Second)}
	if posix.fstat(fd, &owner.identity) != .OK {return false}
	variables: [5]spec.Operand
	selected, need, valid := selection(config, &variables)
	if !valid {return false}
	root := transport.Live_Admission{&owner, linked}
	account, bound := office.saved_account_open(fd, config.account, need, root)
	if !bound {fmt.println("Refused"); return true}
	defer office.saved_account_close(&account)
	reviews, opened := review.open_at(fd, config.action == "plan" || config.action == "bind")
	if !opened {fmt.println("Refused"); return true}
	defer review.close(&reviews)
	now := wall(&owner)
	apply: review.ID
	confirm: review.Digest
	binding: [32]u8
	if config.apply != "" && !review.hex_decode(config.apply, apply[:]) ||
	   config.confirm != "" && !review.hex_decode(config.confirm, confirm[:]) ||
	   config.binding != "" && !review.hex_decode(config.binding, binding[:]) {
		return false
	}
	if config.action == "status" || config.action == "reopen" {
		principal, ok := office.saved_principal(selected.operation, &account)
		if !ok {return false}
		if config.action == "status" {
			_, result := review.status(&reviews, apply, principal, now)
			print_status(result)
			return true
		}
		preview := review.digest(transmute([]u8)string("fixture catalog preview"))
		rights := review.digest(transmute([]u8)string("fixture explicit rights"))
		bound := office.saved_rights_binding(principal.principal, rights)
		approval, request, recovered := review.inspect_reopen(&reviews, apply, principal, bound, preview, now)
		if !recovered || !review.equal(approval.confirmation, confirm) {fmt.println("Refused"); return true}
		subject := review.Subject{principal.family, principal.operation, principal.principal, bound, preview, request}
		fmt.println("Verified" if office.saved_binding(subject, approval) == binding else "Refused")
		return true
	}
	paths, st := office.saved_paths(selected)
	if st != .Ok {fmt.println(st); return true}
	input: office.Saved_Input
	sink: office.Saved_Sink
	defer office.saved_input_close(&input)
	defer office.saved_sink_close(&sink)
	input_ptr: ^office.Saved_Input
	sink_ptr: ^office.Saved_Sink
	inputs: office.Inputs
	if paths.input != "" {
		path := config.opened_input if config.opened_input != "" else paths.input
		grant := config.read_grant if config.read_grant != "" else path
		loaded, state := office.saved_input_open(path, grant, paths.input_sha256,
		                                         paths.input_limit, root, context.allocator)
		if state != .Ok {fmt.println(state); return true}
		input = loaded
		input_ptr = &input
		inputs.bytes, inputs.input = office.saved_input_bytes(&input)
	}
	if paths.output != "" {
		overwrite := paths.output if paths.overwrite else ""
		opened_sink, state := office.saved_sink_open(paths.output, paths.output, overwrite, paths.overwrite, root)
		if state != .Ok {fmt.println(state); return true}
		sink = opened_sink
		sink_ptr = &sink
		inputs.sink = office.saved_sink_description(&sink)
	}
	plan, prepared := office.prepare_saved(selected, inputs, context.allocator)
	if prepared != .Ok {fmt.println(prepared); return true}
	defer office.prepared_destroy(&plan)
	preview := review.digest(transmute([]u8)string("fixture catalog preview"))
	rights := review.digest(transmute([]u8)string("fixture explicit rights"))
	subject, belongs := office.saved_subject(&plan, &account, preview, rights)
	if !belongs {return false}
	out: strings.Builder
	defer strings.builder_destroy(&out)
	if config.action == "plan" || config.action == "bind" {
		approval: review.Approval
		if config.action == "plan" {
			headers: [4]http.Field
			scratch: [80]u8
			req, ok := office.saved_request(&plan, &headers, &scratch)
			if !ok {return false}
			approval, ok = review.save(&reviews, subject, {req.body, req.upload}, now)
			if !ok || !office.write_saved_preview(&plan, approval, &out) {return false}
			fmt.print(strings.to_string(out))
		}
		combined := office.saved_binding(subject, approval)
		encoded: [64]u8
		if !review.hex_encode(combined[:], encoded[:]) {return false}
		fmt.println(string(encoded[:]))
		return true
	}
	if config.action != "run" {return false}
	roots: cert_store.Store
	cert_store.init(&roots)
	defer cert_store.destroy(&roots)
	for path in config.roots {
		pem, why := os.read_entire_file(path, context.allocator)
		if why != nil {return false}
		defer delete(pem)
		if cert_store.append_pem(&roots, pem) != nil {return false}
	}
	grants: [5]transport.Test_Grant
	if len(config.peers) > len(grants) {return false}
	for peer, i in config.peers {grants[i] = {peer.host, {127, 0, 0, 1}, peer.port, false}}
	test := transport.Test_Setup{grants = grants[:len(config.peers)], roots = &roots}
	oauth, api: transport.Client
	if transport.client_open(&oauth, {hosts = {"oauth2.googleapis.com"}, test = &test}) != .None {return false}
	defer transport.client_close(&oauth)
	if transport.client_open(&api, {hosts = office.HOSTS[:], test = &test}) != .None {return false}
	defer transport.client_close(&api)
	cancel: transport.Cancel
	dispatch := office.Office_Dispatch{
		account = &account, oauth = &oauth, api = &api,
		policy = {ctx = &owner, active = active, live = linked, deadline = owner.deadline, now = wall, cancel = &cancel},
		input = input_ptr, sink = sink_ptr, reviews = &reviews, preview = preview, rights = rights,
		binding = binding, apply = apply, confirm = confirm,
		physical = {policy = rights, device = u64be(owner.identity.st_dev), inode = u64be(owner.identity.st_ino),
		            run = 17, step = 2, serial = u32be(config.serial)},
	}
	if config.swap != "" {
		dispatch.save_probe = {
			data = config,
			at = proc(ctx: rawptr, step: transport.Save_Step) -> bool {
				if step != .Publish {return true}
				c := (^Config)(ctx)
				old, src := strings.clone_to_cstring(c.swap, context.allocator)
				if src != nil {return false}
				defer delete(old)
				target, dst := strings.clone_to_cstring(c.output, context.allocator)
				if dst != nil {return false}
				defer delete(target)
				return posix.rename(old, target) == 0
			},
		}
	} else if config.unsynced {
		dispatch.save_probe.at = proc(_: rawptr, step: transport.Save_Step) -> bool {return step != .Sync_Dir}
	}
	result := office.execute_bound_saved(&plan, &dispatch, &out)
	fmt.println(result.status)
	fmt.print(strings.to_string(out))
	return true
}

main :: proc() {
	if len(os.args) != 2 {os.exit(2)}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	if err != nil {os.exit(2)}
	defer delete(data)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	config: Config
	if json.unmarshal(data, &config, allocator = mem.dynamic_arena_allocator(&arena)) != nil {os.exit(2)}
	ok := put(&config) if config.action == "put" else run(&config)
	if !ok {os.exit(2)}
}
