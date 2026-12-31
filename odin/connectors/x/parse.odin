package x

import "core:encoding/hex"
import "core:mem"
import "core:strconv"
import "core:strings"
import auth "../auth"
import soc "../soceffects"
import sa "../socialauth"
import "spec"

Verb :: enum u8 {Invalid, Read, Plan, Apply, Status}

Command :: struct {
	verb: Verb,
	id: spec.ID,
	account, reader_account, target: string,
	origin: sa.Origin,
	credential: sa.Credential_Kind,
	operands: spec.Operands,
	approval: soc.Approval,
	primary: spec.Right,
	related: []Related_Right,
	read_grants, create_grants: []string,
}

// Canonical GraphQL argument names are used in the checked JSON object.
// The command-line alias never becomes an operation or grant.
decode_arguments :: proc(id: spec.ID, arguments_text: string, allocator: mem.Allocator) -> ([spec.MAX_ARGS]spec.Value, bool) {
	row := spec.get(id)
	if row.id == .Invalid {return {}, false}
	if arguments_text == "" {return {}, true}
	root, parsed := decode_input_json(arguments_text, allocator)
	if !parsed || root.kind != .Object || len(root.items) > len(row.parameters) {return {}, false}
	values: [spec.MAX_ARGS]spec.Value
	for key, i in root.keys {
		index := spec.parameter_index(id, key)
		if index < 0 || index >= len(values) {return {}, false}
		kind := row.parameters[index].kind
		node := root.items[i]
		switch kind {
		case .Bool:
			if node.kind != .Bool {return {}, false}
			values[index] = node.flag
		case .Int:
			n, ok := strconv.parse_u64(node.text, 10)
			if node.kind != .Number || !ok {return {}, false}
			values[index] = n
		case .IDs:
			if node.kind != .Array || len(node.items) < 1 || len(node.items) > 100 {return {}, false}
			list, err := make([]string, len(node.items), allocator)
			if err != nil {return {}, false}
			for item, number in node.items {
				if item.kind != .String {return {}, false}
				list[number] = item.text
			}
			values[index] = list
		case .JSON:
			if node.kind != .String || preflight_input_json(node.text, allocator) != .Valid {return {}, false}
			values[index] = spec.Raw_JSON(node.text)
		case .Text, .ID, .Path, .Conversation, .Cursor:
			if node.kind != .String {return {}, false}
			values[index] = node.text
		case .File, .Local_Input, .Attachments, .Invalid:
			return {}, false
		}
	}
	return values, true
}

decode_selection :: proc(text: string) -> (spec.Selection, bool) {
	select_fields: spec.Selection
	if text == "" || len(text) > 4096 {return {}, false}
	for rest := text; true; {
		field, sep, tail := strings.partition(rest, ",")
		if field == "" || int(select_fields.count) == len(select_fields.fields) {return {}, false}
		select_fields.fields[select_fields.count] = field
		select_fields.count += 1
		if sep == "" {break}
		rest = tail
	}
	return select_fields, true
}

@(private)
Flag :: enum u8 {Account, Grant, Args, Select, Target, Reader, Reader_Right, Timeout, Correlation, Apply, Confirm, Status, Plan, Origin, Credential}

@(private)
FLAGS := [Flag]string{
	.Account = "--account", .Grant = "--grant", .Args = "--arguments", .Select = "--select",
	.Target = "--target-account", .Reader = "--reader-account", .Reader_Right = "--reader-grant",
	.Timeout = "--timeout-ms", .Correlation = "--correlation", .Apply = "--apply", .Confirm = "--confirm",
	.Status = "--status", .Plan = "--plan", .Origin = "--origin", .Credential = "--credential",
}

@(private)
decode_fixed :: proc(text: string, bytes: []u8) -> bool {
	if len(text) != 2 * len(bytes) {return false}
	for c in transmute([]u8)text {
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	_, ok := hex.decode_into_buffer(transmute([]u8)text, bytes)
	return ok
}

// Grammar and the exact grant are checked before credential or journal I/O.
parse :: proc(argv: []string, allocator: mem.Allocator) -> (Command, bool) {
	if len(argv) < 5 || len(argv) > 31 {return {}, false}
	id := spec.resolve(argv[0])
	row := spec.get(id)
	if !spec.routable(id) {return {}, false}
	args: [Flag]string
	seen: bit_set[Flag]
	for i := 1; i < len(argv); i += 1 {
		found := false
		for spelling, flag in FLAGS {
			if argv[i] != spelling {continue}
			if flag in seen {return {}, false}
			found = true
			seen += {flag}
			if flag != .Plan {
				i += 1
				if i == len(argv) || argv[i] == "" {return {}, false}
				args[flag] = argv[i]
			}
			break
		}
		if !found {return {}, false}
	}
	if !auth.valid_name(args[.Account]) || args[.Grant] == "" {return {}, false}
	cmd := Command{id = id, account = args[.Account], reader_account = args[.Reader], target = args[.Target],
		origin = .X, credential = .Bearer}
	cmd.primary = spec.resolve_right(args[.Grant])
	origin, credential: Maybe(string)
	if .Origin in seen {origin = args[.Origin]}
	if .Credential in seen {credential = args[.Credential]}
	choices, allowed := spec.decode_choices(id, origin, credential)
	if !allowed {return {}, false}
	if choices.origin == .Twitter {cmd.origin = .Twitter}
	switch choices.credential {
	case .Bearer:
	case .OAuth1: cmd.credential = .OAuth1
	case .Application: cmd.credential = .Application
	case .Invalid: return {}, false
	}
	if .Status in seen {
		if cmd.primary != spec.operation_right(id) || row.effect != .Write || (seen - {.Origin, .Credential}) != {.Account, .Grant, .Status} ||
		   !decode_fixed(args[.Status], cmd.approval.id[:]) || cmd.approval.id == {} {return {}, false}
		cmd.verb = .Status
		return cmd, true
	}
	requires_reader := spec.actor_required(id)
	if requires_reader {
		if !auth.valid_name(cmd.reader_account) || cmd.reader_account == cmd.account ||
		   args[.Reader_Right] != "account_me" {return {}, false}
	} else if .Reader in seen || .Reader_Right in seen {return {}, false}
	if cmd.target != "" && !spec.digits(cmd.target, 19) {return {}, false}
	timeout: u64 = 30000
	if .Timeout in seen {
		valid: bool
		timeout, valid = strconv.parse_u64(args[.Timeout], 10)
		if !valid || timeout > 600000 {return {}, false}
	}
	values, args_ok := decode_arguments(id, args[.Args], allocator)
	selected, select_ok := decode_selection(args[.Select])
	if !args_ok || !select_ok {return {}, false}
	cmd.operands = {id = id, args = spec.arguments(id, values), select_fields = selected, timeout_ms = u32(timeout), correlation = args[.Correlation]}
	if !spec.v1_operands(&cmd.operands) || cmd.primary != spec.primary_right(&cmd.operands) {return {}, false}
	if spec.needs_approval(&cmd.operands) {
		if .Plan in seen {
			if .Apply in seen || .Confirm in seen {return {}, false}
			cmd.verb = .Plan
		} else {
			if !decode_fixed(args[.Apply], cmd.approval.id[:]) || cmd.approval.id == {} ||
			   !decode_fixed(args[.Confirm], cmd.approval.confirm[:]) || cmd.approval.confirm == {} {return {}, false}
			cmd.verb = .Apply
		}
	} else {
		if .Plan in seen || .Apply in seen || .Confirm in seen || .Correlation in seen {return {}, false}
		cmd.verb = .Read
	}
	if spec.single_request(id) {
		host := spec.ORIGIN if cmd.origin == .X else spec.LEGACY_ORIGIN
		wire, valid := build_wire(cmd.operands, host, "1" if requires_reader else "", allocator)
		if !valid {return {}, false}
		if _, sealed := soc.wire_digest(&wire); !sealed {return {}, false}
	}
	return cmd, true
}

// Build the parsed approval coordinates supplied by the saved host. The
// journal authenticates their stored timestamps when the caller uses them.
workflow_approval :: proc(id, confirm: string) -> (soc.Approval, bool) {
	approval: soc.Approval
	if !decode_fixed(id, approval.id[:]) || !decode_fixed(confirm, approval.confirm[:]) ||
	   approval.id == {} || approval.confirm == {} {return {}, false}
	return approval, true
}
