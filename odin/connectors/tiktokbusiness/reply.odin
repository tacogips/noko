package tiktokbusiness

import "core:mem"
import "core:strconv"
import "core:strings"
import spec "spec"
import fx "../soceffects"
import sec "../secret"

@(private)
envelope :: proc(reply: ^fx.Response, a: mem.Allocator) -> (fx.JSON_Node, fx.JSON_Node, string, bool) {
	root, parsed := fx.decode_json(string(reply.body), fx.json_bounds(spec.BODY_LIMIT), a)
	if parsed != .Valid || root.kind != .Object {return {}, {}, "", false}
	code, has_code := fx.json_member(root, "code")
	if !has_code || code.kind != .Number {return {}, {}, "", false}
	data, _ := fx.json_member(root, "data")
	request_id, has_id := fx.json_member(root, "request_id")
	if has_id && (request_id.kind != .String || len(request_id.text) > fx.MAX_ID) {return {}, {}, "", false}
	return code, data, request_id.text, true
}

@(private)
page_shape :: proc(data: fx.JSON_Node, p: spec.Pagination, length: int) -> bool {
	info, ok := fx.json_member(data, "page_info")
	if !ok || info.kind != .Object || length > int(p.size) {return false}
	page, has_page := count(info, "page")
	size, has_size := count(info, "page_size")
	if !has_page || !has_size || page != u64(p.page) || size != u64(p.size) {return false}
	pages, has_pages := count(info, "total_page")
	total, has_total := count(info, "total_number")
	if pages > spec.PAGE_LIMIT || (!has_pages && member_present(info, "total_page")) ||
	   (!has_total && member_present(info, "total_number")) {return false}
	if has_total {
		expected := total/size
		if total%size != 0 {expected += 1}
		if expected > spec.PAGE_LIMIT ||
		   (has_pages && pages != expected && !(total == 0 && pages == 1)) {return false}
		if total == 0 {return page == 1 && length == 0}
		offset := (page-1)*size
		return offset < total && u64(length) == min(size, total-offset)
	}
	if !has_pages {return true}
	if pages == 0 {return page == 1 && length == 0}
	return page <= pages && (page == pages || u64(length) == size)
}

@(private)
count :: proc(node: fx.JSON_Node, key: string) -> (u64, bool) {
	value, ok := fx.json_member(node, key)
	if !ok || value.kind != .Number {return 0, false}
	return unsigned(value.text)
}

@(private)
member_present :: proc(node: fx.JSON_Node, key: string) -> bool {
	_, present := fx.json_member(node, key)
	return present
}

@(private)
quoted :: proc(b: ^Buffer, s: string) {
	add(b, "\"")
	hex := "0123456789abcdef"
	for i in 0..<len(s) {
		c := s[i]
		switch c {
		case '"': add(b, "\\\"")
		case '\\': add(b, "\\\\")
		case:
			if c < 0x20 {
				escaped := [6]u8{'\\','u','0','0',hex[c>>4],hex[c&15]}
				add(b, string(escaped[:]))
			} else {add(b, s[i:i+1])}
		}
	}
	add(b, "\"")
}

@(private)
Redaction :: struct {raw, encoded, form, lower: string}

@(private)
redact_pattern :: proc(value: sec.Secret, encoded, form, lower: []u8) -> (Redaction, bool) {
	raw := sec.expose(value)
	if raw == "" {return {}, true}
	b := Buffer{data = encoded}
	encode(&b, raw)
	if b.failed {return {}, false}
	copy(form, encoded[:b.n])
	copy(lower, encoded[:b.n])
	// Historical form encoding also escapes '~' and preserves '*'.
	f := Buffer{data = form}
	for i in 0..<len(raw) {
		switch raw[i] {
		case '*': add(&f, "*")
		case '~': add(&f, "%7E")
		case: encode(&f, raw[i:i+1])
		}
	}
	if f.failed {return {}, false}
	for i := 0; i < b.n; i += 1 {
		if lower[i] == '%' {
			for j in i+1..=i+2 {
				if lower[j] >= 'A' && lower[j] <= 'F' {lower[j] += 'a'-'A'}
			}
			i += 2
		}
	}
	return {raw, contents(&b), contents(&f), string(lower[:b.n])}, true
}

@(private)
sensitive :: proc(value: string, secrets: []Redaction) -> bool {
	for key in secrets {
		if key.raw != "" && (strings.contains(value, key.raw) || strings.contains(value, key.encoded) ||
		   strings.contains(value, key.form) || strings.contains(value, key.lower)) {return true}
	}
	return false
}

@(private)
serialize :: proc(b: ^Buffer, node: fx.JSON_Node, secrets: []Redaction) {
	if b.failed {return}
	switch node.kind {
	case .Null: add(b, "null")
	case .Bool: add(b, "true" if node.flag else "false")
	case .Number: add(b, node.text)
	case .String: quoted(b, "[REDACTED]" if sensitive(node.text, secrets) else node.text)
	case .Array, .Object:
		object := node.kind == .Object
		add(b, "{" if object else "[")
		for item, i in node.items {
			if i > 0 {add(b, ",")}
			if object {
				key := node.keys[i]
				if sensitive(key, secrets) {b.failed = true; return}
				quoted(b, key)
				add(b, ":")
			}
			serialize(b, item, secrets)
		}
		add(b, "}" if object else "]")
	}
}

@(private)
project_read :: proc(id: spec.ID, advertiser: string, p: spec.Pagination, targets: []string,
                     response: ^fx.Response, redactions: []Redaction, out: []u8, a: mem.Allocator) -> (int, u64, bool) {
	code, data, request_id, valid := envelope(response, a)
	if !valid || code.text != "0" || data.kind != .Object {return 0, 0, false}
	list, found := fx.json_member(data, "list")
	if !found || list.kind != .Array {return 0, 0, false}
	if id >= .Campaigns_List && !page_shape(data, p, len(list.items)) {return 0, 0, false}
	b := Buffer{data = out}
	add(&b, "{\"data\":{\"list\":[")
	emitted: u64
	for item in list.items {
		if item.kind != .Object {return 0, 0, false}
		target := text_member(item, "advertiser_id")
		if id == .Advertisers_List || id == .Advertisers_Get {
			permit := target == advertiser && target != ""
			if id == .Advertisers_List {
				permit = false
				for allowed in targets {if target != "" && allowed == target {permit = true; break}}
			}
			if !permit {continue}
		} else if target != "" && target != advertiser {return 0, 0, false}
		if emitted != 0 {add(&b, ",")}
		serialize(&b, item, redactions)
		emitted += 1
	}
	if id == .Advertisers_Get && emitted != 1 {return 0, 0, false}
	add(&b, "]")
	if id >= .Campaigns_List {
		for key, i in data.keys {
			if key == "list" {continue}
			if sensitive(key, redactions) {return 0, 0, false}
			add(&b, ",")
			quoted(&b, key)
			add(&b, ":")
			serialize(&b, data.items[i], redactions)
		}
	}
	add(&b, "},\"request_id\":")
	quoted(&b, "[REDACTED]" if sensitive(request_id, redactions) else request_id)
	add(&b, "}\n")
	return b.n, emitted, !b.failed
}

@(private)
match_update :: proc(user: rawptr, phase: u32, recipe: fx.Phase, wire: ^fx.Wire,
                      reply: ^fx.Response, a: mem.Allocator) -> fx.Receipt {
	_ = recipe
	call := (^Call)(user)
	if phase != 1 || wire == nil || reply == nil || call == nil {return {}}
	code, data, request_id, valid := envelope(reply, a)
	if !valid {return {}}
	evidence := hash_bytes(reply.body)
	if sensitive(request_id, call.redactions[:]) || !sec.visible(request_id) {request_id = ""}
	if code.text != "0" {
		if n, ok := strconv.parse_i64(code.text, 10); ok && n != 0 && data.kind == .Null {
			return {category = .Rejected, correlation = request_id, evidence = evidence}
		}
		return {}
	}
	if reply.status < 200 || reply.status >= 300 || data.kind != .Object {return {}}
	update := update_value(call.command.operands)
	for key in ([]string{"partial_success", "is_partial_success", "partial"}) {
		if flag, present := fx.json_member(data, key); present && (flag.kind != .Bool || flag.flag) {return {}}
	}
	for key in ([]string{"failed", "failed_count", "failure_count", "error_count"}) {
		if member_present(data, key) {
			n, ok := count(data, key)
			if !ok || n != 0 {return {}}
		}
	}
	for key in ([]string{"failed_ids", "errors", "failures", "partial_errors"}) {
		if failed, present := fx.json_member(data, key); present &&
		   (failed.kind != .Array || len(failed.items) != 0) {return {}}
	}
	matched := false
	for key in ([]string{"updated", "updated_count", "success_count", "total_count"}) {
		if member_present(data, key) {
			n, ok := count(data, key)
			if !ok || n != 1 {return {}}
			if key != "total_count" {matched = true}
		}
	}
	id_key := spec.get(call.command.id).id_key
	for key in data.keys {
		if key == id_key {continue}
		switch key {
		case "updated", "updated_count", "success_count", "total_count", "success_ids", "updated_ids",
		     "failed", "failed_count", "failure_count", "error_count", "failed_ids", "errors", "failures",
		     "partial_errors", "partial_success", "is_partial_success", "partial", "advertiser_id", "operation_status":
		case: return {}
		}
	}
	for key in ([]string{id_key, "updated_ids", "success_ids"}) {
		if ids, present := fx.json_member(data, key); present {
			if ids.kind != .Array || len(ids.items) != 1 || ids.items[0].kind != .String ||
			   ids.items[0].text != update.resource {return {}}
			matched = true
		}
	}
	for key in ([]string{"advertiser_id", "operation_status"}) {
		if field, present := fx.json_member(data, key); present {
			expected := update.advertiser if key == "advertiser_id" else update.status
			if field.kind != .String || field.text != expected {return {}}
		}
	}
	if !matched {return {}}
	return {category = .Complete, correlation = request_id, evidence = evidence, acknowledged = 1}
}
