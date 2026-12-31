#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../../connectors/auth"
import gmail "../../connectors/gmail"
import ga "../../connectors/gmail/spec"
import gw "../../connectors/gmailwrite"
import hex "../../connectors/gmailwrite/intent"
import review "../../connectors/productivityreview"
import transport "../../connectors/transport"
import fp "../../flowplan"
import fr "../../flowrun"
import rh "../../runhost"

@(private, rodata)
GMAIL_ACTION_ALLOW := [ga.Allowance]string{
	.None = "",
	.Send = "--allow-send",
	.Modify = "--allow-modify",
	.Delete = "--allow-delete",
	.Labels = "--allow-labels",
	.Import = "--allow-import",
	.Insert = "--allow-insert",
}

@(private, rodata)
GMAIL_ACTION_ROLE := [ga.Role]string{
	.Invalid = "", .Reader = "gmail:reader", .Draft = "gmail:draft", .Sender = "gmail:sender",
	.Threads = "gmail:threads", .Message_Box = "gmail:message-box",
}

@(private, rodata)
GMAIL_ACTION_EFFECT := [ga.Effect]string{.Invalid = "", .Read = "read", .Write = "write", .Delete = "delete", .Send = "send"}

@(private)
gmail_action_workflow_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 3 || args[0] != "gmail" {return 0, false}
	if len(args) == 3 && args[1] == "--help" && args[2] == "--operations" {
		b, err := strings.builder_make(context.allocator)
		if err != nil {return 1, true}
		defer strings.builder_destroy(&b)
		fmt.sbprintf(&b, "Gmail saved workflow operations\n\n")
		for op in ga.ID {
			row := ga.get(op)
			if row.id == .Invalid {continue}
			fmt.sbprintf(&b, "  %-28s %s  %s\n", row.name, GMAIL_ACTION_ROLE[row.role], GMAIL_ACTION_EFFECT[row.effect])
		}
		fmt.sbprintf(&b, "\nUse noko connector gmail OP --help --operation for operands and grants.\n")
		return help_write(strings.to_string(b)), true
	}
	simple := len(args) == 3 && (args[2] == "--help" || args[2] == "-h")
	detailed := len(args) == 4 && args[2] == "--help" && args[3] == "--operation"
	row := ga.get(ga.resolve(args[1]))
	if row.id == .Invalid || (!simple && !detailed) {return 0, false}
	b, err := strings.builder_make(context.allocator)
	if err != nil {return 1, true}
	defer strings.builder_destroy(&b)
	fmt.sbprintf(&b, "gmail.%s\n\nLogin %s\nEffect %s\nSaved operands", row.name, GMAIL_ACTION_ROLE[row.role], GMAIL_ACTION_EFFECT[row.effect])
	for opt in ga.Option {
		if opt in row.required {fmt.sbprintf(&b, " %s", ga.NAMES[opt])}
		if opt in row.optional {fmt.sbprintf(&b, " [%s]", ga.NAMES[opt])}
	}
	fmt.sbprintf(&b, "\n\nRun grant --connector-grant gmail.%s@ACCOUNT", row.name)
	if row.id == .Digest {fmt.sbprintf(&b, " --connector-store-read")}
	if row.id == .Attachment_Get {fmt.sbprintf(&b, " [--connector-create-grant SAVE]")}
	if row.effect != .Read {
		fmt.sbprintf(&b, " --connector-apply ID --connector-confirm DIGEST")
		gmail_action_help_rights(row, &b)
	}
	fmt.sbprintf(&b, "\n")
	if row.id == .Send_Draft {
		fmt.sbprintf(&b, "\nSaved draft submission is held pending provider support for atomic draft-content binding.\n")
	} else if row.effect != .Read {
		fmt.sbprintf(&b, "\nReview with noko connector gmail %s --account ACCOUNT --grant %s --plan --snapshot TOKEN --step STEP",
			row.name, row.name)
		gmail_action_help_rights(row, &b)
		if .Mail_Hash in row.required {fmt.sbprintf(&b, " --mail -")}
		if .Raw_Hash in row.required {fmt.sbprintf(&b, " --raw -")}
		fmt.sbprintf(&b, "\nStatus with noko connector gmail %s --account ACCOUNT --grant %s --status ID\n", row.name, row.name)
	}
	if row.effect == .Read {
		fmt.sbprintf(&b, "\nOffline run with a seeded %s fixture account and saved snapshot\n", GMAIL_ACTION_ROLE[row.role])
		fmt.sbprintf(&b, "  noko workflow run --store /private/fixture/runs --run-id 11 --catalog-snapshot TOKEN --authorize-launch --connector-grant gmail.%s@fixture", row.name)
		if row.id == .Digest {fmt.sbprintf(&b, " --connector-store-read")}
		fmt.sbprintf(&b, "\n")
	}
	return help_write(strings.to_string(b)), true
}

@(private)
gmail_action_help_rights :: proc(row: ga.Row, b: ^strings.Builder) {
	if GMAIL_ACTION_ALLOW[row.allowance] != "" {fmt.sbprintf(b, " %s", GMAIL_ACTION_ALLOW[row.allowance])}
	if row.reader != "" {fmt.sbprintf(b, " --connector-reader-grant %s", row.reader)}
	if row.allowance == .Modify || row.allowance == .Delete || row.allowance == .Labels {
		fmt.sbprintf(b, " --connector-target TARGET")
	}
}

@(private)
Gmail_Action_CLI :: struct {
	grant: rh.Gmail_Action_Grant,
	snapshot, step: string,
	status: review.ID,
	plan: bool,
}

@(private)
Gmail_Action_CLI_Flag :: enum {Account, Grant, Plan, Snapshot, Step, Mail, Raw, Status, Allow, Reader, Target}

@(private)
gmail_action_cli_parse :: proc(args: []string) -> (Gmail_Action_CLI, bool) {
	if len(args) < 2 || args[0] != "gmail" {return {}, false}
	row := ga.get(ga.resolve(args[1]))
	if row.id == .Invalid || row.effect == .Read || row.id == .Send_Draft {return {}, false}
	out := Gmail_Action_CLI{grant = {operation = row.id}}
	seen: bit_set[Gmail_Action_CLI_Flag]
	for i := 2; i < len(args); i += 1 {
		flag: Gmail_Action_CLI_Flag
		arg := args[i]
		switch arg {
		case "--account": flag = .Account
		case "--grant": flag = .Grant
		case "--plan": flag = .Plan
		case "--snapshot": flag = .Snapshot
		case "--step": flag = .Step
		case "--mail": flag = .Mail
		case "--raw": flag = .Raw
		case "--status": flag = .Status
		case "--connector-reader-grant": flag = .Reader
		case "--connector-target": flag = .Target
		case:
			if GMAIL_ACTION_ALLOW[row.allowance] == "" || arg != GMAIL_ACTION_ALLOW[row.allowance] {return {}, false}
			flag = .Allow
		}
		if flag in seen {return {}, false}
		seen += {flag}
		if flag == .Plan {out.plan = true; continue}
		if flag == .Allow {out.grant.allowance = rh.Productivity_Allowance(row.allowance); continue}
		i += 1
		if i == len(args) || args[i] == "" {return {}, false}
		value := args[i]
		switch flag {
		case .Account:
			if !ga.account_name(value) {return {}, false}
			out.grant.account = value
		case .Grant:
			if value != row.name {return {}, false}
		case .Snapshot:
			if _, ok := rh.catalog_token_parse(value); !ok {return {}, false}
			out.snapshot = value
		case .Step:
			if !rh.catalog_id_valid(value) {return {}, false}
			out.step = value
		case .Mail, .Raw:
			if value != "-" {return {}, false}
		case .Status:
			if !hex.hex_decode(value, out.status[:]) || out.status == {} {return {}, false}
		case .Reader:
			if value != row.reader {return {}, false}
			out.grant.reader_grant, out.grant.has_reader = value, true
		case .Target:
			out.grant.target, out.grant.has_target = value, true
		case .Allow, .Plan:
		}
	}
	if !out.plan {return out, seen == {.Account, .Grant, .Status}}
	required := bit_set[Gmail_Action_CLI_Flag]{.Account, .Grant, .Plan, .Snapshot, .Step}
	if .Mail_Hash in row.required {required += {.Mail}}
	if .Raw_Hash in row.required {required += {.Raw}}
	if row.allowance != .None {required += {.Allow}}
	if row.reader != "" {required += {.Reader}}
	if row.allowance == .Modify || row.allowance == .Delete || row.allowance == .Labels {required += {.Target}}
	return out, seen == required
}

@(private)
gmail_action_workflow_run_cli :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != "gmail" || ga.resolve(args[1]) == .Invalid {return 0, false}
	if ga.resolve(args[1]) == .Send_Draft {
		return service_error("noko: gmail: atomic draft-content binding unavailable\n", 3), true
	}
	s, valid := gmail_action_cli_parse(args)
	if !valid {return service_error("noko: gmail: invalid saved action arguments\n", 2), true}
	fr.native_ignore_sigpipe()
	if s.plan {return with_service_step(s.snapshot, s.step, &s, gmail_action_preview_cli), true}
	return gmail_action_status_cli(s), true
}

@(private)
gmail_action_preview_cli :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, input: fp.Native_View) -> int {
	if op != .Gmail_Action {return 3}
	v, typed := input.(fp.Gmail_Action_View)
	s := (^Gmail_Action_CLI)(ctx)
	if !typed || !rh.gmail_action_review_matches(&s.grant, v) {return 3}
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return 3}
	defer delete(home)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return 3}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	binding, bound := gmail_action_inspect(home, &store, v.operation, v.account)
	if !bound {return 3}
	row := ga.get(v.operation)
	bytes: []u8
	used := 0
	limit := 0
	if .Mail_Hash in row.required {limit = gw.MAX_MAIL_FILE}
	if .Raw_Hash in row.required {limit = gw.SAVED_MAX_RAW_INPUT}
	if limit != 0 {
		input_bytes, err := make([]u8, limit + 1)
		if err != nil {return 1}
		bytes = input_bytes
	}
	defer if len(bytes) != 0 {
		mem.zero_explicit(raw_data(bytes), len(bytes))
		delete(bytes)
	}
	if len(bytes) != 0 {
		n, read := connector_gmail_read(bytes)
		if !read {return 3}
		used = n
	}
	cancel: transport.Cancel
	// lifetime: the private review borrows this session and store through
	// the synchronous original read and the transport watchdog's join.
	session := Gmail_Action_Session{home = home, view = v, store = &store, expected = binding, cancel = &cancel,
		deadline = time.tick_add(time.tick_now(), rh.GMAIL_READ_LIMIT)}
	defer auth.lease_destroy(&session.lease)
	mail, token: transport.Client
	defer transport.client_close(&mail)
	defer transport.client_close(&token)
	env := gmail_action_env(&session, &mail, context.allocator)
	if row.reader != "" {
		if !gmail_action_clients(&mail, &token) {return 1}
		session.token_client = &token
	}
	summary, summary_error := strings.builder_make(context.allocator)
	if summary_error != nil {return 1}
	defer {
		if len(summary.buf) != 0 {mem.zero_explicit(raw_data(summary.buf), len(summary.buf))}
		strings.builder_destroy(&summary)
	}
	req := gmail_action_request(v, s.grant.target)
	payload, result := gw.saved_prepare(req, bytes[:used], &env, &summary, context.allocator)
	defer gw.saved_plan_destroy(&payload)
	if result.st != .Ok {return 3}
	request, valid := gw.saved_request_digest(req, payload.original, payload.body, payload.upload)
	current, still_bound := gmail_action_inspect(home, &store, v.operation, v.account)
	if !valid || !still_bound || current != binding {return 3}
	account := gmail_action_account_digest(binding, v.operation, v.account)
	plan := Gmail_Action_Review{operation = u8(v.operation), account = account,
		binding = gmail_action_rights_digest(account, &s.grant, {}), preview = gmail_action_preview_digest(preview),
		request = request, issue = i64be(gmail_workflow_now(nil))}
	dir := gmail_action_review_open(store.app, true)
	if dir < 0 {return 1}
	key: Gmail_Action_Key
	defer mem.zero_explicit(&key, size_of(key))
	saved := gmail_action_review_key(dir, true, &key) && gmail_action_review_save(dir, &key, &plan, &payload)
	linked := gmail_action_review_linked(store.app, dir)
	closed := posix.close(dir) == .OK
	if !gmail_workflow_store_close(&store) || !saved || !linked || !closed {return 1}
	id: [32]u8
	tag, request_hex: [64]u8
	line, err := strings.builder_make(context.allocator)
	if err != nil {return 1}
	defer {
		if len(line.buf) != 0 {mem.zero_explicit(raw_data(line.buf), len(line.buf))}
		strings.builder_destroy(&line)
	}
	header: [1024]u8
	prefix := fmt.bprintf(header[:], "{{\"id\":\"%s\",\"confirmation\":\"%s\",\"account\":\"%s\",\"role\":\"%s\",\"operation\":\"%s\",\"step\":\"%s\",\"requestSha256\":\"%s\",\"expiresAt\":%d,\"change\":",
		hex.hex_encode(plan.id[:], id[:]), hex.hex_encode(plan.tag[:], tag[:]), v.account, GMAIL_ACTION_ROLE[row.role],
		row.name, preview.step, hex.hex_encode(request[:], request_hex[:]), i64(plan.end))
	if !gmail.write_whole(&line, prefix, strings.to_string(summary), "}\n") {return 1}
	return help_write(strings.to_string(line))
}

@(private, rodata)
GMAIL_ACTION_STATES := [review.State]string{
	.Unavailable = "unavailable", .Ready = "ready", .Expired = "expired", .Unknown = "outcome_unknown",
	.Rejected = "rejected", .Accepted_Unread = "accepted_unread", .Pending = "pending",
	.Partial = "partial", .Applied = "applied", .Not_Sent = "not_sent",
}

@(private)
gmail_action_status_cli :: proc(s: Gmail_Action_CLI) -> int {
	home, present := os.lookup_env_alloc("HOME", context.allocator)
	if !present {return 3}
	defer delete(home)
	store, opened := gmail_workflow_store_open(home)
	if !opened {return 3}
	defer if store.app_open {_ = gmail_workflow_store_close(&store)}
	op, account := s.grant.operation, s.grant.account
	binding, bound := gmail_action_inspect(home, &store, op, account)
	if !bound {return 3}
	dir := gmail_action_review_open(store.app, false)
	if dir < 0 {return 3}
	key: Gmail_Action_Key
	defer mem.zero_explicit(&key, size_of(key))
	state := review.State.Unavailable
	evidence: review.Receipt
	if gmail_action_review_key(dir, false, &key) {
		record, ok := gmail_action_review_load(dir, &key, s.status)
		if ok && record.operation == u8(op) && record.account == gmail_action_account_digest(binding, op, account) {
			evidence, state = gmail_action_review_status(dir, &key, &record)
		}
	}
	linked := gmail_action_review_linked(store.app, dir)
	closed := posix.close(dir) == .OK
	if !gmail_workflow_store_close(&store) || !linked || !closed {return 1}
	if state == .Unavailable {return 3}
	id := s.status
	id_text: [32]u8
	safe, _, _ := strings.partition(string(evidence.id[:]), "\x00")
	line: [512]u8
	return help_write(fmt.bprintf(line[:], "{{\"account\":\"%s\",\"operation\":\"%s\",\"id\":\"%s\",\"status\":\"%s\",\"providerId\":\"%s\"}}\n",
		account, ga.get(op).name, hex.hex_encode(id[:], id_text[:]), GMAIL_ACTION_STATES[state], safe))
}
