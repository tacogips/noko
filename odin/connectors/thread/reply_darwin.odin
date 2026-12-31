package connector_thread

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import accounts "../socialauth"
import effects "../soceffects"
import secret "../secret"
import spec "spec"

@(private)
member_text :: proc(root: effects.JSON_Node, key: string) -> string {
	value, present := effects.json_member(root, key)
	if present && value.kind == .String {return value.text}
	return ""
}

@(private)
provider_id :: proc(node: effects.JSON_Node) -> string {
	if node.kind == .String && spec.identifier(node.text) {return node.text}
	if node.kind == .Number {
		if _, ok := spec.decimal(node.text, max(u64)); ok {return node.text}
	}
	return ""
}

@(private)
decode_object :: proc(response: ^effects.Response, a: mem.Allocator) -> (effects.JSON_Node, bool) {
	root, result := effects.decode_json(string(response.body), effects.json_bounds(spec.RESPONSE_BYTES), a)
	if result != .Valid || root.kind != .Object {return {}, false}
	if _, has_error := effects.json_member(root, "error"); has_error {return {}, false}
	return root, true
}

@(private)
match_receipt :: proc(user: rawptr, _: u32, _: effects.Phase, wire: ^effects.Wire,
                      response: ^effects.Response, allocator: mem.Allocator) -> effects.Receipt {
	w := (^Work)(user)
	root, valid := decode_object(response, allocator)
	if !valid || response.status != 200 && response.status != 201 {return {category = .Unknown}}
	result, _ := effects.json_member(root, "id")
	id := provider_id(result)
	correlation := wire.correlation
	#partial switch w.call.id {
	case .Create, .Publish, .Repost:
		if id == "" {return {category = .Unknown}}
		if w.call.id == .Create {
			correlation = id
			if status := member_text(root, "status"); status != "" && status != "FINISHED" && status != "PUBLISHED" {
				return {category = .Unknown}
			}
		}
	case .Delete, .Hide_Reply, .Unhide_Reply, .Approve_Reply, .Ignore_Reply:
		status, _ := effects.json_member(root, "success")
		if status.kind != .Bool || !status.flag || (id != "" && id != spec.target(w.call.id, w.call.operands)) {
			return {category = .Unknown}
		}
	case: return {category = .Unknown}
	}
	evidence: effects.Digest
	hash.hash_bytes_to_buffer(.SHA256, response.body, evidence[:])
	return {.Complete, correlation, evidence, 0}
}

@(private)
owner_match :: proc(user: rawptr, response: ^effects.Response, allocator: mem.Allocator) -> (effects.Page, bool) {
	w := (^Work)(user)
	root, ok := decode_object(response, allocator)
	if !ok {return {}, false}
	node, _ := effects.json_member(root, "id")
	id := provider_id(node)
	identity := accounts.binding_identity(&w.bindings[0])
	wanted := spec.target(w.read_id, w.read_view)
	if w.read_id == .Me {
		return {}, id == identity.subject && (wanted == "me" || wanted == id)
	}
	if wanted != id {return {}, false}
	owner, _ := effects.json_member(root, "owner")
	if owner.kind == .Object {owner, _ = effects.json_member(owner, "id")}
	if provider_id(owner) != identity.subject {return {}, false}
	if w.read_id == .Container_Status {
		return {}, member_text(root, "status") == "FINISHED"
	}
	#partial switch w.call.id {
	case .Hide_Reply, .Unhide_Reply:
		reply, _ := effects.json_member(root, "is_reply")
		hidden, _ := effects.json_member(root, "hide_status")
		if reply.kind != .Bool || !reply.flag || hidden.kind != .String {return {}, false}
		return {}, hidden.text == ("NOT_HIDDEN" if w.call.id == .Hide_Reply else "HIDDEN")
	case .Approve_Reply, .Ignore_Reply:
		reply, _ := effects.json_member(root, "is_reply")
		return {}, reply.kind == .Bool && reply.flag && member_text(root, "reply_approval_status") == "PENDING"
	}
	return {}, true
}

@(private)
reader_page :: proc(user: rawptr, _: string, _: mem.Allocator) -> (effects.Wire, bool) {
	w := (^Work)(user)
	return w.reader_wire, true
}

@(private)
check_owner :: proc(w: ^Work, allocator: mem.Allocator) -> bool {
	if w.count < 2 {return false}
	id, target := spec.reader_need(w.call.id, w.call.operands)
	view: spec.Operands
	#partial switch id {
	case .Me: view.values[.User_Id], view.values[.Fields] = target, "id"
	case .Post:
		view.values[.Media_Id], view.values[.Fields] = target, "id,owner,is_reply,hide_status,reply_approval_status"
	case .Container_Status:
		view.values[.Container_Id], view.values[.Fields] = target, "id,status"
	case: return false
	}
	lease, status := accounts.lease(w.host.accounts, &w.bindings[1])
	defer accounts.lease_destroy(&lease)
	if status != .Ok {return false}
	wire, built := build_wire(id, view, accounts.lease_secret(&lease), allocator)
	if id == .Container_Status {wire, built = container_wire(w, &lease, allocator)}
	if !built {return false}
	w.reader_wire, w.read_id, w.read_view = wire, id, view
	defer w.reader_wire = {}
	result, _ := effects.read_pages(&w.ctx, w.access, "", {1, spec.RESPONSE_BYTES, 1, spec.CURSOR_BYTES},
		reader_page, owner_match, allocator)
	return result.category == .Complete
}

@(private)
primary_page :: proc(user: rawptr, _: string, _: mem.Allocator) -> (effects.Wire, bool) {
	return (^Work)(user).primary_wire, true
}

@(private)
render_selected :: proc(b: ^Buffer, node: effects.JSON_Node, selection: string, token: string, top: bool) {
	switch node.kind {
	case .Null: put(b, "null")
	case .Bool: put(b, "true" if node.flag else "false")
	case .Number: put(b, node.text)
	case .String:
		value := node.text
		if token != "" && strings.contains(value, token) {value = "[REDACTED]"}
		quoted(b, value)
	case .Array:
		put_byte(b, '[')
		for item, i in node.items {
			if i > 0 {put_byte(b, ',')}
			render_selected(b, item, "", token, false)
		}
		put_byte(b, ']')
	case .Object:
		put_byte(b, '{')
		first := true
		for name, i in node.keys {
			if (top && selection != "" && !spec.contains(selection, name)) ||
				spec.contains("access_token,refresh_token,input_token,client_secret,app_secret,error_message,next,previous", name) ||
				(token != "" && strings.contains(name, token)) {continue}
			if !first {put_byte(b, ',')}
			first = false
			quoted(b, name)
			put_byte(b, ':')
			render_selected(b, node.items[i], "", token, false)
		}
		put_byte(b, '}')
	}
}

@(private)
selected_field :: proc(fields, name: string) -> bool {
	rest := fields
	for rest != "" {
		field, tail, _ := spec.split_once(rest, ",")
		if strings.trim_space(field) == name {return true}
		rest = tail
	}
	return false
}

@(private)
project_entry :: proc(b: ^Buffer, node: effects.JSON_Node, fields, token: string) -> bool {
	if node.kind != .Object {return false}
	if fields == "" {
		render_selected(b, node, "", token, false)
		return !b.failed
	}
	put_byte(b, '{')
	first := true
	for name, i in node.keys {
		if !selected_field(fields, name) || name == "error_message" {continue}
		if !first {put_byte(b, ',')}
		first = false
		quoted(b, name)
		put_byte(b, ':')
		render_selected(b, node.items[i], "", token, false)
	}
	put_byte(b, '}')
	return !b.failed
}

@(private)
cursor_valid :: proc(value: string) -> bool {
	if len(value) == 0 || len(value) > spec.CURSOR_BYTES {return false}
	for c in transmute([]u8)value {
		if c < 33 || c > 126 {return false}
	}
	return true
}

@(private)
read_projection :: proc(user: rawptr, response: ^effects.Response, allocator: mem.Allocator) -> (effects.Page, bool) {
	w := (^Work)(user)
	root, valid := decode_object(response, allocator)
	if !valid {return {}, false}
	row := spec.row(w.call.id)
	values := w.call.operands.values
	fields := values[.Fields]
	if fields == "" && w.call.id != .Insights && w.call.id != .User_Insights {
		fields = spec.default_fields(row.fields)
	}
	if row.fields == .Profile && fields == "" {fields = spec.USER_FIELDS}
	if w.call.id == .Oembed {fields = "version,type,provider_name,provider_url,author_name,author_url,width,height,html,thumbnail_url,thumbnail_width,thumbnail_height"}
	if (w.call.id == .Insights || w.call.id == .User_Insights) && fields == "" {
		fields = "name,period,values,title,description,id,total_value"
	}
	token := secret.expose(w.credential)
	b := Buffer{data = w.output}
	items := u64(1)
	if row.mode == .Collection {
		data, present := effects.json_member(root, "data")
		limit := u64(100)
		if values[.Limit] != "" {limit, _ = spec.decimal(values[.Limit], 100)}
		if !present || data.kind != .Array || u64(len(data.items)) > limit {return {}, false}
		items = u64(len(data.items))
		put(&b, `{"data":[`)
		for item, i in data.items {
			if i != 0 {put_byte(&b, ',')}
			if !project_entry(&b, item, fields, token) {return {}, false}
		}
		put_byte(&b, ']')
		if paging, exists := effects.json_member(root, "paging"); exists {
			if paging.kind != .Object {return {}, false}
			if cursors, cursor_block := effects.json_member(paging, "cursors"); cursor_block {
				if cursors.kind != .Object {return {}, false}
				put(&b, `,"paging":{"cursors":{`)
				first := true
				for name in ([?]string{"before", "after"}) {
					if cursor, cursor_present := effects.json_member(cursors, name); cursor_present {
						if cursor.kind != .String || !cursor_valid(cursor.text) ||
						   (token != "" && strings.contains(cursor.text, token)) ||
						   (name == "after" && cursor.text == values[.After]) ||
						   (name == "before" && cursor.text == values[.Before]) {return {}, false}
						if !first {put_byte(&b, ',')}
						first = false
						quoted(&b, name)
						put_byte(&b, ':')
						quoted(&b, cursor.text)
					}
				}
				put(&b, "}}")
			} else if _, next := effects.json_member(paging, "next"); next {return {}, false}
		}
		put_byte(&b, '}')
	} else if !project_entry(&b, root, fields, token) {return {}, false}
	put_byte(&b, '\n')
	if b.failed {return {}, false}
	w.written = b.used
	return {items = items}, true
}

@(private)
read_result :: proc(w: ^Work, out: []u8, allocator: mem.Allocator) -> (int, effects.Outcome) {
	lease: accounts.Lease
	defer accounts.lease_destroy(&lease)
	if w.call.id != .Oembed {
		got, status := accounts.lease(w.host.accounts, &w.bindings[0])
		if status != .Ok {return 0, {category = .Denied}}
		lease = got
	}
	w.credential = accounts.lease_secret(&lease)
	wire, built := build_wire(w.call.id, w.call.operands, w.credential, allocator)
	if !built {return 0, {category = .Invalid}}
	w.primary_wire, w.output = wire, out
	cursor := w.call.operands.values[.After]
	if cursor == "" {cursor = w.call.operands.values[.Before]}
	result, _ := effects.read_pages(&w.ctx, w.access, cursor, {1, spec.RESPONSE_BYTES, 100, spec.CURSOR_BYTES},
		primary_page, read_projection, allocator)
	if result.category != .Complete {return 0, result}
	result.written = w.written
	return w.written, result
}

@(private)
container_wire :: proc(w: ^Work, lease: ^accounts.Lease, allocator: mem.Allocator) -> (effects.Wire, bool) {
	v: spec.Operands
	v.values[.Container_Id] = w.call.operands.values[.Creation_Id]
	v.values[.Fields] = "id,status"
	wire, built := build_wire(.Container_Status, v, accounts.lease_secret(lease), allocator)
	if !built {return {}, false}
	raw, err := make([]u8, len(wire.target) + len("%2Cowner"), allocator)
	if err != nil {return {}, false}
	n := copy(raw, wire.target)
	copy(raw[n:], "%2Cowner")
	wire.target = string(raw)
	return wire, true
}

@(private)
recover_status :: proc(w: ^Work, id: effects.Intent_ID, out: []u8, allocator: mem.Allocator) -> (int, effects.Outcome) {
	staged: [2048]u8
	n, result := effects.status(&w.ctx, w.access, id, staged[:], allocator)
	if result.correlation_len != 0 && w.call.id != .Create &&
		string(result.correlation[:result.correlation_len]) != spec.target(w.call.id, w.call.operands) {
		return 0, {category = .Denied}
	}
	if w.call.id == .Publish && result.correlation_len != 0 &&
		(result.category == .Pending || result.category == .Unknown) {
		lease, status := accounts.lease(w.host.accounts, &w.bindings[1])
		defer accounts.lease_destroy(&lease)
		if status == .Ok {
			wire, built := container_wire(w, &lease, allocator)
			if built {
				w.reader_wire = wire
				n, result = effects.reconcile(&w.ctx, w.access, id, &wire, reconcile_publish, staged[:], allocator)
			}
		}
	}
	if n > len(out) {return 0, result}
	return copy(out, staged[:n]), result
}

@(private)
reconcile_publish :: proc(user: rawptr, original: ^effects.Outcome, response: ^effects.Response,
                           allocator: mem.Allocator) -> (effects.Verified_Verdict, effects.Receipt) {
	w := (^Work)(user)
	root, valid := decode_object(response, allocator)
	want := w.call.operands.values[.Creation_Id]
	id, _ := effects.json_member(root, "id")
	owner, _ := effects.json_member(root, "owner")
	if owner.kind == .Object {owner, _ = effects.json_member(owner, "id")}
	if !valid || original.correlation_len == 0 || string(original.correlation[:original.correlation_len]) != want ||
		provider_id(id) != want || provider_id(owner) != accounts.binding_identity(&w.bindings[0]).subject {
		return .Invalid, {}
	}
	if member_text(root, "status") != "PUBLISHED" {return .Pending, {}}
	evidence: effects.Digest
	hash.hash_bytes_to_buffer(.SHA256, response.body, evidence[:])
	return .Effect, {.Complete, want, evidence, 0}
}
