#+build darwin
package main

// Local operator entry of the private workflow records.
//
//   noko service records (create|open) ROOT PRINCIPAL CLIENT+
//   CLIENT = --client WORKFLOW --allow OPS [--share SCOPE]*
//
// See docs/migration/noko-records-cli.md. The trusted operator owns argv and
// both pipes. Argv alone binds the root, the principal, every workflow, its
// grants and its shared scopes. Authored data only travels inside version 1
// frames on stdin and stdout, a four byte big endian length and one UTF-8 JSON
// object. The first frame registers, which starts exactly one owner child and
// opens one client per binding. Later frames run one of the six builtin nodes
// through recordworkflow.execute or one bounded query through client.call.
//
// The session core takes its frame transport and its backend as values, so the
// parse, route and reply boundaries run in tests against counted fakes. The
// real transport and backend sit at the bottom of this file.

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:mem"
import "core:reflect"
import "core:sys/posix"
import "core:unicode/utf8"
import records "../../records"
import client "../../records/client"
import recordworkflow "../../records/client/workflow"
import owner "../../records/owner"
import flowrun "../../flowrun"

RC_MAX_REQUEST :: 2_100_000
RC_MAX_REPLY :: 4_100_000
RC_FRAME_MS :: 10_000
RC_MAX_CALLS :: 4096
RC_MAX_PATTERN :: 1024
RC_MAX_SLOTS :: owner.MAX_CHANNELS
RC_F_GETFL :: 3
RC_F_SETFL :: 4
RC_O_NONBLOCK :: 4

// True for exactly the public pair. Every tail of it belongs to this entry.
records_cli_route :: proc(args: []string) -> bool {
	return len(args) >= 3 && args[1] == "service" && args[2] == "records"
}

// ---- argv ----

Rc_Launch :: struct {
	create:    bool,
	root:      string, // borrows argv
	principal: string, // borrows argv
	bindings:  []client.Binding,
	shared:    []string, // backing store of every binding.shared
}

rc_destroy_launch :: proc(l: ^Rc_Launch, allocator := context.allocator) {
	delete(l.bindings, allocator)
	delete(l.shared, allocator)
	l^ = {}
}

// Operands are nonempty, valid UTF-8 and never look like an option.
rc_value_ok :: proc(s: string) -> bool {
	return len(s) > 0 && s[0] != '-' && utf8.valid_string(s)
}

rc_perm_of :: proc(word: string) -> (p: client.Permission, ok: bool) {
	switch word {
	case "get":
		return .Get, true
	case "list":
		return .List, true
	case "query":
		return .Query, true
	case "set":
		return .Set, true
	case "delete":
		return .Delete, true
	case "page":
		return .Page, true
	}
	return .Get, false
}

// One or more distinct comma separated words, no empty word.
rc_parse_ops :: proc(ops: string) -> (set: client.Permissions, ok: bool) {
	start := 0
	for i := 0; i <= len(ops); i += 1 {
		if i < len(ops) && ops[i] != ',' {
			continue
		}
		p, known := rc_perm_of(ops[start:i])
		if !known || p in set {
			return {}, false
		}
		set += {p}
		start = i + 1
	}
	return set, len(ops) > 0
}

// tail is everything after `service records`. Nothing is allocated unless the
// whole vector is valid.
rc_parse_args :: proc(tail: []string, allocator := context.allocator) -> (l: Rc_Launch, ok: bool) {
	if len(tail) < 7 {
		return {}, false
	}
	switch tail[0] {
	case "create":
		l.create = true
	case "open":
	case:
		return {}, false
	}
	if !rc_value_ok(tail[1]) || !ro_plain_root(tail[1]) || !rc_value_ok(tail[2]) || len(tail[2]) > owner.MAX_PRINCIPAL {
		return {}, false
	}
	l.root, l.principal = tail[1], tail[2]
	b: [RC_MAX_SLOTS]client.Binding
	first: [RC_MAX_SLOTS]int
	count: [RC_MAX_SLOTS]int
	pool: [RC_MAX_SLOTS * client.MAX_SHARED]string
	n, total := 0, 0
	i := 3
	for i < len(tail) {
		if n == RC_MAX_SLOTS || i + 3 >= len(tail) || tail[i] != "--client" || tail[i + 2] != "--allow" {
			return {}, false
		}
		wf := tail[i + 1]
		if !rc_value_ok(wf) || !ro_scope_ok(wf) {
			return {}, false
		}
		perms, pok := rc_parse_ops(tail[i + 3])
		if !pok {
			return {}, false
		}
		i += 4
		start := total
		for i < len(tail) && tail[i] == "--share" {
			if i + 1 >= len(tail) {
				return {}, false
			}
			s := tail[i + 1]
			if !rc_value_ok(s) || !ro_scope_ok(s) || s == wf || total - start == client.MAX_SHARED {
				return {}, false
			}
			for seen in pool[start:total] {
				if seen == s {
					return {}, false
				}
			}
			pool[total] = s
			total += 1
			i += 2
		}
		b[n] = client.Binding {
			workflow = wf,
			allowed  = perms,
		}
		first[n], count[n] = start, total - start
		n += 1
	}
	if n == 0 {
		return {}, false
	}
	shared, serr := make([]string, total, allocator)
	bindings, berr := make([]client.Binding, n, allocator)
	if serr != nil || berr != nil {
		delete(shared, allocator)
		delete(bindings, allocator)
		return {}, false
	}
	copy(shared, pool[:total])
	for k in 0 ..< n {
		bindings[k] = b[k]
		bindings[k].shared = shared[first[k]:first[k] + count[k]]
	}
	if !ro_bindings_ok(bindings) || ro_config_size(l.principal, l.root, bindings) > RO_MAX_CONTROL {
		delete(shared, allocator)
		delete(bindings, allocator)
		return {}, false
	}
	l.bindings, l.shared = bindings, shared
	return l, true
}

// ---- request frames ----

Rc_Kind :: enum u8 {
	Register,
	Execute,
	Query,
}

// Strings borrow the frame text or the per-frame arena.
Rc_Request :: struct {
	kind:         Rc_Kind,
	slot:         int,
	node:         string,
	version:      string,
	input:        string, // original object text
	config:       string, // original object text
	input_obj:    json.Object,
	config_obj:   json.Object,
	expected:     u64,
	has_expected: bool,
	pattern:      string,
	scope:        string,
	has_scope:    bool,
}

rc_skip_ws :: proc(s: string, i: int) -> int {
	j := i
	for j < len(s) && (s[j] == ' ' || s[j] == '\t' || s[j] == '\n' || s[j] == '\r') {
		j += 1
	}
	return j
}

// i is at an opening quote. The text was already validated as a whole.
rc_skip_string :: proc(s: string, i: int) -> int {
	j := i + 1
	for j < len(s) {
		switch s[j] {
		case '\\':
			j += 2
		case '"':
			return j + 1
		case:
			j += 1
		}
	}
	return -1
}

rc_skip_value :: proc(s: string, i: int) -> int {
	if i >= len(s) {
		return -1
	}
	switch s[i] {
	case '"':
		return rc_skip_string(s, i)
	case '{', '[':
		depth, j := 0, i
		for j < len(s) {
			switch s[j] {
			case '"':
				j = rc_skip_string(s, j)
				if j < 0 {
					return -1
				}
				continue
			case '{', '[':
				depth += 1
			case '}', ']':
				depth -= 1
			}
			j += 1
			if depth == 0 {
				return j
			}
		}
		return -1
	}
	j := i
	for j < len(s) && s[j] != ',' && s[j] != '}' && s[j] != ']' && s[j] != ' ' && s[j] != '\t' && s[j] != '\n' && s[j] != '\r' {
		j += 1
	}
	return j
}

// The original text of the top level members input and config. Member names
// are compared after decoding, so an escaped spelling finds the same member.
rc_member_spans :: proc(text: string, arena: runtime.Allocator) -> (input, config: string, ok: bool) {
	i := rc_skip_ws(text, 0)
	if i >= len(text) || text[i] != '{' {
		return
	}
	i = rc_skip_ws(text, i + 1)
	for i < len(text) && text[i] != '}' {
		if text[i] != '"' {
			return
		}
		end := rc_skip_string(text, i)
		if end < 0 {
			return
		}
		name, perr := recordworkflow.parse_document(text[i:end], arena)
		key, is_text := name.(json.String)
		if perr != .None || !is_text {
			return
		}
		i = rc_skip_ws(text, end)
		if i >= len(text) || text[i] != ':' {
			return
		}
		i = rc_skip_ws(text, i + 1)
		stop := rc_skip_value(text, i)
		if stop < 0 {
			return
		}
		switch string(key) {
		case "input":
			input = text[i:stop]
		case "config":
			config = text[i:stop]
		}
		i = rc_skip_ws(text, stop)
		if i < len(text) && text[i] == ',' {
			i = rc_skip_ws(text, i + 1)
		}
	}
	return input, config, true
}

// Validate a whole frame before anything is dispatched. The strict reader
// rejects duplicate names at every depth, bad escapes, lone surrogates, bad
// UTF-8, trailing tokens, nonfinite or overflowing numbers and deep nesting.
rc_parse_request :: proc(body: []u8, slots: int, registered: bool, arena: runtime.Allocator) -> (req: Rc_Request, ok: bool) {
	text := string(body)
	root, perr := recordworkflow.parse_document(text, arena)
	if perr != .None {
		return {}, false
	}
	obj, is_obj := root.(json.Object)
	if !is_obj {
		return {}, false
	}
	if v, is_int := obj["v"].(json.Integer); !is_int || v != 1 {
		return {}, false
	}
	op, is_text := obj["op"].(json.String)
	if !is_text {
		return {}, false
	}
	required: []string
	optional: string
	switch string(op) {
	case "register":
		if registered {
			return {}, false
		}
		required = {"v", "op"}
		req.kind = .Register
	case "execute":
		required = {"v", "op", "slot", "node", "version", "input", "config"}
		optional = "expected"
		req.kind = .Execute
	case "query":
		required = {"v", "op", "slot", "pattern"}
		optional = "scope"
		req.kind = .Query
	case:
		return {}, false
	}
	if req.kind != .Register && !registered {
		return {}, false
	}
	for name in required {
		if name not_in obj {
			return {}, false
		}
	}
	for name in obj {
		known := len(optional) > 0 && name == optional
		for r in required {
			known ||= name == r
		}
		if !known {
			return {}, false
		}
	}
	if req.kind == .Register {
		return req, true
	}
	slot, slot_ok := obj["slot"].(json.Integer)
	if !slot_ok || slot < 0 || int(slot) >= slots {
		return {}, false
	}
	req.slot = int(slot)
	if req.kind == .Query {
		pattern, pok := obj["pattern"].(json.String)
		if !pok || len(pattern) < 1 || len(pattern) > RC_MAX_PATTERN {
			return {}, false
		}
		req.pattern = string(pattern)
		if sv, has := obj["scope"]; has {
			scope, sok := sv.(json.String)
			if !sok || !records.valid_scope(string(scope)) {
				return {}, false
			}
			req.scope, req.has_scope = string(scope), true
		}
		return req, true
	}
	node, nok := obj["node"].(json.String)
	version, vok := obj["version"].(json.String)
	input_obj, iok := obj["input"].(json.Object)
	config_obj, cok := obj["config"].(json.Object)
	if !nok || len(node) == 0 || !vok || version != recordworkflow.VERSION_ONE || !iok || !cok {
		return {}, false
	}
	if ev, has := obj["expected"]; has {
		e, eok := ev.(json.Integer)
		if !eok || e < 0 {
			return {}, false
		}
		req.expected, req.has_expected = u64(e), true
	}
	req.node, req.version = string(node), string(version)
	req.input_obj, req.config_obj = input_obj, config_obj
	spans_ok: bool
	req.input, req.config, spans_ok = rc_member_spans(text, arena)
	if !spans_ok || len(req.input) == 0 || len(req.config) == 0 {
		return {}, false
	}
	return req, true
}

// ---- replies ----

// One reply frame under construction in storage reserved before dispatch.
Rc_Out :: struct {
	buf:  []u8,
	n:    int,
	fail: bool,
}

rc_reset :: proc(o: ^Rc_Out) {
	o.n, o.fail = 4, false
}

rc_put :: proc(o: ^Rc_Out, s: string) {
	if o.fail {
		return
	}
	if len(s) > len(o.buf) - o.n {
		o.fail = true
		return
	}
	copy(o.buf[o.n:], s)
	o.n += len(s)
}

rc_put_u64 :: proc(o: ^Rc_Out, v: u64) {
	digits: [20]u8
	at := len(digits)
	x := v
	for {
		at -= 1
		digits[at] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	rc_put(o, string(digits[at:]))
}

rc_put_quoted :: proc(o: ^Rc_Out, s: string) {
	rc_put(o, `"`)
	hex := "0123456789abcdef"
	start := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch != '"' && ch != '\\' && ch >= 0x20 {
			continue
		}
		rc_put(o, s[start:i])
		switch ch {
		case '"':
			rc_put(o, `\"`)
		case '\\':
			rc_put(o, `\\`)
		case:
			unit := [6]u8{'\\', 'u', '0', '0', hex[ch >> 4], hex[ch & 15]}
			rc_put(o, string(unit[:]))
		}
		start = i + 1
	}
	rc_put(o, s[start:])
	rc_put(o, `"`)
}

// The finished frame with its header, or nothing when it did not fit.
rc_seal :: proc(o: ^Rc_Out) -> (frame: []u8, ok: bool) {
	n := o.n - 4
	if o.fail || n < 1 || n > RC_MAX_REPLY {
		return nil, false
	}
	o.buf[0], o.buf[1], o.buf[2], o.buf[3] = u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)
	return o.buf[:o.n], true
}

rc_put_status :: proc(o: ^Rc_Out, name: string, revision: u64, with_revision: bool) {
	rc_reset(o)
	rc_put(o, `{"v":1,"status":"`)
	rc_put(o, name)
	rc_put(o, `"`)
	if with_revision {
		rc_put(o, `,"revision":`)
		rc_put_u64(o, revision)
	}
	rc_put(o, "}")
}

Rc_Fail :: struct {
	name:      string,
	revision:  u64,
	with_rev:  bool,
	terminate: bool,
}

// Lost replies end the session. A lost read has no reply and a lost mutation
// has an unknown outcome. Nothing is inferred as a conflict or a rollback.
rc_classify :: proc(st: client.Status, mutation: bool, revision: u64) -> Rc_Fail {
	#partial switch st {
	case .Timeout, .Broken, .Protocol, .Closed, .Unknown_Outcome:
		return {name = "Unknown_Outcome" if mutation else "No_Reply", terminate = true}
	case .Resource:
		if mutation {
			return {name = "Unknown_Outcome", terminate = true}
		}
	case .Conflict, .Overflow:
		return {name = reflect.enum_string(st), revision = revision, with_rev = true}
	}
	return {name = reflect.enum_string(st)}
}

rc_put_fail :: proc(o: ^Rc_Out, f: Rc_Fail) -> bool {
	rc_put_status(o, f.name, f.revision, f.with_rev)
	return f.terminate
}

// ---- admission of one execute ----

rc_obj_field :: proc(req: ^Rc_Request, name: string) -> (v: json.Value, found: bool) {
	v, found = req.config_obj[name]
	if found {
		return
	}
	v, found = req.input_obj[name]
	return
}

rc_scope_status :: proc(scope: string, b: client.Binding) -> client.Status {
	if !records.valid_scope(scope) || !utf8.valid_string(scope) {
		return .Bad_Scope
	}
	if scope == b.workflow {
		return .None
	}
	for s in b.shared {
		if s == scope {
			return .None
		}
	}
	return .Denied
}

// The scope that execute uses: config first, then input, then the binding.
rc_effective_scope :: proc(req: ^Rc_Request, b: client.Binding) -> string {
	if v, found := req.config_obj["scope"]; found {
		s, _ := v.(json.String)
		return string(s)
	}
	if v, found := req.input_obj["scope"]; found {
		s, _ := v.(json.String)
		return string(s)
	}
	return b.workflow
}

rc_kv_write :: proc(node: string) -> bool {
	return node == recordworkflow.NODE_SET || node == recordworkflow.NODE_DELETE
}

// Exact field allowlist per node and action, applied to both authored
// objects. Scope is common; data is allowed in input only.
rc_field_allowed :: proc(node, action, name: string) -> bool {
	if name == "scope" {
		return true
	}
	switch node {
	case recordworkflow.NODE_GET:
		return name == "key" || name == "default"
	case recordworkflow.NODE_SET:
		return name == "key" || name == "value" || name == "valueTemplate"
	case recordworkflow.NODE_DELETE:
		return name == "key"
	case recordworkflow.NODE_LIST:
		return name == "keyPrefix" || name == "limit" || name == "offset"
	case recordworkflow.NODE_PAGE:
		if name == "pageId" || name == "action" {
			return true
		}
		return action == "update" && (name == "state" || name == "expectedRevision")
	case recordworkflow.NODE_CHECKPOINT:
		if name == "key" || name == "action" {
			return true
		}
		switch action {
		case "record":
			return name == "items" || name == "expectedRevision" || name == "cursor"
		case "acknowledge":
			return name == "items" || name == "expectedRevision"
		}
	}
	return false
}

rc_action_valid :: proc(node, action: string) -> bool {
	switch node {
	case recordworkflow.NODE_PAGE:
		return action == "load" || action == "update"
	case recordworkflow.NODE_CHECKPOINT:
		return action == "load" || action == "record" || action == "acknowledge"
	}
	return false
}

rc_fields_exact :: proc(req: ^Rc_Request) -> bool {
	action: string
	if av, found := rc_obj_field(req, "action"); found {
		text, _ := av.(json.String)
		action = string(text)
	}
	for obj, which in ([2]json.Object{req.input_obj, req.config_obj}) {
		for name, value in obj {
			if name == "data" && which == 0 {
				continue
			}
			if !rc_field_allowed(req.node, action, name) {
				return false
			}
			if name == "action" {
				// A shadowed action must itself be valid for the node.
				text, is_text := value.(json.String)
				if !is_text || !rc_action_valid(req.node, string(text)) {
					return false
				}
			}
		}
	}
	_, in_input := req.input_obj["expectedRevision"]
	_, in_config := req.config_obj["expectedRevision"]
	return !(in_input && in_config)
}

// Everything that can be refused without a byte reaching the owner. Both
// authored objects are checked in full even when one shadows the other.
rc_preflight :: proc(req: ^Rc_Request, b: client.Binding) -> (st: client.Status, mutation: bool) {
	for obj in ([2]json.Object{req.input_obj, req.config_obj}) {
		for name in obj {
			if name == "kvRoot" || name == "storeId" || name == "owner" {
				return .Denied, false
			}
		}
		if v, found := obj["scope"]; found {
			scope, is_text := v.(json.String)
			if !is_text {
				return .Invalid, false
			}
			if sst := rc_scope_status(string(scope), b); sst != .None {
				return sst, false
			}
		}
	}
	need: client.Permissions
	switch req.node {
	case recordworkflow.NODE_GET:
		need = {.Get}
	case recordworkflow.NODE_SET:
		need, mutation = {.Get, .Set}, true
	case recordworkflow.NODE_DELETE:
		need, mutation = {.Get, .Delete}, true
	case recordworkflow.NODE_LIST:
		need = {.List}
	case recordworkflow.NODE_PAGE, recordworkflow.NODE_CHECKPOINT:
		av, found := rc_obj_field(req, "action")
		action, is_text := av.(json.String)
		if !found || !is_text {
			return .Invalid, false
		}
		need = {.Page, .Get}
		switch string(action) {
		case "load":
		case "update":
			if req.node != recordworkflow.NODE_PAGE {
				return .Invalid, false
			}
			need, mutation = need + {.Set}, true
		case "record", "acknowledge":
			if req.node != recordworkflow.NODE_CHECKPOINT {
				return .Invalid, false
			}
			need, mutation = need + {.Set}, true
		case:
			return .Invalid, false
		}
	case:
		return .Invalid, false
	}
	if need - b.allowed != {} {
		return .Denied, false
	}
	if !rc_fields_exact(req) {
		return .Invalid, false
	}
	// One expectation source. KV set and delete take it from the envelope and
	// the page and checkpoint nodes from their authored expectedRevision.
	_, authored := rc_obj_field(req, "expectedRevision")
	if rc_kv_write(req.node) {
		if !req.has_expected || authored {
			return .Invalid, mutation
		}
	} else if req.has_expected {
		return .Invalid, mutation
	}
	return .None, mutation
}

// ---- session ----

Rc_Read :: enum u8 {
	Ok,
	Eof, // clean close at a frame boundary
	Invalid, // zero or oversize length
	Timeout,
	Failed,
}

Rc_Io :: struct {
	data:  rawptr,
	read:  proc(data: rawptr, allocator: runtime.Allocator) -> (body: []u8, st: Rc_Read),
	write: proc(data: rawptr, frame: []u8) -> bool,
}

Rc_Backend :: struct {
	data:    rawptr,
	start:   proc(data: rawptr) -> bool,
	execute: proc(data: rawptr, slot: int, workflow, node, version, input, config: string, expected: u64, allocator: runtime.Allocator) -> (output: string, revision: u64, st: client.Status),
	call:    proc(data: rawptr, slot: int, req: client.Request, allocator: runtime.Allocator) -> (client.Result, client.Status),
	stop:    proc(data: rawptr) -> bool,
}

// Returns true when the session must end after this reply.
rc_handle_execute :: proc(be: Rc_Backend, b: client.Binding, req: ^Rc_Request, o: ^Rc_Out, allocator: runtime.Allocator) -> bool {
	st, mutation := rc_preflight(req, b)
	if st != .None {
		return rc_put_fail(o, rc_classify(st, mutation, 0))
	}
	expected := u64(0)
	if rc_kv_write(req.node) {
		expected = req.expected
		if expected == 0 {
			// An explicit zero means the key is absent. execute reads zero as
			// the implicit head, so compare against the head here first.
			kv, _ := rc_obj_field(req, "key")
			key, is_text := kv.(json.String)
			if !is_text {
				return rc_put_fail(o, rc_classify(.Bad_Key, mutation, 0))
			}
			head, hst := be.call(be.data, req.slot, client.Request{op = .Head, scope = rc_effective_scope(req, b), key = string(key)}, allocator)
			defer client.destroy_result(&head, allocator)
			if hst != .None {
				return rc_put_fail(o, rc_classify(hst, false, head.revision))
			}
			if head.revision > 0 {
				return rc_put_fail(o, Rc_Fail{name = "Conflict", revision = head.revision, with_rev = true})
			}
		}
	}
	output, revision, est := be.execute(be.data, req.slot, b.workflow, req.node, req.version, req.input, req.config, expected, allocator)
	if est != .None {
		return rc_put_fail(o, rc_classify(est, mutation, revision))
	}
	defer delete(output, allocator)
	rc_reset(o)
	rc_put(o, `{"v":1,"status":"ok","revision":`)
	rc_put_u64(o, revision)
	rc_put(o, `,"output":`)
	rc_put(o, output)
	rc_put(o, "}")
	if o.fail {
		return rc_put_fail(o, rc_classify(.Resource, mutation, 0))
	}
	return false
}

rc_handle_query :: proc(be: Rc_Backend, b: client.Binding, req: ^Rc_Request, o: ^Rc_Out, allocator: runtime.Allocator) -> bool {
	if .Query not_in b.allowed {
		return rc_put_fail(o, rc_classify(.Denied, false, 0))
	}
	if req.has_scope {
		if sst := rc_scope_status(req.scope, b); sst != .None {
			return rc_put_fail(o, rc_classify(sst, false, 0))
		}
	}
	res, st := be.call(be.data, req.slot, client.Request{op = .Query, kind = .Ordinary, scope = req.scope, pattern = req.pattern}, allocator)
	defer client.destroy_result(&res, allocator)
	if st != .None {
		return rc_put_fail(o, rc_classify(st, false, res.revision))
	}
	if res.complete != (res.reason == .None) || res.reason > .Interrupted || res.visited < 0 || res.scanned < 0 || res.steps < 0 {
		return rc_put_fail(o, rc_classify(.Protocol, false, 0))
	}
	rc_reset(o)
	rc_put(o, `{"v":1,"status":"`)
	rc_put(o, "ok" if res.complete else "incomplete")
	rc_put(o, `","keys":[`)
	for e, i in res.entries {
		if i > 0 {
			rc_put(o, ",")
		}
		rc_put_quoted(o, e.key)
	}
	rc_put(o, `],"complete":`)
	rc_put(o, "true" if res.complete else "false")
	rc_put(o, `,"reason":"`)
	rc_put(o, reflect.enum_string(res.reason))
	rc_put(o, `","visited":`)
	rc_put_u64(o, u64(res.visited))
	rc_put(o, `,"scanned":`)
	rc_put_u64(o, u64(res.scanned))
	rc_put(o, `,"steps":`)
	rc_put_u64(o, u64(res.steps))
	rc_put(o, "}")
	if o.fail {
		// Never truncate to fit. The read itself completed.
		return rc_put_fail(o, rc_classify(.Too_Large, false, 0))
	}
	return false
}

rc_send :: proc(io: Rc_Io, o: ^Rc_Out) -> bool {
	frame, ok := rc_seal(o)
	return ok && io.write(io.data, frame)
}

rc_send_status :: proc(io: Rc_Io, o: ^Rc_Out, name: string) -> bool {
	rc_put_status(o, name, 0, false)
	return rc_send(io, o)
}

// The protocol after registration. Returns the exit code.
rc_loop :: proc(io: Rc_Io, be: Rc_Backend, bindings: []client.Binding, o: ^Rc_Out, allocator: runtime.Allocator) -> int {
	calls := 0
	for {
		body, rst := io.read(io.data, allocator)
		defer delete(body, allocator)
		switch rst {
		case .Ok:
		case .Eof:
			return 0
		case .Invalid:
			_ = rc_send_status(io, o, "Invalid")
			return 2
		case .Timeout, .Failed:
			return 1
		}
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, allocator, allocator)
		defer mem.dynamic_arena_destroy(&arena)
		req, ok := rc_parse_request(body, len(bindings), true, mem.dynamic_arena_allocator(&arena))
		if !ok || calls >= RC_MAX_CALLS {
			_ = rc_send_status(io, o, "Invalid")
			return 2
		}
		calls += 1
		end: bool
		if req.kind == .Execute {
			end = rc_handle_execute(be, bindings[req.slot], &req, o, allocator)
		} else {
			end = rc_handle_query(be, bindings[req.slot], &req, o, allocator)
		}
		if !rc_send(io, o) || end {
			return 1
		}
	}
}

// Registration, the call loop and cleanup. Bad argv never reaches this.
rc_session :: proc(io: Rc_Io, be: Rc_Backend, bindings: []client.Binding, allocator := context.allocator) -> int {
	storage, err := make([]u8, 4 + RC_MAX_REPLY, allocator)
	if err != nil {
		return 1
	}
	defer delete(storage, allocator)
	o := Rc_Out {
		buf = storage,
	}
	body, rst := io.read(io.data, allocator)
	defer delete(body, allocator)
	if rst == .Timeout || rst == .Failed {
		return 1
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	if rst != .Ok {
		_ = rc_send_status(io, &o, "Invalid")
		return 2
	}
	if _, ok := rc_parse_request(body, len(bindings), false, mem.dynamic_arena_allocator(&arena)); !ok {
		_ = rc_send_status(io, &o, "Invalid")
		return 2
	}
	code := 1
	if be.start(be.data) {
		rc_reset(&o)
		rc_put(&o, `{"v":1,"status":"ready","clients":`)
		rc_put_u64(&o, u64(len(bindings)))
		rc_put(&o, "}")
		if rc_send(io, &o) {
			code = rc_loop(io, be, bindings, &o, allocator)
		}
	} else {
		_ = rc_send_status(io, &o, "Unavailable")
	}
	if !be.stop(be.data) {
		code = 1
	}
	return code
}

// ---- real transport and backend ----

Rc_Fds :: struct {
	in_fd, out_fd: posix.FD,
}

rc_fd_read :: proc(data: rawptr, allocator: runtime.Allocator) -> (body: []u8, st: Rc_Read) {
	fds := (^Rc_Fds)(data)
	d := ro_deadline(RC_FRAME_MS)
	head: [4]u8
	// A close before the first byte is the clean end. Later it is truncation.
	switch ro_read_exact(fds.in_fd, head[:1], d) {
	case .Ok:
	case .Closed:
		return nil, .Eof
	case .Timeout:
		return nil, .Timeout
	case .Failed:
		return nil, .Failed
	}
	switch ro_read_exact(fds.in_fd, head[1:], d) {
	case .Ok:
	case .Timeout:
		return nil, .Timeout
	case .Closed, .Failed:
		return nil, .Failed
	}
	n := int(head[0]) << 24 | int(head[1]) << 16 | int(head[2]) << 8 | int(head[3])
	if n < 1 || n > RC_MAX_REQUEST {
		return nil, .Invalid
	}
	buf, err := make([]u8, n, allocator)
	if err != nil {
		return nil, .Failed
	}
	switch ro_read_exact(fds.in_fd, buf, d) {
	case .Ok:
		return buf, .Ok
	case .Timeout:
		delete(buf, allocator)
		return nil, .Timeout
	case .Closed, .Failed:
		delete(buf, allocator)
		return nil, .Failed
	}
	return buf, .Ok
}

rc_fd_write :: proc(data: rawptr, frame: []u8) -> bool {
	fds := (^Rc_Fds)(data)
	return ro_write_all(fds.out_fd, frame, ro_deadline(RC_FRAME_MS)) == .Ok
}

Rc_Real :: struct {
	launch:  ^Rc_Launch,
	child:   Records_Owner,
	clients: [RC_MAX_SLOTS]^client.Client,
	opened:  int,
	started: bool,
}

rc_real_start :: proc(data: rawptr) -> bool {
	r := (^Rc_Real)(data)
	exe_buf: [1100]u8
	exe := records_owner_self_path(&exe_buf)
	if len(exe) == 0 {
		return false
	}
	cfg := Records_Owner_Config {
		exe       = exe,
		root      = r.launch.root,
		principal = r.launch.principal,
		bindings  = r.launch.bindings,
		create    = r.launch.create,
	}
	if records_owner_start(&r.child, cfg) != .None {
		return false
	}
	r.started = true
	for i in 0 ..< len(r.launch.bindings) {
		c, st := records_owner_open_client(&r.child, i)
		if st != .None {
			return false
		}
		r.clients[i] = c
		r.opened = i + 1
	}
	return true
}

rc_real_execute :: proc(data: rawptr, slot: int, workflow, node, version, input, config: string, expected: u64, allocator: runtime.Allocator) -> (string, u64, client.Status) {
	r := (^Rc_Real)(data)
	return recordworkflow.execute(r.clients[slot], workflow, workflow, node, version, input, config, expected, nil, allocator)
}

rc_real_call :: proc(data: rawptr, slot: int, req: client.Request, allocator: runtime.Allocator) -> (client.Result, client.Status) {
	r := (^Rc_Real)(data)
	return client.call(r.clients[slot], req, nil, allocator)
}

// Every opened client closes before the child stops. Clean means reaped with
// code zero, no signal and no forced kill.
rc_real_stop :: proc(data: rawptr) -> bool {
	r := (^Rc_Real)(data)
	for i in 0 ..< r.opened {
		client.close(r.clients[i])
		r.clients[i] = nil
	}
	r.opened = 0
	if !r.started {
		return true
	}
	r.started = false
	res := records_owner_stop(&r.child)
	return res.reaped && res.code == 0 && !res.signaled && !res.killed
}

rc_say :: proc(word: string) {
	prefix := "noko: records: "
	_ = posix.write(2, raw_data(prefix), c.size_t(len(prefix)))
	_ = posix.write(2, raw_data(word), c.size_t(len(word)))
	newline := "\n"
	_ = posix.write(2, raw_data(transmute([]u8)newline), 1)
}

// The root is an existing private directory of the caller.
rc_root_private :: proc(root: string) -> bool {
	buf: [owner.MAX_ROOT + 1]u8
	if len(root) > owner.MAX_ROOT {
		return false
	}
	copy(buf[:], root)
	fd := posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		return false
	}
	defer posix.close(fd)
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {
		return false
	}
	// The same canonical, private and identity checks the owner repeats.
	return ro_verify_directory(fd, root, u32(st.st_dev), u64(st.st_ino))
}

// Both standard streams must be pipes or sockets. They become nonblocking so
// every wait is bounded by the frame deadline.
rc_stdio_ready :: proc(fds: Rc_Fds) -> bool {
	for fd in ([2]posix.FD{fds.in_fd, fds.out_fd}) {
		st: posix.stat_t
		if posix.fstat(fd, &st) != .OK {
			return false
		}
		kind := ro_mode(st) & 0o170000
		if kind != 0o010000 && kind != 0o140000 {
			return false
		}
		flags := ro_fcntl(c.int(fd), RC_F_GETFL)
		if flags < 0 || ro_fcntl(c.int(fd), RC_F_SETFL, flags | RC_O_NONBLOCK) < 0 {
			return false
		}
	}
	return true
}

// args is the tail after `service records`.
records_cli_main :: proc(args: []string) -> int {
	launch, ok := rc_parse_args(args)
	if !ok {
		rc_say("usage")
		return 2
	}
	defer rc_destroy_launch(&launch)
	if !rc_root_private(launch.root) {
		rc_say("root")
		return 2
	}
	fds := Rc_Fds {
		in_fd  = 0,
		out_fd = 1,
	}
	if !rc_stdio_ready(fds) {
		rc_say("stdio")
		return 2
	}
	flowrun.native_ignore_sigpipe()
	real := Rc_Real {
		launch = &launch,
	}
	io := Rc_Io {
		data  = &fds,
		read  = rc_fd_read,
		write = rc_fd_write,
	}
	be := Rc_Backend {
		data    = &real,
		start   = rc_real_start,
		execute = rc_real_execute,
		call    = rc_real_call,
		stop    = rc_real_stop,
	}
	code := rc_session(io, be, launch.bindings)
	if code != 0 {
		rc_say("failed" if code == 1 else "invalid")
	}
	return code
}
