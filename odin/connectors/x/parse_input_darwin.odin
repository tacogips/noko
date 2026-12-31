package x

import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import auth "../auth"
import "spec"

@(private)
append_input_path :: proc(paths: ^[MAX_FILE_RIGHTS]string, used: ^int, path: string) -> bool {
	if !spec.absolute_input_path(path) || used^ == len(paths) || slice.contains(paths[:used^], path) {return false}
	paths[used^] = path
	used^ += 1
	return true
}

// Parse bounded prepared bytes without opening a store or any file.
// The caller retains argv and input for the lifetime of the command.
// Grant slices are copied with the supplied allocator.
parse_input :: proc(argv: []string, input: []u8, a: mem.Allocator) -> (Command, bool) {
	if len(argv) == 0 {return {}, false}
	id := spec.resolve(argv[0])
	if id != .collect && id != .digest {
		if input != nil {return {}, false}
		return parse_network(argv, a)
	}
	if len(argv) < 7 || len(argv) > 31+2*(MAX_RELATED_RIGHTS+2*MAX_FILE_RIGHTS) {return {}, false}
	values: [Flag]string
	seen: bit_set[Flag]
	related: [MAX_RELATED_RIGHTS]Related_Right
	read, create: [MAX_FILE_RIGHTS]string
	related_count, read_count, create_count := 0, 0, 0
	for i := 1; i < len(argv); i += 1 {
		switch argv[i] {
		case "--related-grant":
			i += 1
			if i == len(argv) || related_count == len(related) {return {}, false}
			name, sep, alias := strings.partition(argv[i], "@")
			right := spec.resolve_right(name)
			entry := Related_Right{right, alias}
			if sep == "" || right.id == 0 || !auth.valid_name(alias) ||
			   slice.contains(related[:related_count], entry) {return {}, false}
			related[related_count] = entry
			related_count += 1
			continue
		case "--read-grant", "--create-grant":
			is_read := argv[i] == "--read-grant"
			i += 1
			if i == len(argv) {return {}, false}
			if is_read {
				if !append_input_path(&read, &read_count, argv[i]) {return {}, false}
			} else if !append_input_path(&create, &create_count, argv[i]) {return {}, false}
			continue
		}
		found := false
		for flag in ([?]Flag{.Account, .Grant, .Args, .Select, .Timeout, .Correlation, .Plan, .Apply, .Confirm, .Status, .Origin, .Credential, .Target}) {
			if argv[i] != FLAGS[flag] {continue}
			if flag in seen {return {}, false}
			found = true
			seen += {flag}
			if flag != .Plan {
				i += 1
				if i == len(argv) || argv[i] == "" {return {}, false}
				values[flag] = argv[i]
			}
			break
		}
		if !found {return {}, false}
	}

	// Finish grammar and the supplied primary syntax before looking at input.
	account := values[.Account]
	primary := spec.resolve_right(values[.Grant])
	selected, selected_ok := decode_selection(values[.Select])
	if !auth.valid_name(account) || primary != spec.operation_right(id) {return {}, false}
	timeout: u64 = 30000
	if .Timeout in seen {
		if id == .digest {return {}, false}
		ok: bool
		timeout, ok = strconv.parse_u64(values[.Timeout], 10)
		if !ok || timeout == 0 || timeout > 600000 {return {}, false}
	}
	cmd := Command{id = id, account = account, primary = primary, target = values[.Target]}
	if id == .collect {
		origin, credential: Maybe(string)
		if .Origin in seen {origin = values[.Origin]}
		if .Credential in seen {credential = values[.Credential]}
		if !command_choices(&cmd, origin, credential) || (cmd.target != "" && !spec.digits(cmd.target, 19)) {return {}, false}
	} else if .Origin in seen || .Credential in seen || .Target in seen {return {}, false}
	if .Status in seen {
		if input != nil || seen - {.Origin, .Credential} != {.Account, .Grant, .Status} ||
		   !decode_fixed(values[.Status], cmd.approval.id[:]) || cmd.approval.id == {} || create_count != 0 {
			return {}, false
		}
		cmd.verb = .Status
	} else if !selected_ok || selected.count != 1 || selected.fields[0] != "payload" {
		return {}, false
	}
	if cmd.verb == .Status {
		// The authoritative stored local receipt determines the mode.
	} else if .Plan in seen {
		if .Apply in seen || .Confirm in seen {return {}, false}
		cmd.verb = .Plan
	} else if .Apply in seen || .Confirm in seen {
		approval, ok := workflow_approval(values[.Apply], values[.Confirm])
		if !ok {return {}, false}
		cmd.verb, cmd.approval = .Apply, approval
	} else {
		cmd.verb = .Read
	}

	if cmd.verb != .Status {
		config, ok := decode_local_arguments(id, values[.Args], input, a)
		if !ok {return {}, false}
		cmd.operands = {id = id, args = spec.arguments(id, {}), select_fields = selected, local = config,
			timeout_ms = u32(timeout), correlation = values[.Correlation]}
		if spec.validate(id, cmd.operands) != .Extended || spec.needs_approval(&cmd.operands) != (cmd.verb != .Read) {
			return {}, false
		}
		// Match lexical account/right coordinates. The local and collection
		// owners still verify semantic options and exact private resources.
		needed, valid := spec.rights_for(&cmd.operands)
		if !valid || related_count != int(needed.count) {return {}, false}
		for right in needed.related[:needed.count] {
			if !slice.contains(related[:related_count], Related_Right{right, account}) {return {}, false}
		}
		pinned_files := 0
		if ref, pinned := config.source.(spec.File_Ref); pinned {
			if read_count == 0 || read[0] != ref.path {return {}, false}
			pinned_files = 1
		}
		if id == .digest {
			action := config.mode.(spec.Digest_Action)
			if action != .Read_State && action != .Persist_State && (read_count != pinned_files || create_count != 0) {return {}, false}
			if action == .Read_State && (read_count != pinned_files+1 || create_count != 0) {return {}, false}
			if action == .Persist_State && (read_count != pinned_files+1 || create_count != 1 ||
			   read[pinned_files] != create[0]) {return {}, false}
		} else {
			mode := config.mode.(spec.Collect_Input_Mode)
			caches := int(mode.user_cache)+int(mode.usage_cache)
			if read_count != pinned_files+caches || create_count != caches {return {}, false}
			for path, i in create[:caches] {if path != read[pinned_files+i] {return {}, false}}
		}
	} else if id == .digest && (related_count != 1 ||
	          related[0] != (Related_Right{spec.secondary_right(.Digest_Persist_State), account}) ||
	          read_count != 1) {
		return {}, false
	}

	published := false
	defer if !published {
		delete(cmd.related, a)
		delete(cmd.read_grants, a)
		delete(cmd.create_grants, a)
	}
	if related_count != 0 {
		cloned, failure := slice.clone(related[:related_count], a)
		if failure != nil {return {}, false}
		cmd.related = cloned
	}
	if read_count != 0 {
		cloned, failure := slice.clone(read[:read_count], a)
		if failure != nil {return {}, false}
		cmd.read_grants = cloned
	}
	if create_count != 0 {
		cloned, failure := slice.clone(create[:create_count], a)
		if failure != nil {return {}, false}
		cmd.create_grants = cloned
	}
	published = true
	return cmd, true
}
