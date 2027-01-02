package flowplan

import "core:crypto/sha2"
import "core:slice"
import "core:strings"
import x "../connectors/x/spec"
import youtube "../connectors/youtube/spec"
import thread "../connectors/thread/spec"
import instagram "../connectors/instagram/spec"
import tiktokbusiness "../connectors/tiktokbusiness/spec"
import googlemarketing "../connectors/googlemarketing/spec"
import googleanalytics "../connectors/googleanalytics/spec"
import metamarketing "../connectors/metamarketing/spec"

@(private)
Social_Record :: union {
	X_Record,
	YouTube_Record,
	Thread_Record,
	Instagram_Record,
	TikTok_Business_Record,
	Google_Marketing_Record,
	Google_Analytics_Record,
	Meta_Marketing_Record,
}

@(private)
X_Record :: struct {view: X_View}

@(private)
YouTube_Record :: struct {view: YouTube_View}

@(private)
Thread_Record :: struct {view: Thread_View}

@(private)
Instagram_Record :: struct {view: Instagram_View}

@(private)
TikTok_Business_Record :: struct {view: TikTok_Business_View}

@(private)
Google_Marketing_Record :: struct {view: Google_Marketing_View}

@(private)
Google_Analytics_Record :: struct {view: Google_Analytics_View}

@(private)
Meta_Marketing_Record :: struct {view: Meta_Marketing_View}


native_social_operation :: proc(op: Native_Op) -> bool {
	return op >= .X && op <= .Meta_Marketing
}

native_social_name :: proc(op: Native_Op) -> string {
	#partial switch op {
	case .X: return "x"
	case .YouTube: return "youtube"
	case .Thread: return "thread"
	case .Instagram: return "instagram"
	case .TikTok_Business: return "tiktok-business"
	case .Google_Marketing: return "google-marketing"
	case .Google_Analytics: return "google-analytics"
	case .Meta_Marketing: return "meta-marketing"
	}
	return ""
}

// Identifies the closed family independently of whether its operation exists.
native_social_family :: proc(qualified: string) -> Native_Op {
	name, separator, _ := strings.partition(qualified, ".")
	if separator == "" {return .Invalid}
	for op in Native_Op {
		if native_social_operation(op) && native_social_name(op) == name {return op}
	}
	return .Invalid
}

native_social_lookup :: proc(qualified: string) -> Social_Row {
	_, _, name := strings.partition(qualified, ".")
	return native_social_local_lookup(native_social_family(qualified), name)
}

native_social_local_lookup :: proc(op: Native_Op, name: string) -> Social_Row {
	row: Social_Row
	#partial switch op {
	case .X: row = x_workflow_lookup(name)
	case .YouTube: row = youtube_workflow_lookup(name)
	case .Thread: row = thread_workflow_lookup(name)
	case .Instagram: row = instagram_workflow_lookup(name)
	case .TikTok_Business: row = tiktokbusiness_workflow_lookup(name)
	case .Google_Marketing: row = googlemarketing_workflow_lookup(name)
	case .Google_Analytics: row = googleanalytics_workflow_lookup(name)
	case .Meta_Marketing: row = metamarketing_workflow_lookup(name)
	}
	if row.id == 0 || name == "" || row.name != name || row != native_social_row(op, row.id) {return {}}
	return row
}

native_social_row :: proc(op: Native_Op, id: u16) -> Social_Row {
	if id == 0 {return {}}
	row: Social_Row
	#partial switch op {
	case .X: row = x_workflow_row(x.ID(id))
	case .YouTube: row = youtube_workflow_row(youtube.ID(id))
	case .Thread: row = thread_workflow_row(thread.ID(id))
	case .Instagram: row = instagram_workflow_row(instagram.ID(id))
	case .TikTok_Business: row = tiktokbusiness_workflow_row(tiktokbusiness.ID(id))
	case .Google_Marketing: row = googlemarketing_workflow_row(googlemarketing.ID(id))
	case .Google_Analytics: row = googleanalytics_workflow_row(googleanalytics.ID(id))
	case .Meta_Marketing: row = metamarketing_workflow_row(metamarketing.ID(id))
	}
	return row if row.id == id && row.name != "" else {}
}

native_social_identity :: proc(view: Native_View) -> (op: Native_Op, version: u8, id: u16, account: string) {
	#partial switch v in view {
	case X_View: return .X, v.version, u16(v.operation), v.account
	case YouTube_View: return .YouTube, v.version, u16(v.operation), v.account
	case Thread_View: return .Thread, v.version, u16(v.operation), v.account
	case Instagram_View: return .Instagram, v.version, u16(v.operation), v.account
	case TikTok_Business_View: return .TikTok_Business, v.version, u16(v.operation), v.account
	case Google_Marketing_View: return .Google_Marketing, v.version, u16(v.operation), v.account
	case Google_Analytics_View: return .Google_Analytics, v.version, u16(v.operation), v.account
	case Meta_Marketing_View: return .Meta_Marketing, v.version, u16(v.operation), v.account
	}
	return .Invalid, 0, 0, ""
}

native_social_matches :: proc(op: Native_Op, view: Native_View) -> bool {
	tag, version, id, account := native_social_identity(view)
	if !native_social_operation(tag) || tag != op || version != SOCIAL_NATIVE_VERSION || !social_account_name(account) {
		return false
	}
	row := native_social_row(tag, id)
	return row.id != 0 && native_social_local_lookup(tag, row.name) == row
}

social_account_name :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > 64 {return false}
	for c, i in transmute([]u8)text {
		alnum := c >= 'a' && c <= 'z' || c >= '0' && c <= '9'
		if !alnum && (i == 0 || c != '-' && c != '_') {return false}
	}
	return true
}

@(private)
decode_social :: proc(op: Native_Op, row: Social_Row, account: string, literal: Social_Literal, x_backing: ^X_Backing) -> (Social_Record, bool) {
	#partial switch op {
	case .X:
		id := x.ID(row.id)
		value, choices, output, protected_input, memory, ok := x_workflow_decode(id, literal, x_backing)
		if ok {return X_Record{{version = SOCIAL_NATIVE_VERSION, operation = id, account = account, operands = value, choices = choices, output = output, protected_input = protected_input, memory = memory}}, true}
	case .YouTube:
		id := youtube.ID(row.id)
		value, ok := youtube_workflow_decode(id, literal)
		if ok {return YouTube_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	case .Thread:
		id := thread.ID(row.id)
		value, ok := thread_workflow_decode(id, literal)
		if ok {return Thread_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	case .Instagram:
		id := instagram.ID(row.id)
		value, ok := instagram_workflow_decode(id, literal)
		if ok {return Instagram_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	case .TikTok_Business:
		id := tiktokbusiness.ID(row.id)
		value, ok := tiktokbusiness_workflow_decode(id, literal)
		if ok {return TikTok_Business_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	case .Google_Marketing:
		id := googlemarketing.ID(row.id)
		value, ok := googlemarketing_workflow_decode(id, literal)
		if ok {return Google_Marketing_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	case .Google_Analytics:
		id := googleanalytics.ID(row.id)
		value, ok := googleanalytics_workflow_decode(id, literal)
		if ok {return Google_Analytics_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	case .Meta_Marketing:
		id := metamarketing.ID(row.id)
		value, ok := metamarketing_workflow_decode(id, literal)
		if ok {return Meta_Marketing_Record{{SOCIAL_NATIVE_VERSION, id, account, value}}, true}
	}
	return nil, false
}

@(private)
schema_social :: proc(s: ^Schema, obj: u32) -> bool {
	names := []string{"op", "version", "account", "operands"}
	f: Fields
	if !fields(s, obj, names, len(names), &f) {return false}
	if !s.commands {return reject(s, obj, .Unsupported)}
	if !positive(s, f.values[1], SOCIAL_NATIVE_VERSION) {return false}
	account := f.values[2]
	if s.tape[account].kind != .Text {return reject(s, account, .Wrong_Type)}
	if !social_account_name(decoded(s, account)) {return reject(s, account, .Invalid_Text)}
	value := f.values[3]
	if s.tape[value].kind != .Object {return reject(s, value, .Wrong_Type)}
	if !social_unique_keys(s, value) {return false}
	name := decoded(s, f.values[0])
	row := native_social_lookup(name)
	x_scratch: X_Backing
	_, valid := decode_social(native_social_family(name), row, decoded(s, account), {s.tape, s.pool, s.source, value}, &x_scratch)
	if !valid {return reject(s, value, .Invalid_Value)}
	if s.social_count == len(s.social_objects) {return reject(s, obj, .Count_Limit)}
	s.social_objects[s.social_count] = obj
	s.social_count += 1
	return true
}

@(private)
Social_Key :: struct {
	text: string,
	parent, token: u32,
}

// The checked tape bounds tokens and depth. Sort once by object and
// decoded key to find duplicates regardless of source order or escaping.
@(private)
social_unique_keys :: proc(s: ^Schema, value: u32) -> bool {
	end := s.tape[value].next
	capacity := 0
	for token in s.tape[value:end] {
		if token.kind == .Key {capacity += 1}
	}
	if capacity < 2 {return true}
	if s.allocator.procedure == nil {
		s.allocation_failed = true
		return false
	}
	keys, err := make([]Social_Key, capacity, s.allocator)
	if err != nil {
		s.allocation_failed = true
		return false
	}
	defer delete(keys, s.allocator)
	parents: [64]u32
	depth := 0
	count := 0
	for i := value; i < end; i += 1 {
		for depth > 0 && i == s.tape[parents[depth-1]].next {depth -= 1}
		#partial switch s.tape[i].kind {
		case .Object, .Array:
			if depth == len(parents) {return reject(s, i, .Count_Limit)}
			parents[depth] = i
			depth += 1
		case .Key:
			keys[count] = {decoded(s, i), parents[depth-1], i}
			count += 1
		}
	}
	slice.sort_by(keys, proc(a, b: Social_Key) -> bool {
		if a.parent != b.parent {return a.parent < b.parent}
		if a.text != b.text {return a.text < b.text}
		return a.token < b.token
	})
	for i in 1..<len(keys) {
		if keys[i].parent == keys[i-1].parent && keys[i].text == keys[i-1].text {
			return reject(s, keys[i].token, .Duplicate_Key, keys[i-1].token)
		}
	}
	return true
}

@(private)
lower_native_social :: proc(p: ^Preparation, b: ^Backing, index: int, obj: u32, op: Native_Op) -> Diagnostic {
	s := &p.schema
	if b.social != nil {return {code = .Unsupported, phase = .Graph, at = locate(s, s.tape[obj].start)}}
	name := decoded(s, lookup_member(s, obj, "op"))
	account := token_span(s.tape[lookup_member(s, obj, "account")])
	value := lookup_member(s, obj, "operands")
	row := native_social_lookup(name)
	record, ok := decode_social(op, row, material(p.pool, account), {s.tape, p.pool, s.source, value}, &b.social_x)
	if !ok {return {code = .Invalid_Value, phase = .Resolution, at = locate(s, s.tape[value].start)}}
	b.social = record
	b.social_literal = {s.tape[value].start, s.tape[value].end - s.tape[value].start}
	if ptr, typed := &b.social.(X_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(YouTube_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(Thread_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(Instagram_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(TikTok_Business_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(Google_Marketing_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(Google_Analytics_Record); typed {b.natives[index] = {op, ptr}; return {}}
	if ptr, typed := &b.social.(Meta_Marketing_Record); typed {b.natives[index] = {op, ptr}; return {}}
	return {code = .Internal, phase = .Resolution, at = locate(s, s.tape[obj].start)}
}

@(private)
native_social_view :: proc(b: ^Backing, operands: ^Native_Operands) -> Native_View {
	#partial switch record in operands^ {
	case ^X_Record: if record != nil {return record.view}
	case ^YouTube_Record: if record != nil {return record.view}
	case ^Thread_Record: if record != nil {return record.view}
	case ^Instagram_Record: if record != nil {return record.view}
	case ^TikTok_Business_Record: if record != nil {return record.view}
	case ^Google_Marketing_Record: if record != nil {return record.view}
	case ^Google_Analytics_Record: if record != nil {return record.view}
	case ^Meta_Marketing_Record: if record != nil {return record.view}
	}
	return nil
}

// Includes the exact saved operand bytes, their order, and presence.
native_social_operands_digest :: proc(plan: ^Plan, index: Node_Index) -> ([32]u8, bool) {
	b := backing(plan)
	if b == nil || u32(index) >= b.graph.n_nodes || !native_social_operation(b.natives[index].op) ||
	   b.social_literal.size == 0 {return {}, false}
	value := material(b.source, b.social_literal)
	h: sha2.Context_256
	digest: [32]u8
	sha2.init_256(&h)
	sha2.update(&h, transmute([]u8)value)
	sha2.final(&h, digest[:])
	return digest, true
}
