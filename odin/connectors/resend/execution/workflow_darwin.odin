package resend_execution

import "core:sys/posix"
import "../../auth"
import "../account"
import "../model"
import "../spec"
import "../storage"
import "../writer"

Input_Digests :: struct {
	input, headers, body: storage.Digest,
}

// Reconstructs a native worker's current admission fingerprint from its
// operands, login, policy and local references. No provider request occurs.
native_identity :: proc(env: ^Environment, args: ^spec.Selection, digests: Input_Digests,
                        preview: writer.Preview_Context, require_unused: bool) -> (storage.Digest, bool) {
	if !spec.operation_valid(args) {return {}, false}
	row := spec.get(args.id)
	host: Host
	if !host_open(&host, env) {return {}, false}
	defer posix.close(host.app)
	if !host_store(&host, false) {return {}, false}
	defer auth.close(&host.store)
	session: account.Session
	defer account.session_close(&session)
	if account.session_open(&session, &host.account_env, args.account, row.role) != .Ok ||
				!account.allows(&session.policy, args.id, args.target, args.attachment) {return {}, false}
	effect: storage.Digest
	if row.role == .Writer {
		if digests.input == {} || args.mode != .Apply {return {}, false}
		file, loaded := storage.read_file(args.input, session.policy.limits[args.id].bytes)
		defer storage.file_destroy(&file)
		if !loaded || file.digest != digests.input {return {}, false}
		records := storage.open_records(host.app)
		if records < 0 {return {}, false}
		defer posix.close(records)
		identity, approved := writer.workflow_approval({host.app, records}, &session, args, &file, preview, require_unused)
		if !approved {return {}, false}
		effect = identity
		if args.id == .Emails_Update {
			preflight: account.Session
			defer account.session_close(&preflight)
			if !update_reader(&host, &session, &preflight, args) {return {}, false}
			binding := update_binding(&preflight)
			effect = storage.frame_hash("resend/update-admission/v1", string(identity[:]), string(binding[:]))
		}
	} else if row.kind == .Verify {
		if !verified_inputs(args, digests, session.policy.limits[.Verify].bytes) {return {}, false}
		headers, body := digests.headers, digests.body
		effect = storage.frame_hash("resend/hook-inputs/v1", string(headers[:]), string(body[:]))
	} else if row.kind == .Download {
		if !account.allows(&session.policy, spec.attachment_metadata(args.id), args.target, args.attachment) {return {}, false}
		if require_unused {
			if _, ready := storage.output_ready(args.output); !ready {return {}, false}
		}
	}
	login := session.binding.login
	attributes := [3]u64be{u64be(session.binding.generation), u64be(session.seen.expires_at), u64be(args.limit)}
	return storage.frame_hash("resend/workflow-admission/v1", spec.ORIGIN, row.name, args.account, args.grant,
		args.target, args.attachment, args.before, args.after, args.output, args.input, args.read_grant,
		args.create_grant, args.headers, args.headers_grant, args.body, args.body_grant,
		args.state_account, args.state_grant, preview.source, preview.snapshot, preview.instance, preview.owner, preview.step,
		string(login[:]), session.binding.policy, string((cast(^[24]u8)&attributes)[:]), string(effect[:])), account.session_live(&session)
}

@(private)
verified_inputs :: proc(args: ^spec.Selection, digests: Input_Digests, cap: int) -> bool {
	if digests.body == {} || digests.headers == {} {return false}
	headers, h_ok := storage.read_file(args.headers, spec.MAX_HEADERS)
	defer storage.file_destroy(&headers)
	body, b_ok := storage.read_file(args.body, cap)
	defer storage.file_destroy(&body)
	return h_ok && b_ok && headers.digest == digests.headers && body.digest == digests.body
}

parse_digests :: proc(input, headers, body: string) -> (Input_Digests, bool) {
	result: Input_Digests
	if input != "" && !model.hex_read(result.input[:], input) ||
				headers != "" && !model.hex_read(result.headers[:], headers) ||
				body != "" && !model.hex_read(result.body[:], body) {return {}, false}
	return result, true
}
