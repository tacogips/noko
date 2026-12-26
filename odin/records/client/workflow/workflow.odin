#+build darwin
// The six builtin key and value workflow nodes over the private records channel.
//
// execute checks the binding, the node, the version and both authored objects
// before it sends a byte. It then makes typed calls through client.dispatch,
// which applies the channel grant again, and renders the compact JSON
// projection of the node. The projection and the stream revision come back
// separately, so the revision never changes the legacy KV output.
//
// Historical KV calls without a revision observe the stream once with a Head
// call and pin that revision for the one mutation. Page state and checkpoints
// keep their rows in the internal kind and need an explicit expected revision.
// The checkpoint rows live under a fixed sub prefix of the page state prefix.
// Page identifiers and checkpoint keys are stored as lowercase hexadecimal.
//
// Everything transient lives in one arena that is destroyed on every exit.
// Only the final output is copied into the caller allocator.
package recordworkflow

import records "../.."
import client ".."
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"

NODE_SET :: "noko/kv-set"
NODE_GET :: "noko/kv-get"
NODE_DELETE :: "noko/kv-delete"
NODE_LIST :: "noko/kv-list"
NODE_CHECKPOINT :: "noko/collection-checkpoint"
NODE_PAGE :: "noko/page-state"

VERSION_ONE :: "1"
MAX_PAGE_STATE :: 65536
// "YYYY-MM-DDTHH:MM:SSZ", the owner's system clock.
STAMP_BYTES :: 20
CHECKPOINT_PREFIX :: records.PAGE_STATE_PREFIX + "checkpoint/"
MAX_PAGE_ID :: (records.MAX_KEY - len(records.PAGE_STATE_PREFIX)) / 2
MAX_CHECKPOINT_KEY :: (records.MAX_KEY - len(CHECKPOINT_PREFIX)) / 2

@(private)
Node :: enum u8 {
	Set,
	Get,
	Delete,
	List,
	Checkpoint,
	Page,
}

@(private)
node_of :: proc(id: string) -> (n: Node, ok: bool) {
	switch id {
	case NODE_SET:
		return .Set, true
	case NODE_GET:
		return .Get, true
	case NODE_DELETE:
		return .Delete, true
	case NODE_LIST:
		return .List, true
	case NODE_CHECKPOINT:
		return .Checkpoint, true
	case NODE_PAGE:
		return .Page, true
	}
	return .Set, false
}

// The state of one execution. All strings and values borrow the arena.
@(private)
Work :: struct {
	c:        ^client.Client,
	cancel:   ^client.Cancel,
	alloc:    mem.Allocator,
	input:    json.Object,
	config:   json.Object,
	root:     json.Value, // template root, the input fields plus input itself
	auth_in:  client.Authored,
	auth_cfg: client.Authored,
	scope:    string,
	expected: u64,
	fence:    u64, // the stream head carried by a Conflict or Overflow
	out:      Out,
}

@(private)
authority_name :: proc(name: string) -> bool {
	return name == "kvRoot" || name == "storeId" || name == "owner"
}

@(private)
scope_granted :: proc(c: ^client.Client, scope: string) -> bool {
	if scope == c.workflow {
		return true
	}
	for s in c.shared {
		if s == scope {
			return true
		}
	}
	return false
}

// The scope and authority checks over both objects, even where one shadows
// the other. They run before any decoded field is looked at.
@(private)
guard :: proc(w: ^Work) -> client.Status {
	both := [2]client.Authored{w.auth_in, w.auth_cfg}
	for a in both {
		for name in a.fields {
			if authority_name(name) {
				return .Denied
			}
		}
	}
	for a in both {
		if !a.has_scope {
			continue
		}
		if !records.valid_scope(a.scope) {
			return .Bad_Scope
		}
		if !scope_granted(w.c, a.scope) {
			return .Denied
		}
	}
	return .None
}

@(private)
authored_of :: proc(obj: json.Object, allocator: mem.Allocator) -> (a: client.Authored, st: client.Status) {
	names, err := make([]string, len(obj), allocator)
	if err != nil {
		return {}, .Resource
	}
	i := 0
	for name in obj {
		names[i] = name
		i += 1
	}
	a.fields = names
	if v, found := obj["scope"]; found {
		s, is_text := v.(json.String)
		if !is_text {
			return {}, .Invalid
		}
		a.scope = string(s)
		a.has_scope = true
	}
	return a, .None
}

@(private)
status_of_parse :: proc(e: Parse_Error) -> client.Status {
	switch e {
	case .None:
		return .None
	case .Resource:
		return .Resource
	case .Invalid:
	}
	return .Invalid
}

// One authored object. The text must be one complete object that fits the
// compact budget of its layer.
@(private)
read_object :: proc(text: string, allocator: mem.Allocator) -> (obj: json.Object, st: client.Status) {
	if len(text) > records.MAX_OUTPUT {
		return nil, .Too_Large
	}
	v, perr := parse_document(text, allocator)
	if perr != .None {
		return nil, status_of_parse(perr)
	}
	o, is_obj := v.(json.Object)
	if !is_obj {
		return nil, .Invalid
	}
	if _, cst := compact_size(v, records.MAX_JSON); cst != .None {
		return nil, cst
	}
	return o, .None
}

@(private)
template_root :: proc(input: json.Object, allocator: mem.Allocator) -> (root: json.Value, ok: bool) {
	fields, err := make(json.Object, len(input) + 1, allocator)
	if err != nil {
		return nil, false
	}
	for k, v in input {
		fields[k] = v
	}
	fields["input"] = input
	return fields, true
}

@(private)
load_work :: proc(w: ^Work, input_json, config_json: string) -> client.Status {
	w.input = read_object(input_json, w.alloc) or_return
	if len(config_json) == 0 {
		cfg, err := make(json.Object, 0, w.alloc)
		if err != nil {
			return .Resource
		}
		w.config = cfg
	} else {
		w.config = read_object(config_json, w.alloc) or_return
	}
	w.auth_in = authored_of(w.input, w.alloc) or_return
	w.auth_cfg = authored_of(w.config, w.alloc) or_return
	guard(w) or_return
	ok: bool
	w.root, ok = template_root(w.input, w.alloc)
	if !ok {
		return .Resource
	}
	w.scope = w.c.workflow
	if w.auth_cfg.has_scope {
		w.scope = w.auth_cfg.scope
	} else if w.auth_in.has_scope {
		w.scope = w.auth_in.scope
	}
	return .None
}

// The authored name from the config first, then the input.
@(private)
field :: proc(w: ^Work, name: string) -> (v: json.Value, found: bool) {
	v, found = w.config[name]
	if found {
		return v, true
	}
	v, found = w.input[name]
	return v, found
}

@(private)
text_field :: proc(w: ^Work, name: string) -> (s: string, st: client.Status) {
	v, found := field(w, name)
	t, is_text := v.(json.String)
	if !found || !is_text || len(t) == 0 {
		return "", .Invalid
	}
	return string(t), .None
}

@(private)
key_field :: proc(w: ^Work) -> (key: string, st: client.Status) {
	v, found := field(w, "key")
	t, is_text := v.(json.String)
	if !found || !is_text {
		return "", .Bad_Key
	}
	if e := records.admit_key(string(t)); e != .None {
		return "", client.status_of_records(e)
	}
	return string(t), .None
}

@(private)
count_field :: proc(w: ^Work, name: string, default: int) -> (n: int, st: client.Status) {
	v, found := field(w, name)
	if !found {
		return default, .None
	}
	i, is_int := v.(json.Integer)
	if !is_int || i < 0 || i > i64(max(i32)) {
		return 0, .Bad_Page
	}
	return int(i), .None
}

@(private)
expectation :: proc(w: ^Work) -> (expected: u64, st: client.Status) {
	if v, found := field(w, "expectedRevision"); found {
		i, is_int := v.(json.Integer)
		if !is_int || i < 0 {
			return 0, .Bad_Page
		}
		return u64(i), .None
	}
	if w.expected == 0 {
		return 0, .Bad_Page
	}
	return w.expected, .None
}

@(private)
render_status :: proc(e: records.Render_Error) -> client.Status {
	switch e {
	case .None:
		return .None
	case .Too_Large:
		return .Too_Large
	case .Depth, .Malformed, .Missing:
	}
	return .Bad_Value
}

@(private)
render_field :: proc(w: ^Work, template: json.Value) -> (v: json.Value, st: client.Status) {
	spent := 0
	out, err := records.render(template, w.root, &spent, w.alloc)
	return out, render_status(err)
}

// Stamp the authored objects on a typed call and send it. The result lives
// in the arena.
@(private)
send :: proc(w: ^Work, call: client.Workflow_Call) -> (client.Result, client.Status) {
	stamped := call
	stamped.input = w.auth_in
	stamped.config = w.auth_cfg
	res, st := client.dispatch(w.c, stamped, w.cancel, w.alloc)
	if st == .Conflict || st == .Overflow {
		w.fence = res.revision
	}
	return res, st
}

// The revision to pin for a mutation. An explicit one wins. Otherwise the
// stream is observed once, and a missing or deleted stream gives its fence.
@(private)
pinned :: proc(w: ^Work, key: string) -> (expected: u64, st: client.Status) {
	if w.expected != 0 {
		return w.expected, .None
	}
	head := send(w, client.Workflow_Call{op = .Head, key = key}) or_return
	return head.revision, .None
}

@(private)
entry_cost :: proc(e: client.Entry) -> int {
	return len(e.key) + len(e.value) + len(e.created) + len(e.updated)
}

@(private)
entry_sound :: proc(e: client.Entry) -> bool {
	return len(e.key) > 0 && len(e.value) > 0 && e.revision > 0
}

@(private)
put_entry :: proc(o: ^Out, scope: string, e: client.Entry) {
	put(o, `{"scope":`)
	put_quoted(o, scope)
	put(o, `,"key":`)
	put_quoted(o, e.key)
	put(o, `,"value":`)
	put(o, e.value)
	put(o, `,"createdAt":`)
	put_quoted(o, e.created)
	put(o, `,"updatedAt":`)
	put_quoted(o, e.updated)
	put(o, "}")
}

@(private)
put_head :: proc(w: ^Work, operation: string) {
	put(&w.out, `{"status":"ok","operation":"`)
	put(&w.out, operation)
	put(&w.out, `","scope":`)
	put_quoted(&w.out, w.scope)
}

@(private)
put_flag :: proc(o: ^Out, name: string, on: bool) {
	put(o, `,"`)
	put(o, name)
	put(o, `":`)
	put(o, "true" if on else "false")
}

@(private)
put_key :: proc(o: ^Out, key: string) {
	put(o, `,"key":`)
	put_quoted(o, key)
}

@(private)
node_get :: proc(w: ^Work) -> (revision: u64, st: client.Status) {
	key := key_field(w) or_return
	res := send(w, client.Workflow_Call{op = .Get, key = key}) or_return
	found := res.live
	if found && (!entry_sound(res.entry) || entry_cost(res.entry) > records.MAX_JSON) {
		return 0, .Corrupt
	}
	put_head(w, "get")
	put_flag(&w.out, "found", found)
	put_key(&w.out, key)
	put(&w.out, `,"value":`)
	if found {
		put(&w.out, res.entry.value)
	} else if fallback, has_default := field(w, "default"); has_default {
		put_value(&w.out, fallback)
	} else {
		put(&w.out, "null")
	}
	if found {
		put(&w.out, `,"entry":`)
		put_entry(&w.out, w.scope, res.entry)
	}
	put(&w.out, "}")
	return res.revision, .None
}

@(private)
value_field :: proc(w: ^Work) -> (v: json.Value, st: client.Status) {
	if template, has_template := field(w, "valueTemplate"); has_template {
		return render_field(w, template)
	}
	plain, found := field(w, "value")
	if !found {
		return nil, .Bad_Value
	}
	return plain, .None
}

@(private)
node_set :: proc(w: ^Work) -> (revision: u64, st: client.Status) {
	key := key_field(w) or_return
	value := value_field(w) or_return
	text := compact_text(value, records.MAX_JSON, w.alloc) or_return
	// The row read back below also counts its two timestamps. They are admitted
	// here, so that a committed set is never reported as too large.
	if len(key) + len(text) > records.MAX_JSON - 2 * STAMP_BYTES {
		return 0, .Too_Large
	}
	expected := pinned(w, key) or_return
	set := send(w, client.Workflow_Call{op = .Set, key = key, value = text, expected = expected}) or_return
	// The reply of a set carries no timestamps, so read the row back.
	read := send(w, client.Workflow_Call{op = .Get, key = key}) or_return
	if !read.live || read.revision != set.revision || !entry_sound(read.entry) {
		return set.revision, .Unknown_Outcome
	}
	if entry_cost(read.entry) > records.MAX_JSON {
		return set.revision, .Too_Large
	}
	put_head(w, "set")
	put_flag(&w.out, "saved", true)
	put_key(&w.out, key)
	put(&w.out, `,"value":`)
	put(&w.out, text)
	put(&w.out, `,"entry":`)
	put_entry(&w.out, w.scope, read.entry)
	put(&w.out, "}")
	return set.revision, .None
}

@(private)
node_delete :: proc(w: ^Work) -> (revision: u64, st: client.Status) {
	key := key_field(w) or_return
	expected := pinned(w, key) or_return
	res := send(w, client.Workflow_Call{op = .Delete, key = key, expected = expected}) or_return
	put_head(w, "delete")
	put_flag(&w.out, "deleted", res.applied)
	put_key(&w.out, key)
	put(&w.out, "}")
	return res.revision, .None
}

@(private)
prefix_field :: proc(w: ^Work) -> (prefix: string, st: client.Status) {
	v, found := field(w, "keyPrefix")
	if !found {
		return "", .None
	}
	t, is_text := v.(json.String)
	if !is_text {
		return "", .Bad_Key
	}
	return string(t), .None
}

@(private)
node_list :: proc(w: ^Work) -> (revision: u64, st: client.Status) {
	prefix := prefix_field(w) or_return
	limit := count_field(w, "limit", records.DEFAULT_LIMIT) or_return
	offset := count_field(w, "offset", 0) or_return
	if limit < 1 || limit > records.MAX_LIMIT || offset > records.MAX_OFFSET {
		return 0, .Bad_Page
	}
	res := send(w, client.Workflow_Call{op = .List, prefix = prefix, limit = limit, offset = offset}) or_return
	cost := 0
	for e in res.entries {
		cost += entry_cost(e)
		if !entry_sound(e) || cost > records.MAX_JSON {
			return 0, .Too_Large if cost > records.MAX_JSON else .Corrupt
		}
	}
	put_head(w, "list")
	put(&w.out, `,"count":`)
	put_int(&w.out, len(res.entries))
	put(&w.out, `,"entries":[`)
	for e, i in res.entries {
		if i > 0 {
			put(&w.out, ",")
		}
		put_entry(&w.out, w.scope, e)
	}
	put(&w.out, `],"keys":[`)
	for e, i in res.entries {
		if i > 0 {
			put(&w.out, ",")
		}
		put_quoted(&w.out, e.key)
	}
	put(&w.out, `],"limit":`)
	put_int(&w.out, limit)
	put(&w.out, `,"offset":`)
	put_int(&w.out, offset)
	put(&w.out, "}")
	return 0, .None
}

@(private)
HEX_ALPHABET :: "0123456789abcdef"

// The internal row key of an identifier. The bytes are stored as hexadecimal,
// so no identifier can reach another row or the ordinary key space.
@(private)
stream_key :: proc(w: ^Work, prefix, id: string, max_id: int) -> (key: string, st: client.Status) {
	if len(id) < 1 || len(id) > max_id {
		return "", .Bad_Key
	}
	b := strings.builder_make(0, len(prefix) + 2 * len(id), w.alloc)
	strings.write_string(&b, prefix)
	alphabet := HEX_ALPHABET
	for c in transmute([]u8)id {
		strings.write_byte(&b, alphabet[c >> 4])
		strings.write_byte(&b, alphabet[c & 15])
	}
	return strings.to_string(b), .None
}

// The stored text and revision of an internal row. A missing row is revision zero.
@(private)
load_stream :: proc(w: ^Work, key: string) -> (text: string, revision: u64, st: client.Status) {
	res := send(w, client.Workflow_Call{op = .Get, kind = .Internal, key = key}) or_return
	if !res.live {
		return "", 0, .None
	}
	if !entry_sound(res.entry) {
		return "", 0, .Corrupt
	}
	return res.entry.value, res.entry.revision, .None
}

@(private)
save_stream :: proc(w: ^Work, key, text: string, expected: u64) -> (revision: u64, st: client.Status) {
	res := send(w, client.Workflow_Call{op = .Set, kind = .Internal, key = key, value = text, expected = expected}) or_return
	return res.revision, .None
}

@(private)
put_page :: proc(w: ^Work, id: string, revision: u64, state: string) {
	put(&w.out, `{"payload":{"pageId":`)
	put_quoted(&w.out, id)
	put(&w.out, `,"revision":`)
	put_u64(&w.out, revision)
	put(&w.out, `,"state":`)
	put(&w.out, state)
	put(&w.out, "}}")
}

@(private)
page_update :: proc(w: ^Work, key: string) -> (state: string, revision: u64, st: client.Status) {
	expected := expectation(w) or_return
	template, found := field(w, "state")
	if !found {
		return "", 0, .Bad_Value
	}
	value := render_field(w, template) or_return
	if _, is_obj := value.(json.Object); !is_obj {
		return "", 0, .Bad_Value
	}
	state = compact_text(value, MAX_PAGE_STATE, w.alloc) or_return
	revision = save_stream(w, key, state, expected) or_return
	return state, revision, .None
}

@(private)
node_page :: proc(w: ^Work) -> (revision: u64, st: client.Status) {
	action := text_field(w, "action") or_return
	id := text_field(w, "pageId") or_return
	key := stream_key(w, records.PAGE_STATE_PREFIX, id, MAX_PAGE_ID) or_return
	state: string
	switch action {
	case "load":
		state, revision = load_stream(w, key) or_return
		if revision == 0 {
			state = "{}"
		}
	case "update":
		state, revision = page_update(w, key) or_return
	case:
		return 0, .Invalid
	}
	put_page(w, id, revision, state)
	return revision, .None
}

@(private)
Item :: struct {
	id:      string,
	version: string,
	pending: bool,
}

@(private)
Checkpoint :: struct {
	cursor: json.Value,
	items:  [dynamic]Item,
}

@(private)
item_text :: proc(o: json.Object, name: string) -> (s: string, ok: bool) {
	v, found := o[name]
	t, is_text := v.(json.String)
	return string(t), found && is_text && len(t) > 0
}

// The stored row. A row that does not decode is corrupt.
@(private)
decode_checkpoint :: proc(text: string, allocator: mem.Allocator) -> (cp: Checkpoint, ok: bool) {
	doc, perr := parse_document(text, allocator)
	obj, is_obj := doc.(json.Object)
	if perr != .None || !is_obj {
		return {}, false
	}
	cursor, has_cursor := obj["cursor"]
	list, is_list := obj["items"].(json.Array)
	if !has_cursor || !is_list {
		return {}, false
	}
	cp.cursor = cursor
	cp.items = make([dynamic]Item, 0, len(list), allocator)
	for e in list {
		o, is_item := e.(json.Object)
		pending, has_flag := o["pending"].(json.Boolean)
		id, id_ok := item_text(o, "id")
		version, version_ok := item_text(o, "version")
		if !is_item || !has_flag || !id_ok || !version_ok {
			return {}, false
		}
		append(&cp.items, Item{id = id, version = version, pending = bool(pending)})
	}
	return cp, true
}

// The call items. Each has exactly a nonempty id and version, with no repeats.
@(private)
parse_items :: proc(w: ^Work) -> (items: []Item, st: client.Status) {
	v, found := field(w, "items")
	list, is_list := v.(json.Array)
	if !found || !is_list {
		return nil, .Bad_Value
	}
	out := make([]Item, len(list), w.alloc)
	for e, i in list {
		o, is_item := e.(json.Object)
		id, id_ok := item_text(o, "id")
		version, version_ok := item_text(o, "version")
		if !is_item || len(o) != 2 || !id_ok || !version_ok {
			return nil, .Bad_Value
		}
		for prior in out[:i] {
			if prior.id == id {
				return nil, .Bad_Value
			}
		}
		out[i] = Item{id = id, version = version}
	}
	return out, .None
}

@(private)
find_item :: proc(cp: ^Checkpoint, id: string) -> int {
	for item, i in cp.items {
		if item.id == id {
			return i
		}
	}
	return -1
}

// A new id or a new version of a known id becomes pending. The same version
// stays as it is, so an acknowledged item is never offered again.
@(private)
record_items :: proc(cp: ^Checkpoint, items: []Item) {
	for item in items {
		at := find_item(cp, item.id)
		if at < 0 {
			append(&cp.items, Item{id = item.id, version = item.version, pending = true})
		} else if cp.items[at].version != item.version {
			cp.items[at] = Item{id = item.id, version = item.version, pending = true}
		}
	}
}

@(private)
acknowledge_items :: proc(cp: ^Checkpoint, items: []Item) {
	for item in items {
		if at := find_item(cp, item.id); at >= 0 && cp.items[at].version == item.version {
			cp.items[at].pending = false
		}
	}
}

@(private)
pending_count :: proc(cp: Checkpoint) -> (n: int) {
	for item in cp.items {
		if item.pending {
			n += 1
		}
	}
	return n
}

@(private)
encode_checkpoint :: proc(cp: Checkpoint, allocator: mem.Allocator) -> (text: string, st: client.Status) {
	o := out_make(records.MAX_JSON, allocator)
	put(&o, `{"cursor":`)
	put_value(&o, cp.cursor)
	put(&o, `,"items":[`)
	for item, i in cp.items {
		if i > 0 {
			put(&o, ",")
		}
		put(&o, `{"id":`)
		put_quoted(&o, item.id)
		put(&o, `,"version":`)
		put_quoted(&o, item.version)
		put(&o, `,"pending":`)
		put(&o, "true" if item.pending else "false")
		put(&o, "}")
	}
	put(&o, "]}")
	if o.fail != .None {
		return "", o.fail
	}
	return string(o.buf[:]), .None
}

@(private)
put_checkpoint :: proc(w: ^Work, key: string, revision: u64, cp: Checkpoint) {
	pending := pending_count(cp)
	put(&w.out, `{"payload":{"key":`)
	put_quoted(&w.out, key)
	put(&w.out, `,"revision":`)
	put_u64(&w.out, revision)
	put(&w.out, `,"cursor":`)
	put_value(&w.out, cp.cursor)
	put(&w.out, `,"pendingCount":`)
	put_int(&w.out, pending)
	put(&w.out, `},"when":{"acquire":`)
	put(&w.out, "true" if pending > 0 else "false")
	put(&w.out, "}}")
}

// Apply a record or acknowledge call to the stored state.
@(private)
checkpoint_change :: proc(w: ^Work, action: string, cp: ^Checkpoint, items: []Item) -> client.Status {
	if action == "acknowledge" {
		acknowledge_items(cp, items)
		return .None
	}
	if template, has_cursor := field(w, "cursor"); has_cursor {
		cp.cursor = render_field(w, template) or_return
	}
	record_items(cp, items)
	return .None
}

@(private)
node_checkpoint :: proc(w: ^Work) -> (revision: u64, st: client.Status) {
	action := text_field(w, "action") or_return
	if action != "load" && action != "record" && action != "acknowledge" {
		return 0, .Invalid
	}
	name := key_field(w) or_return
	key := stream_key(w, CHECKPOINT_PREFIX, name, MAX_CHECKPOINT_KEY) or_return
	// Malformed items are refused before any store read.
	items: []Item
	if action != "load" {
		items = parse_items(w) or_return
	}
	text, head := load_stream(w, key) or_return
	cp := Checkpoint {
		cursor = json.Null(nil),
		items  = make([dynamic]Item, 0, 4, w.alloc),
	}
	if head != 0 {
		ok: bool
		cp, ok = decode_checkpoint(text, w.alloc)
		if !ok {
			return 0, .Corrupt
		}
	}
	revision = head
	if action != "load" {
		expected := expectation(w) or_return
		if expected != head {
			w.fence = head
			return head, .Conflict
		}
		checkpoint_change(w, action, &cp, items) or_return
		next := encode_checkpoint(cp, w.alloc) or_return
		revision = save_stream(w, key, next, expected) or_return
	}
	put_checkpoint(w, name, revision, cp)
	return revision, .None
}

@(private)
admit_call :: proc(c: ^client.Client, bound, requested, node, version: string) -> (n: Node, st: client.Status) {
	if client.broken(c) {
		return .Set, .Closed
	}
	if len(bound) == 0 || requested != bound || bound != c.workflow || !utf8.valid_string(bound) {
		return .Set, .Denied
	}
	found: bool
	n, found = node_of(node)
	if !found || (len(version) > 0 && version != VERSION_ONE) {
		return .Set, .Invalid
	}
	return n, .None
}

@(private)
run_node :: proc(w: ^Work, n: Node) -> (revision: u64, st: client.Status) {
	switch n {
	case .Set:
		return node_set(w)
	case .Get:
		return node_get(w)
	case .Delete:
		return node_delete(w)
	case .List:
		return node_list(w)
	case .Checkpoint:
		return node_checkpoint(w)
	case .Page:
		return node_page(w)
	}
	return 0, .Invalid
}

// Run one bound workflow node. bound_workflow is the host binding of the
// call and requested_workflow the workflow that asks. They must be the same
// nonempty name as the channel workflow. version is empty or "1". Both JSON
// texts are complete, strict and within one million compact bytes, and
// config_json may be empty. expected, when not zero, pins the revision of a
// KV set or delete and stands in for a missing expectedRevision.
//
// A successful output is the complete compact JSON projection in the caller
// allocator. revision is the stream revision after the call. Nothing is
// returned on failure. Conflict and Overflow keep the status of the owner.
execute :: proc(
	c: ^client.Client,
	bound_workflow, requested_workflow, node, version, input_json, config_json: string,
	expected: u64,
	cancel: ^client.Cancel = nil,
	allocator := context.allocator,
) -> (
	output: string,
	revision: u64,
	status: client.Status,
) {
	n, adm := admit_call(c, bound_workflow, requested_workflow, node, version)
	if adm != .None {
		return "", 0, adm
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	w := Work {
		c        = c,
		cancel   = cancel,
		alloc    = mem.dynamic_arena_allocator(&arena),
		expected = expected,
	}
	w.out = out_make(records.MAX_OUTPUT, w.alloc)
	if st := load_work(&w, input_json, config_json); st != .None {
		return "", 0, st
	}
	rev, st := run_node(&w, n)
	if st == .None {
		st = w.out.fail
	}
	if st == .Conflict || st == .Overflow {
		return "", w.fence, st
	}
	if st != .None {
		return "", 0, st
	}
	text, err := strings.clone(string(w.out.buf[:]), allocator)
	if err != nil {
		return "", 0, .Resource
	}
	return text, rev, .None
}
