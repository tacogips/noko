package wrike

import "core:encoding/json"
import "core:mem"
import "core:strings"
import auth "../auth"
import secret "../secret"
import "spec"
import "wire"

Credential_Kind :: enum u8 {Invalid, OAuth, Token}
Root_Identity :: struct {uid, device, inode: u64}

Right :: struct {
	op: spec.ID,
	target: spec.Target,
	max_pages, max_items, max_bytes: int,
	sink: string,
	sink_device, sink_inode: u64,
}

Policy :: struct {
	owner: Root_Identity,
	account, subject, host, client, scope: string,
	role: spec.Role,
	kind: Credential_Kind,
	rights: []Right,
	canonical: string,
}

@(private)
positive :: proc(o: json.Object, key: string, limit: int) -> int {
	value, ok := o[key].(json.Integer)
	return int(value) if ok && value > 0 && value <= i64(limit) else 0
}

@(private)
identity :: proc(o: json.Object, key: string, allow_zero := false) -> (u64, bool) {
	value, ok := o[key].(json.Integer)
	return u64(value) if value >= 0 else 0, ok && (value > 0 || allow_zero && value == 0)
}

@(private)
role_of :: proc(s: string) -> spec.Role {
	for role in ([?]spec.Role{.Reader, .Writer, .Admin}) {if s == spec.role_name(role) {return role}}
	return .Invalid
}

@(private)
kind_of :: proc(s: string) -> spec.Target_Kind {
	switch s {
	case "account": return .Account
	case "folder": return .Folder
	case "project": return .Project
	case "space": return .Space
	case "task": return .Task
	case "attachment": return .Attachment
	case "group": return .Group
	}
	return .Invalid
}

safe_path :: proc(path: string) -> bool {
	if !strings.has_prefix(path, "/") || len(path) < 2 || !spec.text(path, 1000) {return false}
	start := 1
	for at in 1..=len(path) {
		if at == len(path) || path[at] == '/' {
			part := path[start:at]
			if part == "" || part == "." || part == ".." || len(part) > 255 {return false}
			start = at + 1
		}
	}
	return true
}

// All returned strings and rights borrow the caller-owned arena. Canonical
// policy is compact JSON with sorted keys and a strictly ordered rights list.
decode_policy :: proc(source: string, owner: Root_Identity, allocator: mem.Allocator) -> (Policy, bool) {
	decoded, ok := wire.parse(source, secret.MAX_BYTES, allocator)
	o, object := decoded.(json.Object)
	if !ok || !object || len(o) != 10 || positive(o, "version", 1) != 1 ||
	   wire.member(o, "family") != spec.FAMILY {return {}, false}
	own, owns := o["owner"].(json.Object)
	uid, uok := identity(own, "uid", true)
	dev, dok := identity(own, "device")
	ino, iok := identity(own, "inode")
	if !owns || len(own) != 3 || !uok || !dok || !iok || (Root_Identity{uid, dev, ino}) != owner {return {}, false}
	p := Policy{owner = owner, account = wire.member(o, "account"), subject = wire.member(o, "subject"),
	            role = role_of(wire.member(o, "role")), scope = wire.member(o, "scope")}
	origin := wire.member(o, "origin")
	if !strings.has_prefix(origin, "https://") {return {}, false}
	p.host = origin[len("https://"):]
	if !spec.host_valid(p.host) || !spec.account_name(p.account) || !spec.identifier(p.subject) ||
	   !spec.scope_allowed(p.role, p.scope) {return {}, false}
	credential, has_credential := o["credential"].(json.Object)
	if !has_credential {return {}, false}
	switch wire.member(credential, "kind") {
	case "oauth":
		p.kind, p.client = .OAuth, wire.member(credential, "clientId")
		if len(credential) != 2 || !spec.identifier(p.client) {return {}, false}
	case "token":
		p.kind = .Token
		if len(credential) != 1 {return {}, false}
	case: return {}, false
	}
	entries, list := o["rights"].(json.Array)
	if !list || len(entries) == 0 || len(entries) > 128 {return {}, false}
	rights, err := make([]Right, len(entries), allocator)
	if err != nil {return {}, false}
	previous_op, previous_kind, previous_target := "", "", ""
	for entry, i in entries {
		r, is_object := entry.(json.Object)
		operation := wire.member(r, "operation")
		id := spec.resolve(operation)
		target, typed := r["target"].(json.Object)
		k, target_id := wire.member(target, "kind"), wire.member(target, "id")
		kind := kind_of(k)
		if !is_object || !typed || len(target) != 2 || spec.get(id).role != p.role ||
		   !spec.valid_target(id, kind) || !spec.identifier(target_id) ||
		   kind == .Account && target_id != p.subject ||
		   operation < previous_op ||
		   operation == previous_op && (k < previous_kind || k == previous_kind && target_id <= previous_target) {
			return {}, false
		}
		previous_op, previous_kind, previous_target = operation, k, target_id
		right := Right{op = id, target = {kind, target_id},
		               max_pages = positive(r, "maxPages", spec.MAX_PAGES),
		               max_items = positive(r, "maxItems", spec.MAX_PAGES * spec.MAX_PAGE_SIZE),
		               max_bytes = positive(r, "maxBytes", spec.MAX_BODY)}
		if right.max_pages == 0 || right.max_items == 0 || right.max_bytes == 0 ||
		   !spec.listing(id) && (right.max_items != 1 || right.max_pages != 1) {return {}, false}
		if id == .Attachments_Download {
			sink, has_sink := r["sink"].(json.Object)
			right.sink = wire.member(sink, "path")
			d, has_d := identity(sink, "device")
			n, has_n := identity(sink, "inode")
			if len(r) != 6 || !has_sink || len(sink) != 3 || !has_d || !has_n || !safe_path(right.sink) {
				return {}, false
			}
			right.sink_device, right.sink_inode = d, n
		} else if len(r) != 5 {return {}, false}
		rights[i] = right
	}
	canonical, encoded := json.unparse(decoded, {sort_maps_by_key = true}, allocator)
	if encoded != nil || !spec.text(canonical, secret.MAX_BYTES) {return {}, false}
	p.rights, p.canonical = rights, canonical
	return p, true
}

right_for :: proc(policy: ^Policy, op: spec.ID, target: spec.Target) -> (Right, bool) {
	if policy == nil || spec.get(op).role != policy.role {return {}, false}
	for right in policy.rights {if right.op == op && right.target == target {return right, true}}
	return {}, false
}

Binding :: struct {
	policy: Policy,
	auth: auth.Policy_Binding,
	expires: i64,
}

binding_from :: proc(account, host: string, seen: auth.Summary, owner: Root_Identity,
                     allocator: mem.Allocator) -> (Binding, bool) {
	p, ok := decode_policy(seen.policy, owner, allocator)
	if !ok || p.canonical != seen.policy || p.account != account ||
	   host != "" && p.host != host || p.subject != seen.subject || p.scope != seen.scopes ||
	   seen.login == {} || seen.generation == 0 {return {}, false}
	return {p, {p.subject, p.canonical, seen.login, seen.generation}, seen.expires_at}, true
}
