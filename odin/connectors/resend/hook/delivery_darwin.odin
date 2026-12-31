package resend_hook

import "core:encoding/json"
import "core:mem"
import "core:sys/posix"
import "../../auth"
import "../../secret"
import "../account"
import "../model"
import "../spec"
import "../storage"

Result :: enum u8 {Invalid, Verified, Refused, Replay, Storage_Unknown}

Delivery :: struct {
	event_type, event_id, message_id: string,
}

// The output borrows the header/body documents owned by the caller.
@(private)
delivery :: proc(doc: ^model.Document, body: []u8, headers: Headers,
                 session: ^account.Session, key: string) -> (Delivery, bool) {
	value, parsed := model.open(doc, string(body), spec.MAX_BODY)
	root, object := value.(json.Object)
	details, detail_obj := root["data"].(json.Object)
	kind, message := model.text(root, "type"), model.text(details, "email_id")
	if !parsed || !object || !detail_obj || !event_kind(kind) || !spec.identifier(message) ||
				!model.safe_string(message, key) || !model.safe_string(headers.id, key) {return {}, false}
	// Account and endpoint on a payload, when supplied, must agree with the
	// identity already bound by the endpoint key and the writer's receipt.
	fields := [?]string{"account", "endpoint", "id"}
	for field in fields {
		if declared, exists := root[field]; exists {
			expected := session.policy.subject
			if field == "endpoint" {expected = session.policy.targets.endpoint}
			if field == "id" {expected = headers.id}
			text, is_text := declared.(json.String)
			if !is_text || text != expected {return {}, false}
		}
	}
	return {kind, headers.id, message}, true
}

@(private)
event_kind :: proc(kind: string) -> bool {
	switch kind {
	case "email.sent", "email.delivered", "email.delivery_delayed", "email.complained",
						"email.bounced", "email.opened", "email.clicked", "email.failed", "email.suppressed",
						"email.scheduled", "email.canceled":
		return true
	}
	return false
}

// Verifies, correlates, and persists one event before publishing a bounded
// projection in caller-owned storage. A durable key is stable across logins;
// body conflicts and exact duplicates are both replay refusals.
execute :: proc(session: ^account.Session, app, records: posix.FD, args: ^spec.Selection,
                headers_input, body: ^storage.File, out: []u8) -> (int, Result) {
	if !spec.operation_valid(args) || args.id != .Verify || args.headers_grant != args.headers || args.body_grant != args.body ||
				!account.allows(&session.policy, .Verify, "", "") || len(body.bytes) > session.policy.limits[.Verify].bytes {
		return 0, .Refused
	}
	headers_doc: model.Document
	defer model.close(&headers_doc)
	headers, valid := open_headers(&headers_doc, string(headers_input.bytes))
	if !valid {return 0, .Refused}
	token, leased := account.lease(session)
	defer auth.lease_destroy(&token)
	if leased != .Ok {return 0, .Refused}
	endpoint_secret := secret.expose(token.access)
	if !verify_signature(endpoint_secret, headers, body.bytes, account.wall_now(session.env)) {return 0, .Refused}
	doc: model.Document
	defer model.close(&doc)
	event, matched := delivery(&doc, body.bytes, headers, session, endpoint_secret)
	if !matched {return 0, .Refused}
	proof_key: storage.Key
	defer mem.zero_explicit(&proof_key, size_of(proof_key))
	if !storage.records_live(app, records) || !storage.signing_key(records, false, &proof_key) {return 0, .Storage_Unknown}
	owner := session.env.owner
	scope := storage.writer_scope(session.policy.targets.writer_account, session.policy.subject,
                               owner.uid, owner.device, owner.inode)
	if !storage.known_message(records, &proof_key, scope, event.message_id) {return 0, .Refused}
	// Bind to owner/tenant, logical endpoint and event ID, independently of the
	// login generation, prefix, alias, or the particular rotated secret.
	ref := storage.frame_hash("resend/event/v1", session.policy.subject, session.policy.targets.endpoint, event.event_id)
	safe, encoded := model.marshal(event)
	if !encoded {return 0, .Storage_Unknown}
	defer delete(safe)
	if len(safe) > len(out) || !model.safe_string(string(safe), endpoint_secret) {return 0, .Refused}
	if !account.session_live(session) || !storage.records_live(app, records) ||
				!in_window(headers.timestamp, account.wall_now(session.env)) {return 0, .Refused}
	name: [96]u8
	st := storage.write_once(records, storage.leaf(&name, "event-", ref[:]), body.digest[:])
	if st == .Exists {return 0, .Replay}
	if st != .Durable || !storage.records_live(app, records) || !account.session_live(session) ||
				!in_window(headers.timestamp, account.wall_now(session.env)) {return 0, .Storage_Unknown}
	return copy(out, safe), .Verified
}
