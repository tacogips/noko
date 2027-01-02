package resend_attachments

import "core:encoding/json"
import "core:strings"
import "core:time"
import "../../auth"
import "../../secret"
import "../../transport"
import "../account"
import "../model"
import "../reader"
import "../spec"
import "../storage"

Result :: enum u8 {Invalid, Ok, Denied, Unavailable, Publication_Unknown}

@(private)
Download :: struct {
	session: ^account.Session,
	expiry: i64,
}

@(private)
download_live :: proc(ctx: rawptr) -> bool {
	job := (^Download)(ctx)
	return account.session_live(job.session) && account.wall_now(job.session.env) < job.expiry
}

// The anonymous client must be configured with the login's one policy host.
// The metadata request and download have independent exact authority.
execute :: proc(session: ^account.Session, api, anonymous: ^transport.Client,
                args: ^spec.Selection) -> (u64, Result) {
	op := spec.attachment_metadata(args.id)
	if op == .Invalid || !spec.operation_valid(args) || args.read_grant != spec.get(op).name || args.output != args.create_grant ||
				!account.download_host(session.policy.download_origin) ||
				!account.allows(&session.policy, args.id, args.target, args.attachment) ||
				!account.allows(&session.policy, op, args.target, args.attachment) {return 0, .Denied}
	parent, ready := storage.output_ready(args.output)
	if !ready {return 0, .Denied}
	response, lease, status := reader.fetch(session, api, op, args.target, args.attachment)
	defer transport.response_destroy(&response)
	defer auth.lease_destroy(&lease)
	if status != .Ok {return 0, .Unavailable}
	doc: model.Document
	defer model.close(&doc)
	value, decoded := model.open(&doc, string(response.body), spec.MAX_BODY)
	item, object := value.(json.Object)
	if !decoded || !object || !reader.attachment_matches(item, args.target, args.attachment, op == .Received_Get) {
		return 0, .Unavailable
	}
	length, integral := model.integer(item, "size")
	if !integral || length < 0 || length > i64(session.policy.limits[args.id].bytes) {return 0, .Unavailable}
	expires := model.text(item, "expires_at")
	expiry, consumed := time.iso8601_to_time_utc(expires)
	if consumed == 0 || consumed != len(expires) {return 0, .Unavailable}
	now := account.wall_now(session.env)
	expiry_seconds := time.time_to_unix(expiry)
	if expiry_seconds <= now {return 0, .Unavailable}
	link := model.text(item, "download_url")
	pin := session.policy.download_origin
	if !strings.has_prefix(link, pin) || len(link) <= len(pin) || link[len(pin)] != '/' {return 0, .Denied}
	target_text := link[len(pin):]
	if !transport.signed_origin_form(target_text) || !model.safe_string(target_text, secret.expose(lease.access), check_token_shape = false) {
		return 0, .Denied
	}
	target, stored := secret.make_secret(target_text)
	if !stored {return 0, .Unavailable}
	defer secret.destroy(&target)
	job := Download{session, expiry_seconds}
	admission := transport.Live_Admission{&job, download_live}
	guard: storage.Destination
	destination := storage.destination(&guard, args.output, parent, admission)
	result, fault := transport.signed_download(anonymous, pin, target, u64(length), {
		body = u64(session.policy.limits[args.id].bytes), error_body = 64 * 1024,
		total = account.remaining(session.env), attempts = 1,
	}, admission, session.env.cancel, args.output, destination)
	if result == .Unsynced {return 0, .Publication_Unknown}
	if result != .Ok || fault.code != .None {return 0, .Unavailable}
	return u64(length), .Ok
}
