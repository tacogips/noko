#+build darwin
package tiktokbusiness

import "core:mem"
import "core:slice"
import spec "spec"
import fx "../soceffects"
import auth "../auth"
import sa "../socialauth"
import sec "../secret"

@(private)
Import_Proof :: struct {
	host: ^Host,
	policy: ^sa.Policy,
	kind: sa.Credential_Kind,
	counterpart: sec.Secret,
	wire: fx.Wire,
	seal: fx.Digest,
	access: fx.Access,
}

@(private)
proof_live :: proc(user: rawptr) -> bool {
	c := (^Import_Proof)(user)
	return c.host.effects.live != nil && c.host.effects.live(c.host.effects.user)
}

@(private)
proof_allow :: proc(user: rawptr, auth: fx.Authorization) -> bool {
	c := (^Import_Proof)(user)
	if auth.access != c.access || !proof_live(c) {return false}
	return auth.http_authority == "" || auth.method == .GET && auth.http_authority == spec.HOST &&
		auth.http_target == spec.get(.Advertisers_List).path && auth.wire == c.seal
}

@(private)
proof_build :: proc(user: rawptr, cursor: string, allocator: mem.Allocator) -> (fx.Wire, bool) {
	_ = allocator
	return (^Import_Proof)(user).wire, cursor == ""
}

@(private)
proof_decode :: proc(user: rawptr, reply: ^fx.Response, a: mem.Allocator) -> (fx.Page, bool) {
	c := (^Import_Proof)(user)
	code, data, _, ok := envelope(reply, a)
	if !ok || code.text != "0" || data.kind != .Object {return {}, false}
	list, found := fx.json_member(data, "list")
	if !found || list.kind != .Array {return {}, false}
	required_subject := false
	for item in list.items {
		if text_member(item, "advertiser_id") == c.policy.subject {required_subject = true; break}
	}
	if !required_subject {return {}, false}
	for target in c.policy.targets {
		if target == "" {continue}
		matched := false
		for item in list.items {
			if text_member(item, "advertiser_id") == target {matched = true; break}
		}
		if !matched {return {}, false}
	}
	return {}, true
}

@(private)
verify_import :: proc(user: rawptr, expected: sa.Identity, kind: sa.Credential_Kind, credential: sec.Secret, expiry: i64) -> bool {
	proof := (^Import_Proof)(user)
	p := proof.policy
	if p.issuer != expected.issuer || p.subject != expected.subject || p.client != expected.client ||
	   p.scopes != expected.scopes || kind != proof.kind || credential == nil || proof.counterpart == nil ||
	   kind == .Bearer && expiry <= proof.host.auth.now(proof.host.auth.clock_ctx) {return false}
	token, app := credential, proof.counterpart
	if kind == .App_Secret {token, app = app, token}
	buf: [fx.MAX_TARGET]u8
	defer mem.zero_explicit(&buf, size_of(buf))
	wire, built := make_read_wire(.Advertisers_List, spec.Advertiser_List{}, token, app, p.client, buf[:], context.allocator)
	defer sec.destroy(&wire.sealed_target)
	if !built {return false}
	proof.wire = wire
	defer {proof.wire = {}}
	proof.seal, built = fx.wire_digest(&wire)
	if !built {return false}
	proof.access = {
		family = .TikTok_Business, operation = u16(spec.ID.Advertisers_List),
		owner = commitment("noko.tiktok-business.import-owner.v1", {p.owner, p.issuer, p.subject}),
		rights = commitment("noko.tiktok-business.import-rights.v1", {p.account, p.client}),
		generation = commitment("noko.tiktok-business.import-kind.v1", {"app-secret" if kind == .App_Secret else "bearer"}),
	}
	ctx := proof.host.effects
	ctx.user, ctx.live, ctx.authorize = proof, proof_live, proof_allow
	result, _ := fx.read_pages(&ctx, proof.access, "", {1, spec.BODY_LIMIT, 0, 1}, proof_build, proof_decode, context.allocator)
	return result.category == .Complete
}

// The caller obtains both secrets via an explicit private owner channel.
// The proof credential is foreground-only and is never stored with this alias.
import_login :: proc(host: ^Host, policy: sa.Policy, token, counterpart: sec.Secret, expires: i64,
                     observed: auth.Observed) -> (u64, auth.Status) {
	if host == nil || host.auth == nil || !spec.alias_valid(policy.account) || policy.issuer != spec.ORIGIN ||
	   !spec.decimal_id(policy.subject) || !spec.decimal_id(policy.client) || token == nil || counterpart == nil ||
	   !sec.visible(sec.expose(counterpart)) || policy.origin != .TikTok {return 0, .Invalid}
	for target in policy.targets {
		if target != "" && !spec.decimal_id(target) {return 0, .Invalid}
	}
	list := sa.Right{sa.Operation(spec.ID.Advertisers_List), spec.get(.Advertisers_List).name}
	if policy.credential == .App_Secret &&
	   (policy.profile != .TikTok_Reader || len(policy.rights) != 1 || policy.rights[0] != list ||
	    len(policy.targets) != 1 || policy.targets[0] != "" || len(policy.roots) != 1 || policy.roots[0] != "") {
		return 0, .Invalid
	}
	if policy.credential != .Bearer && policy.credential != .App_Secret {return 0, .Invalid}
	if policy.credential == .Bearer && slice.contains(policy.rights, list) && !slice.contains(policy.targets, "") {
		return 0, .Invalid
	}
	approved := policy
	proof := Import_Proof{host = host, policy = &approved, kind = policy.credential, counterpart = counterpart}
	env := host.auth^
	env.provider = {&proof, verify_import, nil}
	supplied := auth.Grant{access = token, subject = policy.subject, client_id = policy.client, scopes = policy.scopes, expires_at = expires}
	return sa.login(&env, policy, supplied, observed)
}

// The retired profile file is an offline migration inventory. Its named
// environment variables are metadata and are never resolved by the CLI.
config_valid :: proc(text: string, scratch: mem.Allocator) -> bool {
	root, parsed := fx.decode_json(text, fx.json_bounds(spec.INPUT_LIMIT), scratch)
	if parsed != .Valid || root.kind != .Object || len(root.keys) != 2 {return false}
	version, present := count(root, "schemaVersion")
	profiles, has_profiles := fx.json_member(root, "profiles")
	if !present || version != 1 || !has_profiles || profiles.kind != .Array || len(profiles.items) == 0 {return false}
	for entry, i in profiles.items {
		if entry.kind != .Object {return false}
		for key in entry.keys {
			switch key {
			case "id", "capability", "apiVersion", "accessTokenEnvironmentVariable", "advertiserIds",
			     "operations", "appId", "appSecretEnvironmentVariable":
			case: return false
			}
		}
		name := text_member(entry, "id")
		for earlier in profiles.items[:i] {if name == text_member(earlier, "id") {return false}}
		if !spec.alias_valid(name) || text_member(entry, "apiVersion") != spec.API_VERSION ||
		   !env_name(text_member(entry, "accessTokenEnvironmentVariable")) {return false}
		role := spec.Role.Invalid
		switch text_member(entry, "capability") {
		case "reader": role = .Reader
		case "writer": role = .Writer
		case: return false
		}
		ids, ids_ok := fx.json_member(entry, "advertiserIds")
		ops, ops_ok := fx.json_member(entry, "operations")
		if !ids_ok || !ops_ok || ids.kind != .Array || ops.kind != .Array ||
		   len(ids.items) == 0 || len(ops.items) == 0 {return false}
		for id, j in ids.items {
			if id.kind != .String || !spec.decimal_id(id.text) {return false}
			for earlier in ids.items[:j] {if earlier.text == id.text {return false}}
		}
		granted: bit_set[spec.ID]
		for op in ops.items {
			id := spec.resolve(op.text)
			if op.kind != .String || id == .Invalid || id in granted || spec.get(id).role != role {return false}
			granted += {id}
		}
		if .Advertisers_List in granted {
			if text_member(entry, "appId") == "" || !env_name(text_member(entry, "appSecretEnvironmentVariable")) {return false}
		} else if member_present(entry, "appId") || member_present(entry, "appSecretEnvironmentVariable") {
			return false
		}
	}
	return true
}

@(private)
env_name :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 128 || s[0] < 'A' || s[0] > 'Z' ||
	   s == "HOME" || s == "PATH" || s == "USER" || s == "LOGNAME" || s == "SHELL" {return false}
	for c in s {if !(c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_') {return false}}
	return true
}

// Decode the explicit private login packet. Policy strings borrow scratch;
// the two returned secret handles are owned by the caller.
decode_login :: proc(packet: []u8, owner: string, a: mem.Allocator) -> (sa.Policy, sec.Secret, sec.Secret, i64, bool) {
	node, decoded := fx.decode_json(string(packet), fx.json_bounds(spec.INPUT_LIMIT), a)
	if decoded != .Valid || node.kind != .Object {return {}, nil, nil, 0, false}
	token_text, proof_text := text_member(node, "credential"), text_member(node, "proof")
	defer if token_text != "" {mem.zero_explicit(raw_data(transmute([]u8)token_text), len(token_text))}
	defer if proof_text != "" {mem.zero_explicit(raw_data(transmute([]u8)proof_text), len(proof_text))}
	if len(node.keys) != 4 {return {}, nil, nil, 0, false}
	expiry, has_expiry := count(node, "expiresAt")
	if !has_expiry || expiry > u64(max(i64)) || token_text == "" || proof_text == "" ||
	   !sec.visible(token_text) || !sec.visible(proof_text) {return {}, nil, nil, 0, false}
	p, policy_ok := login_policy(node, owner, a)
	if !policy_ok {return {}, nil, nil, 0, false}
	token, token_ok := sec.make_secret(token_text)
	if !token_ok {sa.policy_destroy(&p, a); return {}, nil, nil, 0, false}
	proof, proof_ok := sec.make_secret(proof_text)
	if !proof_ok {sec.destroy(&token); sa.policy_destroy(&p, a); return {}, nil, nil, 0, false}
	return p, token, proof, i64(expiry), true
}

@(private)
login_policy :: proc(node: fx.JSON_Node, owner: string, a: mem.Allocator) -> (sa.Policy, bool) {
	encoded, present := fx.json_member(node, "policy")
	if !present {return {}, false}
	if encoded.kind == .String {
		p, status := sa.policy_decode(encoded.text, owner, catalog, a)
		return p, status == .Ok
	}
	if encoded.kind != .Object || len(encoded.keys) != 12 {return {}, false}
	version, has_version := count(encoded, "version")
	if !has_version || version != sa.POLICY_VERSION {return {}, false}
	p := sa.Policy{version = sa.POLICY_VERSION, owner = owner, origin = .TikTok,
		account = text_member(encoded, "account"), issuer = text_member(encoded, "issuer"),
		subject = text_member(encoded, "subject"), client = text_member(encoded, "client"),
		scopes = text_member(encoded, "scopes")}
	switch text_member(encoded, "role") {
	case "reader": p.profile = .TikTok_Reader
	case "writer": p.profile = .TikTok_Writer
	case: return {}, false
	}
	switch text_member(encoded, "kind") {
	case "bearer": p.credential = .Bearer
	case "app-secret": p.credential = .App_Secret
	case: return {}, false
	}
	if field, exists := fx.json_member(encoded, "scopes"); !exists || field.kind != .String {return {}, false}
	names, names_ok := fx.json_member(encoded, "operations")
	scope, scope_ok := fx.json_member(encoded, "advertisers")
	roots, roots_ok := fx.json_member(encoded, "roots")
	limits, limits_ok := fx.json_member(encoded, "limits")
	if !names_ok || !scope_ok || !roots_ok || !limits_ok || names.kind != .Array || scope.kind != .Array ||
	   roots.kind != .Array || limits.kind != .Object || len(limits.keys) != 5 ||
	   len(names.items) < 1 || len(names.items) > len(spec.ROWS) ||
	   len(scope.items) < 1 || len(roots.items) < 1 {return {}, false}
	request, request_ok := count(limits, "requestBytes")
	response, response_ok := count(limits, "responseBytes")
	file, file_ok := count(limits, "fileBytes")
	requests, requests_ok := count(limits, "requests")
	seconds, seconds_ok := count(limits, "seconds")
	if !request_ok || !response_ok || !file_ok || !requests_ok || !seconds_ok ||
	   request > spec.INPUT_LIMIT || file > spec.INPUT_LIMIT || response > spec.BODY_LIMIT ||
	   requests > spec.ATTEMPTS || seconds > 120 {return {}, false}
	p.limits = {request, response, file, u32(requests), u32(seconds)}
	operations, op_err := make([]sa.Right, len(names.items), a)
	targets, target_err := make([]string, len(scope.items), a)
	paths, path_err := make([]string, len(roots.items), a)
	if op_err != nil || target_err != nil || path_err != nil {return {}, false}
	for item, i in names.items {
		row := spec.get(spec.resolve(item.text))
		if item.kind != .String || row.id == .Invalid || profile(row.role) != p.profile {return {}, false}
		operations[i] = {sa.Operation(row.id), row.name}
	}
	for item, i in scope.items {
		if item.kind != .String || item.text != "" && !spec.decimal_id(item.text) {return {}, false}
		targets[i] = item.text
	}
	for item, i in roots.items {
		if item.kind != .String {return {}, false}
		paths[i] = item.text
	}
	p.rights, p.targets, p.roots = operations, targets, paths
	return p, true
}
