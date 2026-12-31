package main

import "core:crypto"
import "core:crypto/hash"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../approot"
import auth "../../connectors/auth"
import google "../../connectors/google"
import intent "../../connectors/googleservice/intent"
import poll "../../connectors/googleservice/poll"
import reader "../../connectors/googleservice/reader"
import spec "../../connectors/googleservice/spec"
import wire "../../connectors/googleservice/wire"
import execution "../../connectors/googleservice/execution"
import secret "../../connectors/secret"
import transport "../../connectors/transport"

@(private = "file")
Service_Mutation :: struct {
	dir: posix.FD,
	client: ^transport.Client,
	admission: ^Service_Admission,
	lease: ^auth.Lease,
	selection: ^spec.Selection,
	key: ^intent.Key,
	id: intent.ID,
	confirmation: intent.Digest,
	reply: wire.Operation_Reply,
	work: ^Service_Read_Work,
	run, ticket: string,
	expires, observed_at: i64,
}

@(private)
connector_service_mutation :: proc(input: ^spec.Selection, work: ^Service_Read_Work = nil,
                                   preview: intent.Preview_Context = {}, run := "", ticket := "") -> int {
	value := input^
	selection := &value
	if !spec.get(selection.id).mutation || (work != nil && (selection.mode != .Apply ||
	   preview == {} || run == "" || ticket == "" || work.live == nil || !work.live(work.live_ctx))) {
		return service_read_error(work, "noko: google-service: operation unavailable\n", 2)
	}
	home := os.get_env("HOME", context.temp_allocator)
	app, opened := approot.open(home, .App, false)
	if opened != .Ready {return service_read_error(work, "noko: google-service: account unavailable\n", 3)}
	defer posix.close(posix.FD(app))
	dir := posix.FD(-1)
	if selection.mode != .Plan {
		dir = mutation_directory(posix.FD(app), false)
		if dir < 0 {return service_read_error(work, "noko: google-service: intent store unavailable\n", 3)}
	}
	defer if dir >= 0 {posix.close(dir)}

	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	plan: intent.Plan
	saved: intent.Durable_Plan
	id: intent.ID
	confirmation: intent.Digest
	if selection.mode != .Plan {
		if !intent.parse_hex(selection.intent, id[:]) ||
		   !intent.signing_key_at(dir, false, &key) || !intent.load_durable_at(dir, id, &saved) {
			return service_read_error(work, "noko: google-service: invalid intent\n", 2)
		}
		view, operands, valid := intent.durable_plan_view(&saved)
		if !valid || view.op != selection.id || view.binding.account != selection.account {return 2}
		plan = view
		if selection.mode == .Status {
			value.operands = operands
			confirmation = plan.confirmation
		} else if !intent.parse_hex(selection.confirmation, confirmation[:]) {return 2}
	}

	storage: wire.Storage
	request, built := execution.mutation_request(selection.id, &selection.operands, &storage)
	if !built {return 2}
	if selection.mode != .Plan {
		at := time.time_to_unix(time.now()) if selection.mode == .Apply else plan.issued
		expected := preview
		if selection.mode == .Status {expected = plan.preview}
		if expected != {} {
			if !intent.verify_preview(&plan, selection.id, expected, plan.binding, request, confirmation, at, &key) {
				return 2
			}
		} else if !intent.verify(&plan, selection.id, plan.binding, {}, request, confirmation, at, &key) {return 2}
		if selection.mode == .Apply && intent.marker_at(dir, plan.id) != .Absent {
			return service_read_error(work, "noko: google-service: intent already consumed or unavailable\n", 3)
		}
	}

	root_buf: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .App, root_buf[:])
	if !located {return 1}
	credentials, joined := strings.concatenate({root, "/credentials"}, context.temp_allocator)
	if joined != nil {return 1}
	store, opened_store := auth.open(credentials, false)
	if opened_store != .Ok {return 3}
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
		deadline = time.tick_add(time.tick_now(), 5 * time.Minute),
		now = proc(_: rawptr) -> i64 {return time.time_to_unix(time.now())},
	}
	if work != nil {
		env.cancel = work.cancel
		if time.tick_diff(work.deadline, env.deadline) > 0 {env.deadline = work.deadline}
		if !work.live(work.live_ctx) {return 130}
	}
	role := spec.get(selection.id).role
	binding, found := google.service_binding(&env, selection.account, role)
	if !found || (selection.mode != .Plan && binding != plan.binding) {return 3}
	// lifetime: the admission and token are borrowed by synchronous transport only.
	admission := Service_Admission{env = &env, binding = binding, work = work}
	env.admission = {ctx = &admission, allowed = service_live}
	pending: intent.Receipt
	if selection.mode == .Status {
		if plan.preview != {} {
			if !service_live(&admission) {return 3}
			if intent.marker_at(dir, id) == .Absent {return help_write("{\"status\":\"planned\"}\n")}
			if !intent.verify_dispatch_at(dir, &plan, &key) {return mutation_result(work, .Unknown)}
		}
		receipt, ok := intent.load_receipt_at(dir, id, confirmation, &key)
		if !service_live(&admission) {return 3}
		if ok && receipt.state != .Pending {return mutation_result(work, receipt.state)}
		if !ok {
			if intent.marker_at(dir, id) != .Absent {return mutation_result(work, .Unknown)}
			return help_write("{\"status\":\"planned\"}\n")
		}
		pending = receipt
	}

	lease, leased := google.service_lease(&env, binding)
	defer auth.lease_destroy(&lease)
	if leased != .Ok {return 3}
	current, same_login := google.service_binding(&env, binding.account, role)
	if !same_login || current.login != binding.login || current.generation != lease.generation ||
	   (selection.mode != .Plan && current != plan.binding) {return 3}
	admission.binding = current
	hosts := [1]string{request.host}
	client: transport.Client
	if transport.client_open(&client, {hosts = hosts[:]}) != .None {return 1}
	defer transport.client_close(&client)
	job := Service_Mutation{
		dir = dir, client = &client, admission = &admission, lease = &lease,
		selection = selection, key = &key, id = id, confirmation = confirmation,
		work = work, run = run, ticket = ticket, expires = plan.expires,
	}
	if selection.mode == .Status {
		job.reply.status = .Pending
		job.reply.name_len = copy(job.reply.name[:], pending.operation[:pending.length])
		return finish_mutation(&job, true)
	}
	if selection.mode == .Plan {
		fingerprint, observed := mutation_fingerprint(&job)
		if !observed || !service_live(&admission) {return 3}
		dir = mutation_directory(posix.FD(app), true)
		if dir < 0 || !intent.signing_key_at(dir, true, &key) {return 1}
		crypto.rand_bytes(id[:])
		if preview != {} {
			plan, found = intent.sign_preview(id, selection.id, current, preview, fingerprint, request, env.now(env.ctx), &key)
		} else {
			plan, found = intent.sign(id, selection.id, current, {}, fingerprint, request, env.now(env.ctx), &key)
		}
		if !found {return 1}
		record, encoded := intent.durable_plan_record(&plan, &selection.operands)
		if !encoded || !intent.save_durable_at(dir, &record) || !service_live(&admission) {return 1}
		id_bytes: [32]u8
		digest_bytes: [64]u8
		id_text, id_ok := intent.format_hex(id[:], id_bytes[:])
		digest_text, digest_ok := intent.format_hex(plan.confirmation[:], digest_bytes[:])
		if !id_ok || !digest_ok {return 1}
		buffer: [wire.MAX_PATH_BYTES + wire.MAX_REQUEST_BYTES + 1024]u8
		output := wire.Buffer{data = buffer[:]}
		wire.write(&output, "{\"status\":\"planned\",\"id\":\"", id_text, "\",\"confirmation\":\"",
		           digest_text, "\",\"operation\":\"", selection.grant, "\",\"account\":\"", selection.account,
		           "\",\"project\":\"", selection.operands.project, "\",\"service\":\"",
		           selection.operands.service, "\"")
		if preview != {} {
			wire.write(&output, ",\"snapshot\":\"", preview.snapshot, "\",\"step\":\"", preview.step, "\"")
		}
		operands := &selection.operands
		for field in ([5]spec.Field{.Key, .Metric, .Limit, .Override, .Billing_Account}) {
			if field not_in operands.fields {continue}
			value: string
			#partial switch field {
			case .Key: value = operands.key
			case .Metric: value = operands.metric
			case .Limit: value = operands.limit
			case .Override: value = operands.override
			case .Billing_Account: value = operands.billing_account
			}
			wire.write(&output, ",\"", spec.field_name(field), "\":\"", value, "\"")
		}
		if .Value in operands.fields {
			digits: [32]u8
			value, valid := strconv.write_int(digits[:], operands.value, 10)
			if !valid {return 1}
			wire.write(&output, ",\"value\":", value)
		}
		wire.write(&output, "}\n")
		if output.failed {return 1}
		return help_write(string(buffer[:output.used]))
	}
	boundary := intent.Boundary{&job, mutation_observe, mutation_marker, mutation_fingerprint, mutation_consume, mutation_send}
	deadline := i64(time.tick_diff({}, env.deadline))
	result: intent.Status
	if preview != {} {
		result = intent.apply_preview(&plan, selection.id, selection.account, selection.grant, current,
		                              preview, run, ticket, request, confirmation, deadline, &key, boundary)
	} else {
		result = intent.apply(&plan, selection.id, selection.account, selection.grant, current,
		                      {}, request, confirmation, deadline, &key, boundary)
	}
	#partial switch result {
	case .Dispatched: return finish_mutation(&job)
	case .Outcome_Unknown: return mutation_result(work, .Unknown)
	}
	if transport.cancelled(env.cancel) {return 130}
	return service_read_error(work, "noko: google-service: intent refused\n", 3)
}

@(private)
mutation_directory :: proc(app: posix.FD, create: bool) -> posix.FD {
	label :: "google-service-intents"
	dir := posix.openat(app, label, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir >= 0 || !create || posix.errno() != .ENOENT {return dir}
	if posix.mkdirat(app, label, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {return -1}
	if posix.fsync(app) != .OK {return -1}
	return posix.openat(app, label, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

@(private = "file")
mutation_observe :: proc(ctx: rawptr) -> intent.Observation {
	job := (^Service_Mutation)(ctx)
	live := service_live(job.admission)
	job.observed_at = time.time_to_unix(time.now())
	return {job.admission.binding, !live, job.observed_at, i64(time.tick_diff({}, time.tick_now()))}
}

@(private = "file")
mutation_marker :: proc(ctx: rawptr, id: intent.ID) -> intent.Marker {
	return intent.marker_at((^Service_Mutation)(ctx).dir, id)
}

@(private = "file")
mutation_consume :: proc(ctx: rawptr, id: intent.ID, stamp: intent.Digest) -> intent.Consumption {
	job := (^Service_Mutation)(ctx)
	if job.run != "" {return intent.consume_dispatch_at(job.dir, id, stamp, job.run, job.ticket)}
	return intent.consume_at(job.dir, id, stamp)
}

@(private = "file")
mutation_request :: proc(job: ^Service_Mutation, request: wire.Request) -> (transport.Response, bool) {
	if !service_live(job.admission) {return {}, false}
	env := job.admission.env
	left := time.tick_diff(time.tick_now(), env.deadline)
	if left <= 0 {return {}, false}
	url_bytes: [wire.MAX_PATH_BYTES + wire.MAX_QUERY_BYTES + 300]u8
	url := wire.Buffer{data = url_bytes[:]}
	wire.write(&url, "https://", request.host, request.path)
	if request.query != "" {wire.write(&url, "?", request.query)}
	if url.failed {return {}, false}
	method, known_method := service_http_method(request.method)
	if !known_method {return {}, false}
	response, fault := transport.perform(job.client, {
		method = method,
		url = string(url_bytes[:url.used]), admission = env.admission, cancel = env.cancel,
		body = transmute([]u8)request.body,
		headers = {{"Content-Type", "application/json"}} if request.body != "" else nil,
		credential = transport.Credential{request.host, "Authorization", "Bearer ", job.lease.access},
		limits = {body = spec.MAX_BODY_BYTES, error_body = spec.MAX_STATE_BYTES, total = left, attempts = 1},
	})
	if fault.code != .None || !service_live(job.admission) {
		transport.response_destroy(&response)
		return {}, false
	}
	return response, true
}

@(private = "file")
mutation_fingerprint :: proc(ctx: rawptr) -> (intent.Digest, bool) {
	job := (^Service_Mutation)(ctx)
	storage: wire.Storage
	req, args, built := execution.probe_request(job.selection.id, &job.selection.operands, &storage)
	if !built {return {}, false}
	response, ok := mutation_request(job, req)
	defer transport.response_destroy(&response)
	if !ok {return {}, false}
	body := string(response.body)
	digest: intent.Digest
	if job.selection.id == .Services_Enable {
		if wire.service_state(response.status, body) != .Disabled {return {}, false}
		hash.hash_string_to_buffer(.SHA256, "service-disabled", digest[:])
	} else if job.selection.id == .Keys_Create {
		if wire.classify(response.status, body) != .Ready {return {}, false}
		checked: [spec.MAX_OUTPUT_BYTES]u8
		out := wire.Buffer{data = checked[:]}
		secrets := [?]string{secret.expose(job.lease.access)}
		_, cursor, valid := wire.append_listing(.Keys_List, body, args.project, 0, secrets[:], &out)
		if !valid || cursor.length != 0 {return {}, false}
		hash.hash_string_to_buffer(.SHA256, string(checked[:out.used]), digest[:])
	} else {
		if wire.classify(response.status, body) != .Ready {return {}, false}
		fingerprint, valid := wire.mutation_evidence(job.selection.id, &job.selection.operands, &args, body,
		                                            secret.expose(job.lease.access), "", false)
		return intent.Digest(fingerprint), valid
	}
	return digest, true
}

@(private = "file")
mutation_send :: proc(ctx: rawptr, request: wire.Request) -> bool {
	job := (^Service_Mutation)(ctx)
	admission := job.admission
	admission.send_since = job.observed_at
	admission.send_until = job.expires
	response, ok := mutation_request(job, request)
	admission.send_since, admission.send_until = 0, 0
	defer transport.response_destroy(&response)
	if !ok || wire.classify(response.status, string(response.body)) != .Ready {return false}
	if job.selection.id == .Billing_Link || job.selection.id == .Billing_Unlink {
		args := &job.selection.operands
		_, valid := wire.mutation_evidence(job.selection.id, args, args, string(response.body),
		                                   secret.expose(job.lease.access), "", true)
		if valid {job.reply.status = .Succeeded}
		return valid
	}
	job.reply = wire.operation_reply(string(response.body), "", secret.expose(job.lease.access))
	return job.reply.status != .Invalid
}

@(private = "file")
finish_mutation :: proc(job: ^Service_Mutation, resumed := false) -> int {
	initial := &job.reply
	name := string(initial.name[:initial.name_len])
	args := &job.selection.operands
	env := job.admission.env
	if name == "" && initial.status == .Succeeded &&
	   (job.selection.id == .Billing_Link || job.selection.id == .Billing_Unlink) {
		if !mutation_readback(job, initial) || !service_live(job.admission) ||
		   !intent.save_receipt_at(job.dir, job.id, job.confirmation, job.key, .Succeeded, "") {
			return mutation_result(job.work, .Unknown)
		}
		return mutation_result(job.work, .Succeeded)
	}
	state, admitted := poll.start(job.selection.id, args.project, name, i64(time.tick_diff({}, time.tick_now())), i64(time.tick_diff({}, env.deadline)))
	if !admitted || (!resumed && !intent.save_receipt_at(job.dir, job.id, job.confirmation, job.key, .Pending, name)) {
		return mutation_result(job.work, .Unknown)
	}
	reply := job.reply
	for reply.status == .Pending {
		if transport.cancelled(env.cancel) {
			if job.work == nil {return 130}
			return mutation_result(job.work, .Unknown)
		}
		storage: wire.Storage
		tick := i64(time.tick_diff({}, time.tick_now()))
		decision, next := poll.next(&state, true, tick, &storage)
		if decision == .Wait {
			time.sleep(20 * time.Millisecond)
			continue
		}
		if decision != .Send {return mutation_result(job.work, .Unknown)}
		response, ok := mutation_request(job, next)
		if ok && wire.classify(response.status, string(response.body)) == .Ready {
			reply = wire.operation_reply(string(response.body), name, secret.expose(job.lease.access))
		} else {
			reply = {}
		}
		transport.response_destroy(&response)
		if reply.status == .Invalid {return mutation_result(job.work, .Unknown)}
		if reply.status == .Pending && poll.observe(&state, true, i64(time.tick_diff({}, time.tick_now())), name, false, false) != .Pending {
			return mutation_result(job.work, .Unknown)
		}
	}
	outcome := intent.Receipt_State.Failed
	if reply.status == .Succeeded {
		if !mutation_readback(job, &reply) {return mutation_result(job.work, .Unknown)}
		outcome = .Succeeded
	}
	if !service_live(job.admission) {return mutation_result(job.work, .Unknown)}
	if !intent.save_receipt_at(job.dir, job.id, job.confirmation, job.key, outcome, name) {
		receipt, found := intent.load_receipt_at(job.dir, job.id, job.confirmation, job.key)
		if !found || receipt.state == .Pending || string(receipt.operation[:receipt.length]) != name ||
		   !service_live(job.admission) {return mutation_result(job.work, .Unknown)}
		return mutation_result(job.work, receipt.state)
	}
	return mutation_result(job.work, outcome)
}

@(private = "file")
mutation_readback :: proc(job: ^Service_Mutation, reply: ^wire.Operation_Reply) -> bool {
	storage: wire.Storage
	args := job.selection.operands
	if job.selection.id == .Services_Enable {
		request, built := reader.build(.Services_Get, &args, &storage)
		if !built {return false}
		response, ok := mutation_request(job, request)
		defer transport.response_destroy(&response)
		return ok && wire.service_state(response.status, string(response.body)) == .Ready
	}
	if job.selection.id != .Keys_Create {
		request, probe, built := execution.probe_request(job.selection.id, &args, &storage)
		if !built {return false}
		response, ok := mutation_request(job, request)
		defer transport.response_destroy(&response)
		if !ok || wire.classify(response.status, string(response.body)) != .Ready {return false}
		name := string(reply.resource[:reply.resource_len])
		_, verified := wire.mutation_evidence(job.selection.id, &args, &probe, string(response.body),
		                                      secret.expose(job.lease.access), name, true)
		return verified
	}
	prefix_bytes: [spec.MAX_ID_BYTES + len("projects//locations/global/keys/")]u8
	prefix := wire.Buffer{data = prefix_bytes[:]}
	wire.write(&prefix, "projects/", args.project, "/locations/global/keys/")
	name := string(reply.resource[:reply.resource_len])
	if !strings.has_prefix(name, string(prefix_bytes[:prefix.used])) {return false}
	service := args.service
	args.service = ""
	args.key = name[prefix.used:]
	args.fields = {.Project, .Key}
	request, built := reader.build(.Keys_Get, &args, &storage)
	if !built {return false}
	response, ok := mutation_request(job, request)
	defer transport.response_destroy(&response)
	return ok && wire.classify(response.status, string(response.body)) == .Ready &&
	       wire.key_restriction_matches(string(response.body), name, service)
}

@(private = "file")
mutation_result :: proc(work: ^Service_Read_Work, state: intent.Receipt_State) -> int {
	switch state {
	case .Succeeded: return service_read_reply(work, "{\"status\":\"succeeded\"}\n")
	case .Failed: return service_read_error(work, "{\"status\":\"failed\"}\n", 1)
	case .Unknown, .Pending: return service_read_error(work, "{\"status\":\"outcome_unknown\"}\n", 4)
	}
	return 4
}
