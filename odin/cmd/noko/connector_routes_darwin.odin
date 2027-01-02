package main

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import admin "../../connectors/googleservice/admin"
import policy "../../connectors/googleservice/policy"
import reader "../../connectors/googleservice/reader"
import secret "../../connectors/secret"
import wire "../../connectors/googleservice/wire"
import transport "../../connectors/transport"
import registry "../../connectors/registry"
import pdfcli "../../pdfcli"
import spec "../../connectors/googleservice/spec"
import flowrun "../../flowrun"
import guides "../../guides"

@(private)
Connector_CLI_Family :: struct {
	id: string,
	help, run: proc([]string) -> (int, bool),
}

@(private)
connector_cli_families: [registry.MAX_FAMILIES]Connector_CLI_Family
@(private)
connector_cli_count: int
@(private)
connector_cli_invalid: bool

@(private)
connector_cli_add :: proc "contextless" (family: Connector_CLI_Family) {
	if connector_cli_count >= len(connector_cli_families) || family.id == "" ||
	   family.help == nil || family.run == nil {
		connector_cli_invalid = true
		return
	}
	at := connector_cli_count
	for at > 0 && connector_cli_families[at - 1].id > family.id {at -= 1}
	if at > 0 && connector_cli_families[at - 1].id == family.id {
		connector_cli_invalid = true
		return
	}
	for shift := connector_cli_count; shift > at; shift -= 1 {
		connector_cli_families[shift] = connector_cli_families[shift - 1]
	}
	connector_cli_families[at] = family
	connector_cli_count += 1
}

@(init)
register_google_service_cli :: proc "contextless" () {
	connector_cli_add({spec.FAMILY, google_service_family_help, google_service_family_run})
}

@(init)
register_gmail_connector_cli :: proc "contextless" () {
	connector_cli_add({"gmail", connector_gmail_help, connector_gmail_run})
}

@(init)
register_productivity_connector_cli :: proc "contextless" () {
	connector_cli_add({"docs", docs_workflow_help, docs_workflow_run_cli})
	connector_cli_add({"sheets", sheets_workflow_help, sheets_workflow_run_cli})
	connector_cli_add({"drive", drive_workflow_help, drive_workflow_run_cli})
	connector_cli_add({"calendar", calendar_workflow_help, calendar_workflow_run_cli})
}

@(private)
connector_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 {return 0, false}
	if registry.social_family(args[0]) != .Invalid {return connector_service_help(args)}
	if !connector_cli_invalid {
		for family in connector_cli_families[:connector_cli_count] {
			if args[0] != family.id {continue}
			if code, handled := connector_productivity_help(args, true); handled {return code, true}
			if code, handled := connector_service_help(args); handled {return code, true}
			return family.help(args)
		}
	}
	return connector_productivity_help(args, false)
}

@(private)
connector_family_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 {return 0, false}
	if registry.social_family(args[0]) != .Invalid {return connector_social_run(args), true}
	for family in connector_cli_families[:connector_cli_count] {
		if args[0] != family.id {continue}
		if connector_cli_invalid {return service_error("noko: invalid connector route table\n", 1), true}
		return family.run(args)
	}
	if connector_cli_invalid {
		if _, registered := registry.find(args[0]); registered {
			return service_error("noko: invalid connector route table\n", 1), true
		}
	}
	return 0, false
}

@(private)
service_http_method :: proc(method: spec.Method) -> (type_of(transport.Request{}.method), bool) {
	switch method {
	case .Get: return .GET, true
	case .Post: return .POST, true
	case .Patch: return .PATCH, true
	case .Put: return .PUT, true
	case .Delete: return .DELETE, true
	case .Invalid: return {}, false
	}
	return {}, false
}

// The family help is available before connector execution is enabled.
@(private)
google_service_family_help :: proc(args: []string) -> (int, bool) {
	if len(args) < 2 || args[0] != spec.FAMILY || args[len(args) - 1] != "--help" {
		return 0, false
	}
	selection, ok := spec.parse(args[1:])
	if !ok || selection.mode != .Help {return 0, false}
	flowrun.native_ignore_sigpipe()
	buffer: [8192]u8
	NOTICE :: "Google Service Connector\n\n" +
		"Use an explicit account with the required role and pass the exact operation as --grant.\n" +
		"services.list lists enabled services only. For a project number, use the numeric part of\n" +
		"the projects/N result from a separately granted projects.get. Use services.get to check a named service's state.\n" +
		"Preview changes with --plan. Apply with the reviewed intent ID and digest and the same operands.\n" +
		"Use --status ID with the same operation, account and grant to reconcile a saved intent.\n\n" +
		"Sign in with the role you need, for example:\n" +
		"  noko google auth login --account cloud-read --service google-service:reader --no-browser --timeout 300\n" +
		"  noko google auth login --account cloud-write --service google-service:writer --no-browser --timeout 300\n" +
		"Finish in the running command. On expiry, rerun login and use the fresh sign-in link.\n" +
		"Never paste a callback URL.\n\n"
	copy(buffer[:], NOTICE)
	text, fits := guides.google_service_help(buffer[len(NOTICE):], selection.id)
	if !fits {return 1, true}
	return help_write(string(buffer[:len(NOTICE) + len(text)])), true
}

@(private)
service_cancel: transport.Cancel

@(private)
service_stop :: proc "c" (_: posix.Signal) {
	transport.cancel(&service_cancel)
}

@(private)
Service_Read_Work :: struct {
	output: []u8,
	size: int,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	live_ctx: rawptr,
	live: proc(rawptr) -> bool,
}

@(private)
service_read_reply :: proc(work: ^Service_Read_Work, text: string) -> int {
	if work == nil {return help_write(text)}
	if len(text) > len(work.output) {return 1}
	work.size = copy(work.output, text)
	return 0
}

@(private)
service_read_error :: proc(work: ^Service_Read_Work, text: string, code: int) -> int {
	return code if work != nil else service_error(text, code)
}

@(private)
Service_Admission :: struct {
	env: ^google.Env,
	binding: policy.Binding,
	work: ^Service_Read_Work,
	send_since, send_until: i64,
}

@(private)
service_live :: proc(ctx: rawptr) -> bool {
	job := (^Service_Admission)(ctx)
	if job.work != nil && (job.work.live == nil || !job.work.live(job.work.live_ctx)) {return false}
	if transport.cancelled(job.env.cancel) || time.tick_diff(time.tick_now(), job.env.deadline) <= 0 {
		return false
	}
	live, found := google.service_binding(job.env, job.binding.account, job.binding.role)
	if !found || live != job.binding {return false}
	if job.send_until != 0 {
		now := job.env.now(job.env.ctx)
		return now >= job.send_since && now < job.send_until
	}
	return true
}

@(private)
service_error :: proc(text: string, code: int) -> int {
	_ = pdfcli.write_all(.Err, text)
	return code
}

@(private)
google_service_family_run :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 || args[0] != spec.FAMILY {return 0, false}
	family, registered := registry.find(args[0])
	if !registered {return service_error("noko: google-service: invalid connector registry\n", 1), true}
	selection, ok := spec.parse(args[1:])
	if !ok && selection.id != .Invalid && !spec.project_operand_valid(selection.id, selection.operands.project) {
		return service_error("noko: google-service: use a project number from a separately granted projects.get result (projects/N)\n", 2), true
	}
	if !ok || selection.mode == .Help {
		return service_error("noko: google-service: invalid arguments\n", 2), true
	}
	if spec.get(selection.id).mutation && selection.mode != .Read {
		flowrun.native_ignore_sigpipe()
		if selection.snapshot != "" {return connector_workflow_plan(&selection), true}
		return connector_service_mutation(&selection), true
	}
	listing := wire.listing_key(selection.id) != ""
	if (!listing && selection.id != .Services_Get && selection.id != .Projects_Get &&
	    selection.id != .Keys_Get && selection.id != .IAM_Test && selection.id != .Billing_Get) || selection.mode != .Read {
		return service_error("noko: google-service: operation unavailable\n", 2), true
	}
	flowrun.native_ignore_sigpipe()
	return connector_service_read(family, &selection), true
}

@(private)
connector_service_read :: proc(family: ^registry.Family, selection: ^spec.Selection, work: ^Service_Read_Work = nil) -> int {
	if work != nil && (work.live == nil || !work.live(work.live_ctx)) {return 130}
	// Parsing, exact grant and typed operands were checked before storage.
	storage: wire.Storage
	role := spec.get(selection.id).role
	request, built := wire.Request{}, false
	if selection.id == .Billing_Get {
		request, built = admin.build(selection.id, &selection.operands, &storage)
	} else {
		request, built = reader.build(selection.id, &selection.operands, &storage)
	}
	if !built {return service_read_error(work, "noko: google-service: invalid request\n", 2)}
	credential_host := false
	for host in family.credential_hosts {
		if host == request.host {credential_host = true; break}
	}
	if !credential_host {return 1}
	home := os.get_env("HOME", context.temp_allocator)
	root_buf: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .App, root_buf[:])
	if !located {return service_read_error(work, "noko: google-service: invalid application root\n", 1)}
	credentials, joined := strings.concatenate({root, "/credentials"}, context.temp_allocator)
	if joined != nil {return 1}
	store, opened := auth.open(credentials, false)
	if opened != .Ok {return service_read_error(work, "noko: google-service: account unavailable\n", 3)}
	defer auth.close(&store)

	if work == nil {
		posix.signal(.SIGINT, service_stop)
		posix.signal(.SIGTERM, service_stop)
	}
	oauth_hosts := [1]string{"oauth2.googleapis.com"}
	oauth: transport.Client
	if transport.client_open(&oauth, {hosts = oauth_hosts[:]}) != .None {return 1}
	defer transport.client_close(&oauth)
	env := google.Env{
		store = &store, client = &oauth, cancel = &service_cancel,
		deadline = time.tick_add(time.tick_now(), 30 * time.Second),
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	if work != nil {
		env.cancel = work.cancel
		if time.tick_diff(work.deadline, env.deadline) > 0 {env.deadline = work.deadline}
		if !work.live(work.live_ctx) {return 130}
	}
	binding, found := google.service_binding(&env, selection.account, role)
	if !found {return service_read_error(work, "noko: google-service: operation role required\n", 3)}
	// lifetime: borrowed only by synchronous OAuth and service transport calls.
	admission := Service_Admission{env = &env, binding = binding, work = work}
	env.admission = {ctx = &admission, allowed = service_live}
	hosts := [1]string{request.host}
	client: transport.Client
	if transport.client_open(&client, {hosts = hosts[:]}) != .None {return 1}
	defer transport.client_close(&client)
	listing := wire.listing_key(selection.id)
	page_state: reader.Pages
	enabled_names: wire.Enabled_Services
	listing_output: [spec.MAX_OUTPUT_BYTES]u8
	aggregate := wire.Buffer{data = listing_output[:]}
	if selection.id == .Services_List {wire.write(&aggregate, "{\"filter\":\"state:ENABLED\",\"", listing, "\":[")}
	else if listing != "" {wire.write(&aggregate, "{\"", listing, "\":[")}
	query := request.query
	query_buffer: [wire.MAX_QUERY_BYTES]u8
	rejected: u64
	retried := false
	for {
		url_buffer: [wire.MAX_PATH_BYTES + wire.MAX_QUERY_BYTES + 300]u8
		url := wire.Buffer{data = url_buffer[:]}
		wire.write(&url, "https://", request.host, request.path)
		if query != "" {wire.write(&url, "?", query)}
		if url.failed {break}
		if !service_live(&admission) {break}
		lease, leased := google.service_lease(&env, admission.binding, rejected)
		defer auth.lease_destroy(&lease)
		if leased != .Ok {break}
		// A successful refresh may advance the token generation for this login.
		new_binding, still_bound := google.service_binding(&env, selection.account, role)
		if !still_bound || new_binding.login != binding.login || new_binding.generation != lease.generation {break}
		admission.binding = new_binding
		left := time.tick_diff(time.tick_now(), env.deadline)
		if left <= 0 {break}
		method, known_method := service_http_method(request.method)
		if !known_method {break}
		response, fault := transport.perform(&client, {
			method = method,
			url = string(url_buffer[:url.used]), admission = env.admission, cancel = env.cancel,
			body = transmute([]u8)request.body,
			headers = {{"Content-Type", "application/json"}} if request.method == .Post else nil,
			credential = transport.Credential{request.host, family.credential_header, family.credential_prefix, lease.access},
			limits = {body = spec.MAX_BODY_BYTES, error_body = spec.MAX_STATE_BYTES, total = left, attempts = 1},
		})
		defer transport.response_destroy(&response)
		if !service_live(&admission) || fault.code != .None {break}
		if response.status == 401 && !retried {
			retried = true
			rejected = lease.generation
			continue
		}
		rejected = 0
		body := string(response.body)
		status := wire.classify(response.status, body)
		if status == .Ready && listing != "" {
			secrets := [?]string{secret.expose(lease.access)}
			count, cursor, decoded := wire.append_listing(selection.id, body, selection.operands.project,
			                                            page_state.items, secrets[:], &aggregate, &enabled_names, &selection.operands)
			if !decoded || !service_live(&admission) {break}
			decision, next_query := reader.page(&page_state, count, string(cursor.bytes[:cursor.length]), query_buffer[:], request.query)
			switch decision {
			case .Invalid: return service_read_error(work, "noko: google-service: invalid continuation or listing limit exceeded\n", 1)
			case .More:
				query = next_query
				continue
			case .Complete:
				wire.write(&aggregate, "]}\n")
				if !aggregate.failed && service_live(&admission) {
					return service_read_reply(work, string(listing_output[:aggregate.used]))
				}
			}
			break
		}
		if status == .Ready && selection.id != .Services_Get {
			buffer: [spec.MAX_OUTPUT_BYTES]u8
			secrets := [?]string{secret.expose(lease.access)}
			result, decoded := "", false
			if selection.id == .Billing_Get {
				result, decoded = wire.billing_result(body, selection.operands.project, secrets[:], buffer[:])
			} else if selection.id == .IAM_Test {
				operands := &selection.operands
				result, decoded = wire.permissions_result(body, operands.permissions[:operands.permission_count],
				                                         secrets[:], buffer[:])
			} else if selection.id == .Projects_Get {
				result, decoded = wire.project_result(body, selection.operands.project, secrets[:], buffer[:])
			} else {
				result, decoded = wire.key_result(body, selection.operands.project, selection.operands.key, secrets[:], buffer[:])
			}
			if decoded && service_live(&admission) {return service_read_reply(work, result)}
			break
		}
		if status == .Ready {status = wire.service_state(response.status, body)}
		if !service_live(&admission) {break}
		switch status {
		case .Ready: return service_read_reply(work, "{\"state\":\"ENABLED\"}\n")
		case .Disabled: return service_read_reply(work, "{\"state\":\"DISABLED\"}\n")
		case .Throttled: return service_read_error(work, "noko: google-service: throttled\n", 4)
		case .Denied: return service_read_error(work, "noko: google-service: access denied\n", 3)
		case .Invalid, .Provider_Failure: break
		}
	}
	if transport.cancelled(env.cancel) {return 130}
	return service_read_error(work, "noko: google-service: result unavailable\n", 1)
}
