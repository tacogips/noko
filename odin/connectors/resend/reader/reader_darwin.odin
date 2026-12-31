package resend_reader

import "core:encoding/json"
import "../../auth"
import "../../secret"
import "../../transport"
import "../account"
import "../model"
import "../spec"

Status :: enum u8 {Invalid, Ok, Denied, Unavailable, Bad_Response, Limit, Cancelled}

// Both the response and lease belong to the caller after a successful request.
// A lease is used to scrub provider output before it can leave the connector.
fetch :: proc(session: ^account.Session, client: ^transport.Client,
              id: spec.ID, target, attachment: string,
              limit: int = 0, after: string = "", before: string = "") -> (transport.Response, auth.Lease, Status) {
	row := spec.get(id)
	if row.role != .Reader || row.kind != .List && row.kind != .Get ||
				!account.allows(&session.policy, id, target, attachment) {return {}, {}, .Denied}
	if row.kind == .List && (limit <= 0 || limit > session.policy.limits[id].items) {return {}, {}, .Limit}
	url: model.URL
	if !model.api_url(&url, id, target, attachment, limit, after, before) {return {}, {}, .Invalid}
	lease, st := account.lease(session)
	if st != .Ok {return {}, {}, .Denied}
	key := secret.expose(lease.access)
	if !model.safe_string(target, key) || !model.safe_string(attachment, key) ||
				!model.safe_string(after, key) || !model.safe_string(before, key) {
		auth.lease_destroy(&lease)
		return {}, {}, .Denied
	}
	rsp, failure := transport.perform(client, {
		method = .GET, url = string(url.buffer[:url.used]),
		credential = transport.Credential{spec.HOST, "Authorization", "Bearer ", lease.access},
		cancel = session.env.cancel, admission = {session, account.session_live},
		limits = {body = u64(session.policy.limits[id].bytes), error_body = 64 * 1024,
            total = min(account.remaining(session.env), account.CLOCK_BUDGET), attempts = 3},
	})
	if failure.code == .None && rsp.status == 200 && account.session_live(session) {return rsp, lease, .Ok}
	status := Status.Unavailable
	if rsp.status == 401 || rsp.status == 403 {status = .Denied}
	if failure.code == .Cancelled {status = .Cancelled}
	if failure.code == .Too_Large {status = .Limit}
	transport.response_destroy(&rsp)
	auth.lease_destroy(&lease)
	return {}, {}, status
}

// For providers omitting optional parent/direction fields the exact request
// path supplies the binding. If present, every independent claim must agree.
attachment_matches :: proc(o: json.Object, parent, id: string, incoming: bool) -> bool {
	if !spec.identifier(model.text(o, "id")) || id != "" && id != model.text(o, "id") {return false}
	for field, v in o {
		switch field {
		case "email_id", "parent_id":
			declared, ok := v.(json.String)
			if !ok || declared != parent {return false}
		case "direction":
			declared, ok := v.(json.String)
			if !ok || declared != ("received" if incoming else "sent") {return false}
		}
	}
	return true
}

@(private)
resource_matches :: proc(o: json.Object, session: ^account.Session, id: spec.ID,
                         target, attachment: string, listing: bool) -> (string, bool, bool) {
	remote := model.text(o, "id")
	if !spec.identifier(remote) {return "", false, false}
	policy := &session.policy.targets
	#partial switch id {
	case .Domains_List, .Domains_Get:
		name, state := model.text(o, "name"), model.text(o, "status")
		if !account.dns_name(name) || !spec.visible(state, 64) || !listing && remote != target {return "", false, false}
		return remote, account.contains(policy.domain_ids, remote) && account.contains(policy.domains, name), true
	case .Emails_List, .Emails_Get, .Receiving_List, .Receiving_Get:
		incoming := id == .Receiving_List || id == .Receiving_Get
		if !listing && remote != target || !direction_matches(o, incoming) {return "", false, false}
		return remote, account.contains(policy.received if incoming else policy.sent, remote), true
	case .Sent_List, .Sent_Get, .Received_List, .Received_Get:
		incoming := id == .Received_List || id == .Received_Get
		if !attachment_matches(o, target, attachment, incoming) {return "", false, false}
		return remote, account.contains(policy.attachments, remote), true
	}
	return "", false, false
}

@(private)
direction_matches :: proc(o: json.Object, incoming: bool) -> bool {
	if value, present := o["direction"]; present {
		dir, ok := value.(json.String)
		return ok && dir == ("received" if incoming else "sent")
	}
	return true
}

// Returns owned compact JSON. A list is accumulated only after each page has
// passed authorization and shape checks. Any failed page withholds the result.
execute :: proc(session: ^account.Session, client: ^transport.Client, args: ^spec.Selection) -> ([]u8, Status) {
	row := spec.get(args.id)
	if args.grant != row.name || row.kind != .List && row.kind != .Get {return nil, .Invalid}
	if row.kind == .Get {return single(session, client, args)}
	return listing(session, client, args)
}

@(private)
single :: proc(session: ^account.Session, client: ^transport.Client, args: ^spec.Selection) -> ([]u8, Status) {
	rsp, lease, status := fetch(session, client, args.id, args.target, args.attachment)
	defer transport.response_destroy(&rsp)
	defer auth.lease_destroy(&lease)
	if status != .Ok {return nil, status}
	doc: model.Document
	defer model.close(&doc)
	parsed, valid := model.open(&doc, string(rsp.body), spec.MAX_BODY)
	obj, object := parsed.(json.Object)
	if !valid || !object {return nil, .Bad_Response}
	_, allowed, matched := resource_matches(obj, session, args.id, args.target, args.attachment, false)
	if !matched || !allowed {return nil, .Bad_Response}
	key := secret.expose(lease.access)
	if !model.sanitize(&parsed, key) || !account.session_live(session) {return nil, .Bad_Response}
	bytes, good := model.marshal_safe(parsed, key, spec.MAX_JSON)
	if !good {return nil, .Bad_Response}
	if !account.session_live(session) {delete(bytes); return nil, .Cancelled}
	return bytes, .Ok
}

@(private)
append_chunk :: proc(out: ^[dynamic]u8, text: []u8) -> bool {
	if len(text) > spec.MAX_JSON - len(out^) {return false}
	_, err := append(out, ..text)
	return err == nil
}

@(private)
listing :: proc(session: ^account.Session, client: ^transport.Client, args: ^spec.Selection) -> ([]u8, Status) {
	policy_limit := session.policy.limits[args.id]
	limit := args.limit if args.limit != 0 else policy_limit.items
	if limit <= 0 || limit > policy_limit.items || policy_limit.pages <= 0 {return nil, .Limit}
	backwards := args.before != ""
	cursor := args.before if backwards else args.after
	pager: transport.Pager
	transport.pager_open(&pager, policy_limit.pages, spec.MAX_JSON)
	defer transport.pager_close(&pager)
	if !transport.pager_seed(&pager, cursor) {return nil, .Limit}
	out: [dynamic]u8
	out.allocator = context.allocator
	defer delete(out)
	if !append_chunk(&out, transmute([]u8)string(`{"data":[`)) {return nil, .Limit}
	seen_ids: map[[32]u8]bool
	defer delete(seen_ids)
	cursor_buffer: [512]u8
	pages, items := 0, 0
	for {
		rsp, lease, status := fetch(session, client, args.id, args.target, "", limit,
			"" if backwards else cursor, cursor if backwards else "")
		defer transport.response_destroy(&rsp)
		defer auth.lease_destroy(&lease)
		if status != .Ok {return nil, status}
		doc: model.Document
		defer model.close(&doc)
		parsed, valid := model.open(&doc, string(rsp.body), spec.MAX_BODY)
		root, is_object := parsed.(json.Object)
		data, array := root["data"].(json.Array)
		more, boolean := root["has_more"].(json.Boolean)
		if !valid || !is_object || !array || !boolean || len(data) > limit || more && len(data) == 0 {return nil, .Bad_Response}
		key := secret.expose(lease.access)
		next := ""
		for item, index in data {
			obj, object := item.(json.Object)
			id, allowed, matched := resource_matches(obj, session, args.id, args.target, "", true)
			if !object || !matched || !model.safe_string(id, key) {return nil, .Bad_Response}
			if backwards && index == 0 || !backwards && index == len(data)-1 {next = id}
			digest := model.digest_string(id)
			_, field, inserted, err := map_entry(&seen_ids, digest)
			if err != nil {return nil, .Limit}
			if !inserted {return nil, .Bad_Response}
			field^ = true
			if !allowed {continue}
			value := item
			if !model.sanitize(&value, key) {return nil, .Bad_Response}
			bytes, good := model.marshal_safe(value, key, spec.MAX_JSON)
			defer delete(bytes)
			if !good || items > 0 && !append_chunk(&out, {','}) || !append_chunk(&out, bytes) {return nil, .Limit}
			items += 1
		}
		pages += 1
		if !more {next = ""}
		step := transport.pager_advance(&pager, next, u64(len(rsp.body)))
		if step == .Done {
			tail: [96]u8
			suffix := model.page_suffix(tail[:], pages)
			if !append_chunk(&out, transmute([]u8)suffix) {return nil, .Limit}
			if !account.session_live(session) {return nil, .Cancelled}
			bytes, err := make([]u8, len(out))
			if err != nil {return nil, .Limit}
			copy(bytes, out[:])
			return bytes, .Ok
		}
		if step != .More {return nil, .Limit}
		// The next request runs before the document is destroyed only after copying
		// its cursor. A fixed buffer retains no secret and is bounded by identifier.
		if !account.session_live(session) {return nil, .Cancelled}
		cursor = string(cursor_buffer[:copy(cursor_buffer[:], next)])
	}
}
