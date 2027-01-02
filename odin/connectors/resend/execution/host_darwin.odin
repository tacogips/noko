package resend_execution

import "core:mem"
import "core:encoding/json"
import "core:strings"
import "core:sys/posix"
import "core:time"
import approot "../../../approot"
import "../../auth"
import "../../registry"
import "../../transport"
import "../account"
import "../attachments"
import "../hook"
import "../model"
import "../reader"
import "../spec"
import "../storage"
import "../writer"

Environment :: struct {
	home: string,
	deadline: time.Tick,
	cancel: ^transport.Cancel,
	now: proc(rawptr) -> i64,
	live: proc(rawptr) -> bool,
	ctx: rawptr,
	routing: ^transport.Test_Setup,
	// Stop/time/token check only. Safe under a credential lease lock.
	active: proc(rawptr) -> bool,
}

Status :: enum u8 {Invalid, Ok, Denied, Failed, Outcome_Unknown, Stopped}
Reply :: struct {
	status: Status,
	bytes: []u8,
}

reply_destroy :: proc(reply: ^Reply) {
	if len(reply.bytes) != 0 {mem.zero_explicit(raw_data(reply.bytes), len(reply.bytes))}
	delete(reply.bytes)
	reply^ = {}
}

@(private)
Host :: struct {
	env: ^Environment,
	app: posix.FD,
	root_buf: [approot.MAX_PATH]u8,
	root: string,
	owner: account.Owner,
	store: auth.Store,
	account_env: account.Environment,
}

@(private)
host_open :: proc(host: ^Host, env: ^Environment) -> bool {
	host.env = env
	found, located := approot.locate(env.home, .App, host.root_buf[:])
	if !located {return false}
	fd, st := approot.open(env.home, .App, false)
	if st != .Ready {return false}
	app := posix.FD(fd)
	id, private := storage.private_dir(app)
	if !private {posix.close(app); return false}
	host.root, host.app = found, app
	host.owner = {u32(posix.geteuid()), id.device, id.inode}
	return true
}

@(private)
host_live :: proc(ctx: rawptr) -> bool {
	h := (^Host)(ctx)
	if h.env.live != nil && !h.env.live(h.env.ctx) {return false}
	return host_active(ctx)
}

@(private)
host_active :: proc(ctx: rawptr) -> bool {
	h := (^Host)(ctx)
	if h.env.active != nil && !h.env.active(h.env.ctx) {return false}
	if h.store.open {
		checked, ok := storage.private_child(h.app, "credentials")
		current, owned := storage.private_dir(posix.FD(h.store.dir))
		if !ok || !owned || checked != current {return false}
	}
	app, st := approot.open(h.env.home, .App, false)
	if st != .Ready {return false}
	identity, ok := storage.private_dir(posix.FD(app))
	closed := posix.close(posix.FD(app)) == .OK
	return ok && closed && identity == storage.Identity{h.owner.device, h.owner.inode}
}

@(private)
host_clock :: proc(ctx: rawptr) -> i64 {
	h := (^Host)(ctx)
	if h.env.now != nil {return h.env.now(h.env.ctx)}
	return time.time_to_unix(time.now())
}

@(private)
host_store :: proc(h: ^Host, create: bool) -> bool {
	if !host_live(h) {return false}
	path, err := strings.concatenate({h.root, "/credentials"})
	if err != nil {return false}
	defer delete(path)
	store, opened := auth.open(path, create)
	if opened != .Ok {return false}
	h.store = store
	deadline := time.tick_add(time.tick_now(), account.CLOCK_BUDGET)
	if h.env.deadline != {} && time.tick_diff(h.env.deadline, deadline) > 0 {deadline = h.env.deadline}
	h.account_env = {&h.store, h.owner, deadline, h.env.cancel, host_clock, host_live, h, host_active}
	return true
}

@(private)
api_open :: proc(client: ^transport.Client, env: ^Environment) -> bool {
	family, found := registry.find(spec.FAMILY)
	if !found || len(family.hosts) != 1 || family.hosts[0] != spec.HOST ||
				len(family.credential_hosts) != 1 || family.credential_hosts[0] != spec.HOST ||
				family.credential_header != "Authorization" || family.credential_prefix != "Bearer " {
		return false
	}
	return transport.client_open(client, {hosts = family.hosts, test = env.routing}) == .None
}

@(private)
response :: proc(value: any, status := Status.Ok) -> Reply {
	bytes, ok := model.marshal(value)
	if !ok {return {status = .Outcome_Unknown if status == .Outcome_Unknown else .Failed}}
	return {status, bytes}
}

account_command :: proc(env: ^Environment, args: ^spec.Selection, from_env: string = "") -> Reply {
	if args.mode != .Login && args.mode != .Account_Status && args.mode != .Logout {return {}}
	host: Host
	if !host_open(&host, env) {return {status = .Denied}}
	defer posix.close(host.app)
	if args.mode == .Login {
		input, read := storage.read_file(args.policy, 16 * 1024, within = host.root)
		defer storage.file_destroy(&input)
		if !read {return {status = .Denied}}
		doc: account.Policy_Document
		defer account.policy_close(&doc)
		policy, valid := account.policy_open(&doc, string(input.bytes), args.account, args.subject, args.role, host.owner)
		if !valid || policy.download_origin != args.download_origin {return {status = .Denied}}
		supplied: storage.File
		defer storage.file_destroy(&supplied)
		if args.key_file != "" {
			supplied, read = storage.read_file(args.key_file, 16 * 1024 + 2, within = host.root)
			if !read {return {status = .Denied}}
		}
		explicit := string(supplied.bytes)
		if strings.has_suffix(explicit, "\n") {explicit = explicit[:len(explicit)-1]}
		if strings.has_suffix(explicit, "\r") {explicit = explicit[:len(explicit)-1]}
		if args.role == .Verifier && !hook.endpoint_secret_valid(explicit) {return {status = .Denied}}
		if !host_store(&host, true) {return {status = .Denied}}
		defer auth.close(&host.store)
		st := account.login(&host.account_env, args, &policy, string(doc.canonical), explicit, from_env)
		return account_reply(st, "active", policy.role)
	}
	if !host_store(&host, false) {return {status = .Denied}}
	defer auth.close(&host.store)
	session: account.Session
	defer account.session_close(&session)
	if account.session_open(&session, &host.account_env, args.account, .Invalid, active = false) != .Ok {
		return {status = .Denied}
	}
	if args.mode == .Logout {return account_reply(account.logout(&session), "revoked", session.policy.role)}
	state := "active" if session.seen.state == .Active else "revoked" if session.seen.state == .Revoked else "rejected"
	return response(struct{state, role: string, expires_at: i64}{state, session.policy.role, session.seen.expires_at})
}

@(private)
account_reply :: proc(st: auth.Status, state, role: string) -> Reply {
	#partial switch st {
	case .Ok: return response(struct{state, role: string}{state, role})
	case .Ambiguous: return {status = .Outcome_Unknown}
	case .Cancelled: return {status = .Stopped}
	case: return {status = .Denied}
	}
}

execute :: proc(env: ^Environment, args: ^spec.Selection, preview: writer.Preview_Context = {},
                dispatch: writer.Dispatch_Context = {}, digests: Input_Digests = {}) -> Reply {
	row := spec.get(args.id)
	if !spec.operation_valid(args) {return {}}
	host: Host
	if !host_open(&host, env) {return {status = .Denied}}
	defer posix.close(host.app)
	if !host_store(&host, false) {return {status = .Denied}}
	defer auth.close(&host.store)
	session: account.Session
	defer account.session_close(&session)
	if account.session_open(&session, &host.account_env, args.account, row.role) != .Ok ||
				!account.allows(&session.policy, args.id, args.target, args.attachment) {return {status = .Denied}}
	switch row.role {
	case .Reader: return read_command(&session, env, args)
	case .Writer: return write_command(&host, &session, args, preview, dispatch, digests.input)
	case .Verifier: return verify_command(&host, &session, args, digests)
	case .Invalid: return {}
	}
	return {}
}

@(private)
read_command :: proc(session: ^account.Session, env: ^Environment, args: ^spec.Selection) -> Reply {
	if args.mode != .Execute {return {}}
	api: transport.Client
	if !api_open(&api, env) {return {status = .Failed}}
	defer transport.client_close(&api)
	if download, required := registry.resend_anonymous_download(args.id); required {
		if !download.policy_origin || args.read_grant != spec.get(download.metadata).name {return {status = .Denied}}
		pin := session.policy.download_origin
		if !account.download_host(pin) {return {status = .Denied}}
		hosts := [1]string{pin[len("https://"):]}
		anonymous: transport.Client
		if transport.client_open(&anonymous, {hosts = hosts[:], test = env.routing}) != .None {return {status = .Failed}}
		defer transport.client_close(&anonymous)
		n, result := attachments.execute(session, &api, &anonymous, args)
		#partial switch result {
		case .Ok:
			reply := response(struct{bytes: u64}{n})
			if env.active != nil && reply.status != .Ok {return {status = .Outcome_Unknown}}
			return reply
		case .Publication_Unknown: return response(struct{state: string}{"publication_unknown"}, .Outcome_Unknown)
		case .Denied: return {status = .Denied}
		case: return {status = .Failed}
		}
	}
	result, status := reader.execute(session, &api, args)
	#partial switch status {
	case .Ok: return {.Ok, result}
	case .Denied: return {status = .Denied}
	case .Cancelled: return {status = .Stopped}
	case: return {status = .Failed}
	}
}

@(private)
write_command :: proc(host: ^Host, session: ^account.Session, args: ^spec.Selection,
                      preview: writer.Preview_Context, dispatch: writer.Dispatch_Context,
                      input_hash: [32]u8) -> Reply {
	if args.mode != .Plan && args.mode != .Apply && args.mode != .Status {return {}}
	records := storage.open_records(host.app, args.mode == .Plan)
	if records < 0 {return {status = .Denied}}
	defer posix.close(records)
	dir := writer.Records{host.app, records}
	if args.mode == .Status {
		result := writer.status(dir, session, args)
		defer writer.result_destroy(&result)
		observations: Observations
		if result.state != .Invalid && args.read_account != "" {
			observations = correlate(host, session, args, &result)
		}
		return write_result(&result, &observations)
	}
	file, ok := storage.read_file(args.input, session.policy.limits[args.id].bytes)
	defer storage.file_destroy(&file)
	if !ok || input_hash != {} && input_hash != file.digest {return {status = .Denied}}
	state_reader: account.Session
	defer account.session_close(&state_reader)
	observation: writer.Observation
	if args.id == .Emails_Update {
		if _, valid := writer.validate_payload(args, file.bytes, &session.policy, account.wall_now(session.env)); !valid {
			return {status = .Denied}
		}
		binding: storage.Digest
		if dispatch != {} {
			if !update_reader(host, session, &state_reader, args) {return {status = .Denied}}
			binding = update_binding(&state_reader)
		}
		if args.mode == .Apply && !writer.update_approval_ready(dir, session, args, &file, dispatch, binding) {
			status_args := spec.Selection{id = args.id, mode = .Status, role = .Writer, account = args.account,
				grant = args.grant, intent = args.intent}
			historical := writer.status(dir, session, &status_args)
			defer writer.result_destroy(&historical)
			if historical.state != .Invalid && historical.state != .Planned {
				repeated := writer.Result{state = .Outcome_Unknown}
				return write_result(&repeated)
			}
			return {status = .Denied}
		}
		if binding == {} {
			if !update_reader(host, session, &state_reader, args) {return {status = .Denied}}
			binding = update_binding(&state_reader)
		}
		current, found := update_state(host, session, &state_reader, args, binding)
		if !found {return {status = .Denied}}
		observation = current
	}
	if args.mode == .Plan {
		created, saved := writer.preview(dir, session, args, &file, preview, observation)
		if !saved {return {status = .Denied}}
		id_buffer: [32]u8
		confirmation_buffer: [64]u8
		return response(Preview_Output{
			intent = model.hex_write(id_buffer[:], created.intent[:]),
			confirmation = model.hex_write(confirmation_buffer[:], created.confirmation[:]), role = "writer",
			operation = spec.get(args.id).name, target = args.target, expires_at = created.expires,
			messages = created.payload.messages, recipients = created.payload.recipients,
			attachments = created.payload.attachments, scheduled = created.payload.scheduled, paid = args.paid,
		})
	}
	api: transport.Client
	if !api_open(&api, host.env) {return {status = .Failed}}
	defer transport.client_close(&api)
	result := writer.apply(dir, session, &api, args, &file, dispatch, observation)
	defer writer.result_destroy(&result)
	reply := write_result(&result)
	if dispatch != {} && reply.status == .Failed &&
				(result.state == .Accepted_Pending || result.state == .Confirmed) {
		return {status = .Outcome_Unknown}
	}
	return reply
}

@(private)
Preview_Output :: struct {
	intent, confirmation, role, operation, target: string,
	expires_at: i64,
	messages, recipients, attachments, scheduled: int,
	paid: bool,
}

@(private)
write_result :: proc(result: ^writer.Result, observations: ^Observations = nil) -> Reply {
	if result.state == .Invalid {return {status = .Denied}}
	ids: [100]string
	for &item, i in result.messages[:result.count] {ids[i] = writer.message_id(&item)}
	data: model.Document
	defer model.close(&data)
	var_result := Result_Output{state = state_name(result.state), ids = ids[:result.count]}
	names: [100]string
	if observations != nil && observations.state != "" {
		var_result.reconciliation = observations.state
		for &observation, i in observations.events[:result.count] {names[i] = string(observation.text[:observation.length])}
		var_result.last_events = names[:result.count]
	}
	if len(result.output) > 0 {
		value, ok := model.open(&data, string(result.output), spec.MAX_BODY)
		if ok {var_result.data = value}
	}
	status := Status.Ok
	#partial switch result.state {
	case .Outcome_Unknown: status = .Outcome_Unknown
	case .Auth_Rejected, .Rejected, .Pre_Send_Failure: status = .Failed
	case:
	}
	return response(var_result, status)
}

@(private)
Result_Output :: struct {
	state: string,
	ids: []string,
	data: json.Value `json:",omitempty"`,
	reconciliation: string `json:",omitempty"`,
	last_events: []string `json:",omitempty"`,
}

@(private)
state_name :: proc(state: writer.State) -> string {
	switch state {
	case .Invalid: return "invalid"
	case .Planned: return "planned"
	case .Outcome_Unknown: return "outcome_unknown"
	case .Pre_Send_Failure: return "pre_send_failure"
	case .Auth_Rejected: return "auth_rejected"
	case .Rejected: return "rejected"
	case .Accepted_Pending: return "accepted_pending"
	case .Confirmed: return "confirmed"
	}
	return ""
}

@(private)
Observed_Event :: struct {
	length: int,
	text: [64]u8,
}

@(private)
Observations :: struct {
	state: string,
	events: [100]Observed_Event,
}

@(private)
correlate :: proc(host: ^Host, writer_session: ^account.Session, args: ^spec.Selection,
                  result: ^writer.Result) -> Observations {
	if args.read_grant != "emails.get" {return {state = "unavailable"}}
	session: account.Session
	defer account.session_close(&session)
	if account.session_open(&session, &host.account_env, args.read_account, .Reader) != .Ok ||
				session.policy.subject != writer_session.policy.subject {return {state = "unavailable"}}
	known := 0
	for &item in result.messages[:result.count] {
		id := writer.message_id(&item)
		if id != "" {
			if !account.allows(&session.policy, .Emails_Get, id, "") {return {state = "unavailable"}}
			known += 1
		}
	}
	if known == 0 {return {state = "no_known_ids"}}
	api: transport.Client
	if !api_open(&api, host.env) {return {state = "unavailable"}}
	defer transport.client_close(&api)
	observed := Observations{state = "checked"}
	for &item, index in result.messages[:result.count] {
		id := writer.message_id(&item)
		if id == "" {continue}
		selection := spec.Selection{id = .Emails_Get, mode = .Execute, target = id, role = .Reader,
			account = args.read_account, grant = "emails.get"}
		data, st := reader.execute(&session, &api, &selection)
		defer delete(data)
		if st != .Ok {return {state = "unavailable"}}
		doc: model.Document
		defer model.close(&doc)
		parsed, valid := model.open(&doc, string(data), spec.MAX_JSON)
		obj, object := parsed.(json.Object)
		if !valid || !object {return {state = "unavailable"}}
		event := model.text(obj, "last_event")
		if spec.visible(event, 64) {observed.events[index].length = copy(observed.events[index].text[:], event)}
	}
	if !account.session_live(&session) || !account.session_live(writer_session) {return {state = "unavailable"}}
	return observed
}

@(private)
verify_command :: proc(host: ^Host, session: ^account.Session, args: ^spec.Selection, digests: Input_Digests) -> Reply {
	if args.mode != .Execute {return {}}
	headers, h_ok := storage.read_file(args.headers, spec.MAX_HEADERS)
	defer storage.file_destroy(&headers)
	body, b_ok := storage.read_file(args.body, session.policy.limits[.Verify].bytes)
	defer storage.file_destroy(&body)
	if !h_ok || !b_ok || digests.headers != {} && digests.headers != headers.digest ||
				digests.body != {} && digests.body != body.digest {return {status = .Denied}}
	records := storage.open_records(host.app)
	if records < 0 {return {status = .Denied}}
	defer posix.close(records)
	text: [4096]u8
	n, result := hook.execute(session, host.app, records, args, &headers, &body, text[:])
	#partial switch result {
	case .Verified:
		bytes, err := make([]u8, n)
		if err != nil {return {status = .Outcome_Unknown if host.env.active != nil else .Failed}}
		copy(bytes, text[:n])
		return {.Ok, bytes}
	case .Replay: return response(struct{state: string}{"replay"}, .Denied)
	case .Storage_Unknown: return {status = .Outcome_Unknown}
	case: return {status = .Denied}
	}
}


@(private)
update_reader :: proc(host: ^Host, session, current: ^account.Session, args: ^spec.Selection) -> bool {
	if args.state_grant != "emails.get" || args.state_account == args.account ||
				account.session_open(current, &host.account_env, args.state_account, .Reader) != .Ok {
		return false
	}
	return current.policy.subject == session.policy.subject &&
		account.allows(&current.policy, .Emails_Get, args.target, "")
}

@(private)
update_binding :: proc(reader_session: ^account.Session) -> storage.Digest {
	login := reader_session.binding.login
	numbers := [2]u64be{u64be(reader_session.binding.generation), u64be(reader_session.seen.expires_at)}
	return storage.frame_hash("resend/update-reader/v1", reader_session.name, reader_session.binding.subject,
		reader_session.binding.policy, string(login[:]), string((cast(^[16]u8)&numbers)[:]))
}

@(private)
update_state :: proc(host: ^Host, session, current: ^account.Session, args: ^spec.Selection,
                     reader_binding: storage.Digest) -> (writer.Observation, bool) {
	api: transport.Client
	if !api_open(&api, host.env) {return {}, false}
	defer transport.client_close(&api)
	get := spec.Selection{id = .Emails_Get, mode = .Execute, role = .Reader, grant = "emails.get",
		account = current.name, target = args.target}
	bytes, st := reader.execute(current, &api, &get)
	defer delete(bytes)
	if st != .Ok {return {}, false}
	doc: model.Document
	defer model.close(&doc)
	value, valid := model.open(&doc, string(bytes), spec.MAX_BODY)
	object, obj := value.(json.Object)
	scheduled := model.text(object, "scheduled_at")
	unix, parsed := writer.scheduled_time(scheduled)
	if !valid || !obj || model.text(object, "id") != args.target ||
				model.text(object, "last_event") != "scheduled" || !parsed ||
				unix <= account.wall_now(current.env) {return {}, false}
	binding := reader_binding
	fingerprint := storage.frame_hash("resend/update-state/v1", args.target, scheduled, "scheduled", string(binding[:]))
	return {fingerprint, current, account.session_live, binding}, account.session_live(current) && account.session_live(session)
}
