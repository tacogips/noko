package resend_account

import "core:encoding/json"
import "core:strings"
import "core:mem"
import "../model"
import "../spec"
import "../../secret"

Owner :: struct {
	uid: u32,
	device, inode: u64,
}
Limits :: struct {
	bytes: int,
	items: int,
	pages: int,
	recipients: int,
	attachments: int,
	schedule: int,
}
Targets :: struct {
	domains: []string `json:",omitempty"`,
	domain_ids: []string `json:",omitempty"`,
	sent: []string `json:",omitempty"`,
	received: []string `json:",omitempty"`,
	attachments: []string `json:",omitempty"`,
	senders: []string `json:",omitempty"`,
	recipients: []string `json:",omitempty"`,
	endpoint, writer_account: string `json:",omitempty"`,
}
Policy :: struct {
	version: int,
	owner: Owner,
	family, account, subject, role, origin: string,
	credential_kind: string `json:"credentialKind"`,
	download_origin: string `json:"downloadOrigin"`,
	operations: []string,
	targets: Targets,
	limits: [spec.ID]Limits `json:"-"`,
}
Policy_Document :: struct {
	tree: model.Document,
	canonical: []byte,
}

@(private)
Wire_Policy :: struct {
	version: int,
	owner: Owner,
	family, account, subject, role, origin: string,
	credential_kind: string `json:"credentialKind"`,
	download_origin: string `json:"downloadOrigin"`,
	operations: []string,
	targets: Targets,
	limits: json.Object,
}

policy_close :: proc(doc: ^Policy_Document) {
	delete(doc.canonical)
	model.close(&doc.tree)
	doc^ = {}
}

// Decoded strings and arrays borrow doc storage until policy_close.
policy_open :: proc(doc: ^Policy_Document, input, account, subject: string, role: spec.Role,
                    owner: Owner) -> (Policy, bool) {
	parsed, valid := model.open(&doc.tree, input, secret.MAX_BYTES)
	root, object := parsed.(json.Object)
	if !valid || !object || !model.closed(root, {"version", "owner", "family", "account",
					"subject", "role", "origin", "credentialKind", "downloadOrigin", "operations", "targets", "limits"}) {
		return {}, false
	}
	version, vok := model.integer(root, "version")
	local, _ := root["owner"].(json.Object)
	uid, uid_ok := model.integer(local, "uid")
	dev, dev_ok := model.integer(local, "device")
	ino, ino_ok := model.integer(local, "inode")
	p := Policy{
		version = spec.VERSION, owner = owner, family = model.text(root, "family"),
		account = model.text(root, "account"), subject = model.text(root, "subject"),
		role = model.text(root, "role"), origin = model.text(root, "origin"),
		credential_kind = model.text(root, "credentialKind"), download_origin = model.text(root, "downloadOrigin"),
	}
	if !vok || version != spec.VERSION || len(local) != 3 || !uid_ok || !dev_ok || !ino_ok ||
				uid < 0 || dev < 0 || ino <= 0 || u64(uid) != u64(owner.uid) || u64(dev) != owner.device ||
				u64(ino) != owner.inode || p.family != spec.FAMILY || !spec.alias(p.account) || p.account != account ||
				!spec.identifier(p.subject) || strings.index_byte(p.subject, '*') >= 0 || subject != "" && p.subject != subject || p.origin != spec.ORIGIN {
		return {}, false
	}
	actual := spec.Role.Invalid
	for r in spec.Role {
		if r != .Invalid && p.role == spec.role_name(r) {actual = r; break}
	}
	if actual == .Invalid || role != .Invalid && role != actual ||
				p.credential_kind != ("webhook-secret" if actual == .Verifier else "api-key") {return {}, false}
	if origin, present := root["downloadOrigin"]; present {
		if _, string_value := origin.(json.String); !string_value {return {}, false}
	}
	arena := mem.arena_allocator(&doc.tree.arena)
	ops, good := string_array(root["operations"], spec.COUNT, spec.identifier, arena)
	bounds, limits_object := root["limits"].(json.Object)
	targets, targets_object := root["targets"].(json.Object)
	if !good || len(ops) == 0 || !limits_object || len(bounds) != len(ops) || !targets_object ||
				!decode_targets(&p.targets, targets, actual, arena) {return {}, false}
	p.operations = ops
	downloads := false
	for operation in ops {
		id := spec.resolve(operation)
		row := spec.get(id)
		limit_object, decoded := bounds[operation].(json.Object)
		if id == .Invalid || row.role != actual || !decoded ||
					!decode_limits(&p.limits[id], limit_object, row.kind) || id == .Emails_Send && p.limits[id].items != 1 || !required_targets(p.targets, id) {return {}, false}
		if row.kind == .Download {downloads = true}
	}
	if downloads {
		if !download_host(p.download_origin) || p.limits[.Sent_Download].bytes > 0 && p.limits[.Sent_Get].bytes == 0 ||
					p.limits[.Received_Download].bytes > 0 && p.limits[.Received_Get].bytes == 0 {return {}, false}
	} else if p.download_origin != "" {return {}, false}
	// Canonicalize with fixed key order, including the per-operation map.
	// json.marshal orders string keys lexically.
	wire := Wire_Policy{p.version, p.owner, p.family, p.account, p.subject, p.role, p.origin, p.credential_kind,
		p.download_origin, p.operations, p.targets, bounds}
	canonical, encoded := model.marshal(wire)
	if !encoded {return {}, false}
	doc.canonical = canonical
	if len(canonical) > secret.MAX_BYTES || strings.contains_any(string(canonical), "\r\n") {return {}, false}
	return p, true
}

@(private)
decode_limits :: proc(out: ^Limits, obj: json.Object, kind: spec.Kind) -> bool {
	if !model.closed(obj, {"bytes", "items", "pages", "recipients", "attachments", "schedule"}) {return false}
	bytes, have := model.integer(obj, "bytes")
	max_bytes := spec.MAX_JSON if kind == .Send || kind == .Update else spec.MAX_BODY
	if !have || bytes < 1 || bytes > i64(max_bytes) {return false}
	result := Limits{bytes = int(bytes)}
	for name, value in obj {
		if name == "bytes" {continue}
		n, integral := value.(json.Integer)
		if !integral || n <= 0 {return false}
		switch name {
		case "items":
			if kind != .List && kind != .Send || n > 100 {return false}
			result.items = int(n)
		case "pages":
			if kind != .List || n > spec.MAX_PAGES {return false}
			result.pages = int(n)
		case "recipients":
			if kind != .Send || n > 50 {return false}
			result.recipients = int(n)
		case "attachments":
			if kind != .Send || n > 100 {return false}
			result.attachments = int(n)
		case "schedule":
			if kind != .Send && kind != .Update || n > 30 * 86400 {return false}
			result.schedule = int(n)
		}
	}
	if kind == .List && (result.items == 0 || result.pages == 0) ||
				kind == .Send && (result.items == 0 || result.recipients == 0) ||
				kind == .Update && result.schedule == 0 {return false}
	out^ = result
	return true
}

@(private)
required_targets :: proc(t: Targets, id: spec.ID) -> bool {
	#partial switch id {
	case .Domains_List, .Domains_Get: return len(t.domain_ids) > 0 && len(t.domains) > 0
	case .Emails_List, .Emails_Get, .Emails_Update: return len(t.sent) > 0
	case .Receiving_List, .Receiving_Get: return len(t.received) > 0
	case .Sent_List, .Sent_Get, .Sent_Download: return len(t.sent) > 0 && len(t.attachments) > 0
	case .Received_List, .Received_Get, .Received_Download: return len(t.received) > 0 && len(t.attachments) > 0
	case .Emails_Send, .Emails_Batch: return len(t.senders) > 0 && len(t.domains) > 0 && len(t.recipients) > 0
	case .Verify: return t.endpoint != "" && t.writer_account != ""
	case: return false
	}
}

allows :: proc(p: ^Policy, id: spec.ID, target, attachment: string) -> bool {
	if id == .Invalid || p.limits[id].bytes == 0 {return false}
	if target != "" {
		ok := false
		#partial switch id {
		case .Domains_Get: ok = contains(p.targets.domain_ids, target)
		case .Emails_Get, .Emails_Update, .Sent_List, .Sent_Get, .Sent_Download: ok = contains(p.targets.sent, target)
		case .Receiving_Get, .Received_List, .Received_Get, .Received_Download: ok = contains(p.targets.received, target)
		}
		if !ok {return false}
	}
	return attachment == "" || contains(p.targets.attachments, attachment)
}

contains :: proc "contextless" (list: []string, item: string) -> bool {
	for value in list {
		if value == item {return true}
	}
	return false
}

download_host :: proc(origin: string) -> bool {
	if !strings.has_prefix(origin, "https://") {return false}
	host := origin[8:]
	return host != spec.HOST && dns_name(host)
}

dns_name :: proc(host: string) -> bool {
	if len(host) > 253 || strings.index_byte(host, '.') < 0 {return false}
	rest := host
	for {
		label, tail, more := spec.split_once(rest, '.')
		if label == "" || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {return false}
		for c in transmute([]u8)label {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {return false}
		}
		if !more {return label[0] >= 'a' && label[0] <= 'z'}
		rest = tail
	}
}

@(private)
decode_targets :: proc(out: ^Targets, obj: json.Object, role: spec.Role, allocator: mem.Allocator) -> bool {
	if !model.closed(obj, {"domains", "domain_ids", "sent", "received", "attachments", "senders", "recipients", "endpoint", "writer_account"}) {return false}
	targets: Targets
	for key, value in obj {
		if key == "endpoint" || key == "writer_account" {
			value, ok := value.(json.String)
			if !ok || value != "" && role != .Verifier {return false}
			if key == "endpoint" {
				if value != "" && !spec.identifier(value) {return false}
				targets.endpoint = value
			} else {
				if value != "" && !spec.alias(value) {return false}
				targets.writer_account = value
			}
			continue
		}
		check := spec.identifier
		if key == "domains" {check = dns_name}
		if key == "senders" || key == "recipients" {check = mailbox}
		// Canonical empty slices are encoded as [].
		values, ok := string_array(value, 256, check, allocator)
		if !ok || len(values) > 0 && (role == .Verifier ||
				role == .Reader && (key == "senders" || key == "recipients") ||
				role == .Writer && (key == "received" || key == "attachments" || key == "domain_ids")) {return false}
		switch key {
		case "domains": targets.domains = values
		case "domain_ids": targets.domain_ids = values
		case "sent": targets.sent = values
		case "received": targets.received = values
		case "attachments": targets.attachments = values
		case "senders": targets.senders = values
		case "recipients": targets.recipients = values
		}
	}
	out^ = targets
	return true
}

@(private)
string_array :: proc(value: json.Value, cap: int, check: proc(string) -> bool, allocator: mem.Allocator) -> ([]string, bool) {
	array, ok := value.(json.Array)
	if !ok || len(array) > cap {return nil, false}
	values, err := make([]string, len(array), allocator)
	if err != nil {return nil, false}
	previous := ""
	for element, i in array {
		entry, string_value := element.(json.String)
		if !string_value || strings.index_byte(entry, '*') >= 0 || !check(entry) ||
				i > 0 && entry <= previous {return nil, false}
		values[i], previous = entry, entry
	}
	return values, true
}

mailbox :: proc(s: string) -> bool {
	if !spec.visible(s, 254) {return false}
	local, domain, found := spec.split_once(s, '@')
	if !found || len(local) < 1 || len(local) > 64 || !dns_name(domain) ||
				local[0] == '.' || local[len(local)-1] == '.' || strings.contains(local, "..") {return false}
	for c in transmute([]u8)local {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
       strings.index_byte(".!#$%&'+-/=?^_`{|}~", c) >= 0) {return false}
	}
	return true
}
