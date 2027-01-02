#+build darwin
package main

import "core:crypto/sha2"
import "core:os"
import "core:sys/posix"

import auth "../../connectors/auth"
import gd "../../connectors/googledocs"
import google "../../connectors/google"
import http "../../../vendor/odin-http-client/odin/http"
import review "../../connectors/productivityreview"
import registry "../../connectors/registry"
import spec "../../connectors/googledocs/spec"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
DOCS_OAUTH_HOST :: "oauth2.googleapis.com"

@(private)
docs_hash :: proc(bytes: []u8) -> review.Digest {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, bytes)
	digest: review.Digest
	sha2.final(&h, digest[:])
	return digest
}

@(private)
docs_frame :: proc(h: ^sha2.Context_256, fields: ..string) {
	for value in fields {
		n := u64be(len(value))
		sha2.update(h, (cast(^[8]u8)&n)[:])
		sha2.update(h, transmute([]u8)value)
	}
}

@(private)
docs_frame_numbers :: proc(h: ^sha2.Context_256, items: ..u64) {
	for item in items {
		number := u64be(item)
		docs_frame(h, transmute(string)(cast(^[8]u8)&number)[:])
	}
}

@(private)
docs_hex :: proc(bytes, output: []u8) -> string {
	alphabet := "0123456789abcdef"
	if len(bytes) > len(output)/2 {return ""}
	for value, i in bytes {
		output[2*i], output[2*i+1] = alphabet[value >> 4], alphabet[value & 15]
	}
	return string(output[:2*len(bytes)])
}

@(private)
docs_decode_hex :: proc(text: string, output: []u8) -> bool {
	if !spec.docs_hex_valid(text, 2*len(output)) {return false}
	for &byte, i in output {
		upper, lower := text[2*i], text[2*i+1]
		a := upper-'0' if upper <= '9' else upper-'a'+10
		b := lower-'0' if lower <= '9' else lower-'a'+10
		byte = a << 4 | b
	}
	return true
}

@(private)
docs_need :: proc(op: spec.ID) -> (google.Need, string, bool) {
	row := spec.identity(op)
	if row.product != .Docs {return {}, "", false}
	need := google.Need{.Docs, .Reader if row.role == .Reader else .Writer}
	scopes, known := google.scopes_for(need)
	if !known || len(scopes) != 1 || scopes[0] == "" {return {}, "", false}
	family, registered := registry.find("googledocs")
	oauth, oauth_registered := registry.find(google.SERVICE)
	if !registered || !oauth_registered || len(oauth.hosts) != 1 || oauth.hosts[0] != DOCS_OAUTH_HOST ||
	   len(oauth.credential_hosts) != 0 || family.credential_header != "Authorization" ||
	   family.credential_prefix != "Bearer " {return {}, "", false}
	found_host, found_credential_host: bool
	for host in family.hosts {found_host ||= host == spec.DOCS_HOST}
	for host in family.credential_hosts {found_credential_host ||= host == spec.DOCS_HOST}
	if !found_host || !found_credential_host {return {}, "", false}
	for operation in family.operations {
		if operation.id == row.suffix {
			effect := registry.Effect.Read if row.effect == .Read else registry.Effect.Write
			return need, scopes[0], operation.effect == effect && operation.scope == scopes[0]
		}
	}
	return {}, "", false
}

@(private)
docs_summary_valid :: proc(summary: ^auth.Summary, scope: string) -> bool {
	return summary.state == .Active && summary.login != {} && summary.generation != 0 && summary.expires_at > 0 &&
	       summary.subject == "" && summary.policy == "" && summary.scopes == scope
}

@(private)
docs_summary :: proc(store: ^Gmail_Workflow_Store, home, account, scope: string) -> (auth.Login, bool) {
	checked, status := saved_google_account_inspect(&store.credentials, account, docs_now(nil))
	defer auth.summary_destroy(&checked)
	if status != .Ok || !docs_summary_valid(&checked, scope) ||
	   !gmail_workflow_store_live(store, home) {return {}, false}
	return checked.login, true
}

// Stable across token renewal. Request-specific rights are framed by
// docs_request_digest and sealed by the host alongside this account identity.
@(private)
docs_account_digest :: proc(store: ^Gmail_Workflow_Store, op: spec.ID, account, scope: string, login: auth.Login) -> review.Digest {
	root := store.binding
	login := login
	row := spec.identity(op)
	h: sha2.Context_256
	sha2.init_256(&h)
	docs_frame(&h, "noko/saved-docs/account/v1", rh.NATIVE_CATALOG_OWNER, row.qualified, account, scope,
	           spec.DOCS_HOST, transmute(string)login[:])
	docs_frame_numbers(&h, spec.VERSION, u64(row.role), u64(row.effect), u64(posix.geteuid()),
	                   root.app_device, root.app_inode, root.credential_device, root.credential_inode,
	                   root.google_device, root.google_inode)
	digest: review.Digest
	sha2.final(&h, digest[:])
	return digest
}

@(private)
docs_preview_digest :: proc(preview: rh.Native_Connector_Preview) -> (review.Digest, bool) {
	if !rh.catalog_coord_valid(preview.snapshot) || !rh.catalog_id_valid(preview.step) ||
	   preview.source == {} || preview.instance == {} {return {}, false}
	p := preview
	h: sha2.Context_256
	sha2.init_256(&h)
	docs_frame(&h, "noko/saved-docs/preview/v1", p.snapshot.id, p.step, transmute(string)p.snapshot.authority[:],
	           transmute(string)p.source[:], transmute(string)p.instance[:])
	docs_frame_numbers(&h, u64(p.snapshot.sequence))
	digest: review.Digest
	sha2.final(&h, digest[:])
	return digest, true
}

@(private)
docs_request_digest :: proc(request: ^gd.Saved_Request, selection: spec.Selection, read_path: string) -> review.Digest {
	body, upload := docs_hash(request.body), docs_hash(request.upload)
	input := request.input
	h: sha2.Context_256
	sha2.init_256(&h)
	docs_frame(&h, "noko/saved-docs/request/v1", request.identity.qualified, request.host, request.url, read_path,
	           selection.input_sha256, transmute(string)body[:], transmute(string)upload[:])
	docs_frame_numbers(&h, u64(request.method), u64(read_path != ""), u64(len(request.body)), u64(len(request.upload)),
	                  input.file.device, input.file.inode, input.file.owner, input.parent.device, input.parent.inode,
	                  input.parent.owner, u64(len(request.headers)))
	for header in request.headers {docs_frame(&h, header.name, header.value)}
	digest: review.Digest
	sha2.final(&h, digest[:])
	return digest
}

@(private)
docs_slot_digest :: proc(subject: review.Subject, approval: review.Digest) -> [32]u8 {
	s, a := subject, approval
	h: sha2.Context_256
	sha2.init_256(&h)
	docs_frame(&h, "noko/saved-docs/slot/v1", s.operation, transmute(string)s.binding[:],
	           transmute(string)s.preview[:], transmute(string)s.request[:], transmute(string)a[:])
	digest: [32]u8
	sha2.final(&h, digest[:])
	return digest
}

// The shared builder is the sole source of method, headers and body bytes.
@(private)
docs_request :: proc(prepared: ^gd.Prepared, view: ^fp.Docs_View, input: gd.Input_Identity,
                    binding, preview: review.Digest) -> (gd.Saved_Request, review.Subject, bool) {
	headers: [4]http.Field
	scratch: [80]u8
	request, projected := gd.saved_request(prepared, &headers, &scratch)
	need, _, valid := docs_need(view.operation)
	selection := fp.docs_selection(view)
	row := spec.identity(view.operation)
	if !projected || !valid || request.host != spec.DOCS_HOST || request.account != view.account ||
	   request.identity != row || request.need != need || request.sink != {} || request.input != input ||
	   len(request.upload) != 0 || (request.method != .GET || len(request.body) != 0 if row.effect == .Read else
	                               request.method != .POST || len(request.body) == 0) {
		return {}, {}, false
	}
	digest := docs_request_digest(&request, selection, spec.docs_value(selection, .Json_File))
	// The projected headers borrow local buffers and are only used above.
	request.headers = nil
	return request, {.Docs, row.qualified, binding, binding, preview, digest}, true
}

@(private)
docs_workflow_bind :: proc(view: fp.Docs_View, grant: ^rh.Docs_Grant, preview: rh.Native_Connector_Preview,
                           fresh: bool) -> ([32]u8, bool) {
	scoped := rh.Service_Grant(grant^) if grant != nil else nil
	if !rh.native_service_grant_matches(&scoped, .Docs, view) {return {}, false}
	pin, pinned := docs_preview_digest(preview)
	_, scope, registered := docs_need(view.operation)
	home, has_home := os.lookup_env_alloc("HOME", context.allocator)
	defer if has_home {delete(home)}
	if !pinned || !registered || !has_home || !docs_fixture_home(home) {return {}, false}
	store, opened := gmail_workflow_store_open(home)
	if !opened {return {}, false}
	identity, bound := docs_bind_open(&store, home, view, grant^, pin, scope, fresh)
	closed := gmail_workflow_store_close(&store)
	if !bound || !closed || identity == {} {return {}, false}
	return identity, true
}

@(private)
docs_bind_open :: proc(store: ^Gmail_Workflow_Store, home: string, view: fp.Docs_View,
                      grant: rh.Docs_Grant, preview: review.Digest, scope: string, fresh: bool) -> ([32]u8, bool) {
	view := view
	account, bound := docs_summary(store, home, view.account, scope)
	if !bound {return {}, false}
	binding := docs_account_digest(store, view.operation, view.account, scope, account)
	row := spec.identity(view.operation)
	subject := review.Subject{family = .Docs, operation = row.qualified,
	                          principal = binding, binding = binding, preview = preview}
	if fresh || row.effect == .Read {
		a := context.allocator
		handle, opened := office_open_input(grant.read_grant, view.input_sha256, spec.DOCS_BODY_LIMIT, {}, a)
		if opened != .Ok {return {}, false}
		input := office_input_view(&handle)
		prepared, status := gd.prepare_saved(fp.docs_selection(&view), input, a)
		defer gd.prepared_destroy(&prepared)
		closed := gd.saved_input_close(&handle)
		if status != .Ok || !closed {return {}, false}
		_, projected, valid := docs_request(&prepared, &view, input.input, binding, preview)
		if !valid {return {}, false}
		subject = projected
	}
	commitment: review.Digest
	if spec.identity(view.operation).effect == .Change {
		id: review.ID
		confirm: review.Digest
		if !docs_decode_hex(grant.apply, id[:]) || !docs_decode_hex(grant.confirm, confirm[:]) {return {}, false}
		reviews, opened := review.open_at(store.app, false)
		if !opened {return {}, false}
		approval, approved := office_review_inspect(&reviews, id, confirm, &subject, fresh, docs_now(nil))
		closed := review.close(&reviews)
		if !approved || !closed || approval.commitment == {} {return {}, false}
		commitment = approval.commitment
	}
	current, live := docs_summary(store, home, view.account, scope)
	if !live || current != account {return {}, false}
	return docs_slot_digest(subject, commitment), true
}
