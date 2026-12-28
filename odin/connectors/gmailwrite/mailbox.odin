// Argument validation and wire planning for the dedicated mailbox command.
package connector_gmailwrite

import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import gmail "../gmail"
import registry "../registry"

MAILBOX_FAMILY :: "gmail-mailbox"
MAILBOX_HOST :: "gmail.googleapis.com"
MAILBOX_MODIFY_SCOPE :: "https://www.googleapis.com/auth/gmail.modify"
MAILBOX_DELETE_SCOPE :: "https://mail.google.com/"

Mailbox_Operation :: enum u8 {
	Invalid,
	Modify_Message_Labels,
	Modify_Thread_Labels,
	Batch_Modify_Message_Labels,
	Trash_Message,
	Untrash_Message,
	Trash_Thread,
	Untrash_Thread,
	Delete_Message,
	Delete_Thread,
	Batch_Delete_Messages,
	Create_Label,
	Update_Label,
	Delete_Label,
}

@(private)
Mailbox_Grant :: enum { None, Modify, Delete, Labels }

@(private)
Mailbox_Shape :: enum { Single, Batch, Delta, Batch_Delta, Label }

@(private)
Mailbox_Verb :: enum { Post, Patch, Delete }

@(private)
Mailbox_Row :: struct {
	word, registry_id: string,
	grant: Mailbox_Grant,
	shape: Mailbox_Shape,
	verb: Mailbox_Verb,
	prefix, suffix: string,
	null_reply: bool,
}

@(private)
MAILBOX_ROWS := #partial [Mailbox_Operation]Mailbox_Row {
	.Modify_Message_Labels = {"modify-message-labels", "modify_message_labels", .Modify, .Delta, .Post, "messages/", "/modify", false},
	.Modify_Thread_Labels = {"modify-thread-labels", "modify_thread_labels", .Modify, .Delta, .Post, "threads/", "/modify", false},
	.Batch_Modify_Message_Labels = {"batch-modify-message-labels", "batch_modify_message_labels", .Modify, .Batch_Delta, .Post, "messages/batchModify", "", true},
	.Trash_Message = {"trash-message", "trash_message", .Modify, .Single, .Post, "messages/", "/trash", false},
	.Untrash_Message = {"untrash-message", "untrash_message", .Modify, .Single, .Post, "messages/", "/untrash", false},
	.Trash_Thread = {"trash-thread", "trash_thread", .Modify, .Single, .Post, "threads/", "/trash", false},
	.Untrash_Thread = {"untrash-thread", "untrash_thread", .Modify, .Single, .Post, "threads/", "/untrash", false},
	.Delete_Message = {"delete-message", "delete_message", .Delete, .Single, .Delete, "messages/", "", true},
	.Delete_Thread = {"delete-thread", "delete_thread", .Delete, .Single, .Delete, "threads/", "", true},
	.Batch_Delete_Messages = {"batch-delete-messages", "batch_delete_messages", .Delete, .Batch, .Post, "messages/batchDelete", "", true},
	.Create_Label = {"create-label", "create_label", .Labels, .Label, .Post, "labels", "", false},
	.Update_Label = {"update-label", "update_label", .Labels, .Label, .Patch, "labels/", "", false},
	.Delete_Label = {"delete-label", "delete_label", .Labels, .Single, .Delete, "labels/", "", true},
}

@(private)
Mailbox_Id :: struct {id: string}
@(private)
Mailbox_Batch :: struct {ids: []string}
@(private)
Mailbox_Delta :: struct {id: string, add, remove: []string}
@(private)
Mailbox_Batch_Delta :: struct {ids, add, remove: []string}
@(private)
Mailbox_Label :: struct {id, object: string}
@(private)
Mailbox_Payload :: union {Mailbox_Id, Mailbox_Batch, Mailbox_Delta, Mailbox_Batch_Delta, Mailbox_Label}

@(private)
Mailbox_Request :: struct {
	op: Mailbox_Operation,
	account: string,
	payload: Mailbox_Payload,
}

@(private)
Mailbox_Option :: enum { Account, Id, Ids, Add, Remove, Label, Confirm }

@(private)
MAILBOX_OPTIONS := [Mailbox_Option]string{
	.Account = "--account", .Id = "--id", .Ids = "--ids", .Add = "--add",
	.Remove = "--remove", .Label = "--label", .Confirm = "--confirm",
}

@(private)
MAILBOX_GRANTS := #partial [Mailbox_Grant]string{
	.Modify = "--allow-modify", .Delete = "--allow-delete", .Labels = "--allow-labels",
}

@(private)
Mailbox_Lists :: struct {
	ids: [1000]string,
	add, remove: [100]string,
}

@(private)
mailbox_list :: proc(text: string, items: []string) -> ([]string, bool) {
	i := 0
	rest := text
	for {
		comma := strings.index_byte(rest, ',')
		id := rest[:comma] if comma >= 0 else rest
		if i == len(items) || !gmail.valid_id(id) {return nil, false}
		for before in items[:i] {
			if before == id {return nil, false}
		}
		items[i] = id
		i += 1
		if comma < 0 {return items[:i], true}
		rest = rest[comma + 1:]
	}
}

@(private)
mailbox_system_label :: proc(id: string) -> bool {
	if strings.has_prefix(id, "CATEGORY_") {return true}
	switch id {
	case "INBOX", "SPAM", "TRASH", "UNREAD", "STARRED", "IMPORTANT", "SENT", "DRAFT", "CHAT", "ALL_MAIL":
		return true
	}
	return false
}

// The core parser can retry an initial map allocation. Latch any real
// allocation refusal so parsing under resource pressure fails closed.
@(private)
Mailbox_JSON_Memory :: struct {
	backing: mem.Allocator,
	failed: bool,
}

@(private)
mailbox_json_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	memory := (^Mailbox_JSON_Memory)(data)
	bytes, err := memory.backing.procedure(memory.backing.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if err != nil && err != .Mode_Not_Implemented {memory.failed = true}
	}
	return bytes, err
}

@(private)
Mailbox_Object :: struct {
	id, name: string,
	has_id, id_is_string: bool,
}

// Only scalars are borrowed from the caller's arena.
@(private)
mailbox_object :: proc(text: string, allocator: mem.Allocator) -> (Mailbox_Object, gmail.Status) {
	if len(text) == 0 || len(text) > MAX_ANSWER || !utf8.valid_string(text) ||
	   strings.has_prefix(text, "\ufeff") || strings.index_byte(text, 0) >= 0 {
		return {}, .Invalid
	}
	// The pinned parser checks duplicate decoded keys at every depth.
	value, failure := json.parse(text, .JSON, false, allocator)
	if failure == .Out_Of_Memory || failure == .Invalid_Allocator {return {}, .Storage}
	object, ok := value.(json.Object)
	if failure != .None || !ok {return {}, .Invalid}
	id, has_id, id_is_string := gmail.optional_string(object, "id")
	name, _ := gmail.string_field(object, "name")
	return {id, name, has_id, id_is_string}, .Ok
}

// Borrows arguments and the caller's local lists until planning finishes.
@(private)
mailbox_parse :: proc(args: []string, default_account: string, valid_account: Mailbox_Account_Check, lists: ^Mailbox_Lists, allocator: mem.Allocator) -> (Mailbox_Request, gmail.Status) {
	if len(args) < 2 || args[0] != "mailbox" {return {}, .Denied}
	op := Mailbox_Operation.Invalid
	for word, candidate in MAILBOX_ROWS {
		if candidate != .Invalid && word.word == args[1] {op = candidate; break}
	}
	if op == .Invalid {return {}, .Denied}

	row := MAILBOX_ROWS[op]
	allowed := bit_set[Mailbox_Option]{.Account, .Confirm}
	required: bit_set[Mailbox_Option]
	switch row.shape {
	case .Single: required = {.Id}
	case .Batch: required = {.Ids}
	case .Delta: required, allowed = {.Id}, allowed | {.Add, .Remove}
	case .Batch_Delta: required, allowed = {.Ids}, allowed | {.Add, .Remove}
	case .Label: required = {.Label} if op == .Create_Label else {.Label, .Id}
	}
	allowed += required
	options: [Mailbox_Option]string
	options[.Account] = default_account
	seen: bit_set[Mailbox_Option]
	grants: bit_set[Mailbox_Grant]
	for i := 2; i < len(args); {
		word := args[i]
		i += 1
		grant := Mailbox_Grant.None
		for flag, candidate in MAILBOX_GRANTS {
			if candidate != .None && word == flag {grant = candidate; break}
		}
		if grant != .None {
			if grant in grants {return {}, .Invalid}
			grants += {grant}
			continue
		}
		matched := false
		for flag, option in MAILBOX_OPTIONS {
			if word != flag {continue}
			if option not_in allowed || option in seen || i >= len(args) {
				return {}, .Invalid
			}
			options[option] = args[i]
			seen += {option}
			i += 1
			matched = true
			break
		}
		if !matched {return {}, .Invalid}
	}
	if required & seen != required || !valid_account(options[.Account]) {return {}, .Invalid}

	id := options[.Id]
	if .Id in seen && !gmail.valid_id(id) {return {}, .Invalid}
	if (op == .Update_Label || op == .Delete_Label) && mailbox_system_label(id) {return {}, .Invalid}
	target := id
	ids, add, remove: []string
	if .Ids in seen {
		target = options[.Ids]
		items, ok := mailbox_list(target, lists.ids[:])
		if !ok {return {}, .Invalid}
		ids = items
	}
	if .Add in seen {
		items, ok := mailbox_list(options[.Add], lists.add[:])
		if !ok {return {}, .Invalid}
		add = items
	}
	if .Remove in seen {
		items, ok := mailbox_list(options[.Remove], lists.remove[:])
		if !ok {return {}, .Invalid}
		remove = items
	}
	for one in add {
		for other in remove {
			if one == other {return {}, .Invalid}
		}
	}

	payload: Mailbox_Payload
	switch row.shape {
	case .Single: payload = Mailbox_Id{id}
	case .Batch: payload = Mailbox_Batch{ids}
	case .Delta: payload = Mailbox_Delta{id, add, remove}
	case .Batch_Delta: payload = Mailbox_Batch_Delta{ids, add, remove}
	case .Label:
		object, st := mailbox_object(options[.Label], allocator)
		if st != .Ok {return {}, st}
		if !object.id_is_string || (object.has_id && (op == .Create_Label || object.id != id)) {
			return {}, .Invalid
		}
		if op == .Create_Label {
			if object.name == "" {return {}, .Invalid}
			target = object.name
		}
		payload = Mailbox_Label{id, options[.Label]}
	}
	if grants != (bit_set[Mailbox_Grant]{row.grant}) || .Confirm not_in seen || options[.Confirm] != target {
		return {}, .Denied
	}
	return {op, options[.Account], payload}, .Ok
}

// Produced only by mailbox_prepare. Borrows account, id and label JSON from
// argv. Owns url and, for list bodies, storage. Do not copy a live plan.
Mailbox_Prepared :: struct {
	account: string,
	plan: Mailbox_Plan,
}

@(private)
Mailbox_Plan :: struct {
	op: Mailbox_Operation,
	id, url, body: string,
	storage: []u8,
	allocator: mem.Allocator,
}

mailbox_destroy :: proc(p: ^Mailbox_Prepared) {
	if p.plan.url != "" {delete(p.plan.url, p.plan.allocator)}
	if p.plan.storage != nil {delete(p.plan.storage, p.plan.allocator)}
	p^ = {}
}

mailbox_scope :: proc(p: ^Mailbox_Prepared) -> string {
	grant := MAILBOX_ROWS[p.plan.op].grant
	if grant == .None {return ""}
	return MAILBOX_DELETE_SCOPE if grant == .Delete else MAILBOX_MODIFY_SCOPE
}

mailbox_registry_ok :: proc(p: ^Mailbox_Prepared) -> bool {
	if p.plan.op == .Invalid {return false}
	f, found := registry.find(MAILBOX_FAMILY)
	if !found || f.any_host || f.local || f.configured_host ||
	   len(f.hosts) != 1 || f.hosts[0] != MAILBOX_HOST ||
	   len(f.credential_hosts) != 1 || f.credential_hosts[0] != MAILBOX_HOST ||
	   f.credential_header != "Authorization" || f.credential_prefix != "Bearer " {return false}
	row := MAILBOX_ROWS[p.plan.op]
	effect := registry.Effect.Delete if row.grant == .Delete || p.plan.op == .Delete_Label else registry.Effect.Write
	for operation in f.operations {
		if operation.id == row.registry_id {
			return operation.scope == mailbox_scope(p) && operation.effect == effect
		}
	}
	return false
}

@(private)
MAILBOX_IDS :: "\"ids\":["
@(private)
MAILBOX_ADD :: "\"addLabelIds\":["
@(private)
MAILBOX_REMOVE :: "\"removeLabelIds\":["

// All list elements are bounded and their alphabet needs no JSON escaping.
@(private)
mailbox_array_size :: proc(ids: []string) -> (size: int) {
	for id, i in ids {size += len(id) + 2 + int(i != 0)}
	return size + 1
}

@(private)
mailbox_array :: proc(out: ^strings.Builder, key: string, ids: []string) {
	strings.write_string(out, key)
	for id, i in ids {
		if i > 0 {strings.write_byte(out, ',')}
		strings.write_byte(out, '"')
		strings.write_string(out, id)
		strings.write_byte(out, '"')
	}
	strings.write_byte(out, ']')
}

@(private)
mailbox_plan :: proc(req: Mailbox_Request, allocator: mem.Allocator, p: ^Mailbox_Prepared) -> gmail.Status {
	row := MAILBOX_ROWS[req.op]
	id, label: string
	ids, add, remove: []string
	switch data in req.payload {
	case Mailbox_Id: id = data.id
	case Mailbox_Batch: ids = data.ids
	case Mailbox_Delta: id, add, remove = data.id, data.add, data.remove
	case Mailbox_Batch_Delta: ids, add, remove = data.ids, data.add, data.remove
	case Mailbox_Label: id, label = data.id, data.object
	}

	url, url_err := strings.concatenate({"https://" + MAILBOX_HOST + gmail.API_PREFIX, row.prefix, id, row.suffix}, allocator)
	if url_err != nil {return .Storage}
	p^ = {account = req.account, plan = {op = req.op, id = id, url = url, body = label, allocator = allocator}}
	if row.shape == .Single || row.shape == .Label {return .Ok}

	has_ids := row.shape != .Delta
	has_delta := row.shape != .Batch
	size := 2 // braces
	if has_ids {size += len(MAILBOX_IDS) + mailbox_array_size(ids)}
	if has_delta {size += len(MAILBOX_ADD) + mailbox_array_size(add) + 1 + len(MAILBOX_REMOVE) + mailbox_array_size(remove)}
	if has_ids && has_delta {size += 1}
	body, body_err := make([]u8, size, allocator)
	if body_err != nil {mailbox_destroy(p); return .Storage}
	p.plan.storage = body
	b := strings.builder_from_bytes(body)
	strings.write_byte(&b, '{')
	if has_delta {
		mailbox_array(&b, MAILBOX_ADD, add)
		strings.write_byte(&b, ',')
		mailbox_array(&b, MAILBOX_REMOVE, remove)
	}
	if has_ids && has_delta {strings.write_byte(&b, ',')}
	if has_ids {mailbox_array(&b, MAILBOX_IDS, ids)}
	strings.write_byte(&b, '}')
	if strings.builder_len(b) != size {mailbox_destroy(p); return .Storage}
	p.plan.body = string(body)
	return .Ok
}

Mailbox_Account_Check :: proc "contextless" (string) -> bool

// Fills an empty owner before any credential access.
mailbox_prepare :: proc(args: []string, default_account: string, valid_account: Mailbox_Account_Check, p: ^Mailbox_Prepared, allocator := context.allocator) -> gmail.Status {
	lists: Mailbox_Lists
	memory := Mailbox_JSON_Memory{backing = allocator}
	checked := mem.Allocator{mailbox_json_allocate, &memory}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, checked, checked)
	req, st := mailbox_parse(args, default_account, valid_account, &lists, mem.dynamic_arena_allocator(&scratch))
	// req borrows only argv and lists. Discard JSON scratch before planning.
	mem.dynamic_arena_destroy(&scratch)
	if memory.failed {return .Storage}
	if st != .Ok {return st}
	return mailbox_plan(req, allocator, p)
}
