package x

import "core:encoding/hex"
import "core:mem"
import "core:slice"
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
	previous: soc.Intent_ID,
	primary: spec.Right,
	related: []Related_Right,
	read_grants, create_grants: []string,
	media_arguments, output_path: string,
	protected_input: spec.File_Ref,
	memory_refs: []spec.File_Ref,
	reconcile, describe_media, protected_graphql: bool,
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
Flag :: enum u8 {Account, Grant, Args, Select, Target, Reader, Reader_Right, Timeout, Correlation, Apply, Confirm, Status, Plan, Origin, Credential, Reconcile, Previous}

@(private)
FLAGS := [Flag]string{
	.Account = "--account", .Grant = "--grant", .Args = "--arguments", .Select = "--select",
	.Target = "--target-account", .Reader = "--reader-account", .Reader_Right = "--reader-grant",
	.Timeout = "--timeout-ms", .Correlation = "--correlation", .Apply = "--apply", .Confirm = "--confirm",
	.Status = "--status", .Plan = "--plan", .Origin = "--origin", .Credential = "--credential", .Reconcile = "--reconcile", .Previous = "--previous",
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
	return parse_input(argv, nil, allocator)
}

@(private)
parse_network :: proc(argv: []string, allocator: mem.Allocator, lowered: spec.Operands = {}) -> (Command, bool) {
	if len(argv) < 5 || len(argv) > 31+2*(MAX_RELATED_RIGHTS+3*MAX_FILE_RIGHTS+1) {return {}, false}
	id := spec.resolve(argv[0])
	row := spec.get(id)
	if !spec.routable(id) {return {}, false}
	args: [Flag]string
	seen: bit_set[Flag]
	related: [MAX_RELATED_RIGHTS]Related_Right
	read, create, paths: [MAX_FILE_RIGHTS]string
	related_count, read_count, create_count, path_count := 0, 0, 0, 0
	output_path := ""
	for i := 1; i < len(argv); i += 1 {
		switch argv[i] {
		case "--related-grant":
			i += 1
			if i == len(argv) || related_count == len(related) {return {}, false}
			name, sep, alias := strings.partition(argv[i], "@")
			right := spec.resolve_right(name)
			entry := Related_Right{right, alias}
			if sep == "" || !auth.valid_name(alias) || right.id == 0 ||
			   slice.contains(related[:related_count], entry) {return {}, false}
			related[related_count] = entry
			related_count += 1
			continue
		case "--read-grant", "--create-grant", "--input", "--output":
			option := argv[i]
			i += 1
			if i == len(argv) {return {}, false}
			switch option {
			case "--read-grant": if !append_input_path(&read, &read_count, argv[i]) {return {}, false}
			case "--create-grant": if !append_input_path(&create, &create_count, argv[i]) {return {}, false}
			case "--input": if !append_input_path(&paths, &path_count, argv[i]) {return {}, false}
			case "--output":
				if output_path != "" || !spec.absolute_input_path(argv[i]) {return {}, false}
				output_path = argv[i]
			}
			continue
		}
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
	if !command_choices(&cmd, origin, credential) {return {}, false}
	if .Status in seen {
		if related_count != 0 || read_count != 0 || create_count != 0 || path_count != 0 || output_path != "" ||
		   cmd.primary != spec.operation_right(id) || (row.effect != .Write && row.effect != .Upload) || (seen - {.Origin, .Credential}) != {.Account, .Grant, .Status} ||
		   !decode_fixed(args[.Status], cmd.approval.id[:]) || cmd.approval.id == {} {return {}, false}
		cmd.verb = .Status
		return cmd, true
	}
	requires_reader := spec.actor_required(id)
	if requires_reader {
		if !auth.valid_name(cmd.reader_account) || cmd.reader_account == cmd.account ||
		   args[.Reader_Right] != "account_me" {return {}, false}
	} else if .Reader in seen || .Reader_Right in seen {
		if !auth.valid_name(cmd.reader_account) || cmd.reader_account == cmd.account ||
		   args[.Reader_Right] != "media.status" {return {}, false}
	}
	if cmd.target != "" && !spec.digits(cmd.target, 19) {return {}, false}
	timeout: u64 = 30000
	if .Timeout in seen {
		valid: bool
		timeout, valid = strconv.parse_u64(args[.Timeout], 10)
		if !valid || timeout > 600000 {return {}, false}
	}
	cmd.operands = lowered
	if lowered.id == .Invalid {
		selected, select_ok := decode_selection(args[.Select])
		if !select_ok {return {}, false}
		cmd.operands = {id = id, select_fields = selected}
	} else if .Args in seen || .Select in seen || lowered.id != id {return {}, false}
	cmd.operands.timeout_ms, cmd.operands.correlation = u32(timeout), args[.Correlation]
	if id == .send_encrypted_chat_message {
		if lowered.id != .Invalid || .Args in seen || path_count != 1 || read_count != 1 || paths[0] != read[0] {
			return {}, false
		}
		cmd.protected_input.path = paths[0]
		cmd.operands.args = spec.arguments(id, {0 = string("synthetic"), 1 = string("synthetic"), 2 = string("YQ==")})
	} else if lowered.id == .Invalid {
		if row.effect == .Write || row.effect == .Upload {
			media_paths, n, media := media_input_paths(id, args[.Args], paths[:path_count], allocator)
			if media {
				// These lexical references are replaced by authorized file descriptions
				// before they can enter a plan or a wire.
				if n != read_count {return {}, false}
				refs: [spec.MAX_ATTACHMENTS]spec.File_Ref
				for path, i in media_paths[:n] {
					if read[i] != path.path {return {}, false}
					refs[i] = {path.path, 1, {0 = 1}}
				}
				vars, attachments, ok := media_decode_arguments(id, args[.Args], refs[:n], allocator)
				if !ok {return {}, false}
				cmd.operands.args, cmd.operands.attachments = vars, attachments
				cmd.media_arguments = args[.Args]
			} else {
				if path_count != 0 {return {}, false}
				decoded, ok := decode_write_arguments(cmd.operands, args[.Args], {}, allocator)
				if !ok {return {}, false}
				cmd.operands = decoded
			}
		} else {
			values, ok := decode_arguments(id, args[.Args], allocator)
			if !ok {return {}, false}
			cmd.operands.args = spec.arguments(id, values)
		}
	}
	if (cmd.operands.attachments != nil || id == .finalize_media_upload && cmd.reader_account != "") &&
	   !requires_reader && args[.Reader_Right] == "media.status" {
		if related_count == len(related) {return {}, false}
		related[related_count] = {spec.secondary_right(.Media_Status), cmd.reader_account}
		related_count += 1
	}
	if related_count > 0 {
		owned, err := slice.clone(related[:related_count], allocator)
		if err != nil {return {}, false}
		cmd.related = owned
	}
	if read_count > 0 {
		owned, err := slice.clone(read[:read_count], allocator)
		if err != nil {return {}, false}
		cmd.read_grants = owned
	}
	if create_count > 0 {
		owned, err := slice.clone(create[:create_count], allocator)
		if err != nil {return {}, false}
		cmd.create_grants = owned
	}
	if lowered.id != .Invalid && read_count > 0 {
		if path_count != 0 && !slice.equal(paths[:path_count], read[:read_count]) {return {}, false}
		cmd.describe_media = true
	}
	cmd.output_path = output_path
	policy, valid := command_operands(cmd.operands)
	if !valid || cmd.primary != spec.primary_right(&policy) {return {}, false}
	if spec.needs_approval(&policy) {
		if .Reconcile in seen {
			if .Plan in seen || .Apply in seen || .Confirm in seen ||
			   !decode_fixed(args[.Reconcile], cmd.approval.id[:]) || cmd.approval.id == {} {
				return {}, false
			}
			cmd.verb = .Apply
		} else if .Plan in seen {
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
	cmd.reconcile = .Reconcile in seen
	if .Previous in seen && (!decode_fixed(args[.Previous], cmd.previous[:]) || cmd.previous == {}) {return {}, false}
	if !command_valid(&cmd) {return {}, false}
	if spec.single_request(id) && cmd.operands.attachments == nil && cmd.protected_input.path == "" {
		host := spec.ORIGIN if cmd.origin == .X else spec.LEGACY_ORIGIN
		wire, built := operation_wire(&cmd, host, "1" if requires_reader else "", allocator)
		if !built {return {}, false}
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


@(private)
command_choices :: proc(cmd: ^Command, origin, credential: Maybe(string)) -> bool {
	cmd.origin, cmd.credential = .X, .Bearer
	choices, allowed := spec.decode_choices(cmd.id, origin, credential)
	if !allowed {return false}
	if choices.origin == .Twitter {cmd.origin = .Twitter}
	switch choices.credential {
	case .Bearer:
	case .OAuth1: cmd.credential = .OAuth1
	case .Application: cmd.credential = .Application
	case .Invalid: return false
	}
	return true
}
