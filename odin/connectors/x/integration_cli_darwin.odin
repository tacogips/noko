package x

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"
import auth "../auth"
import "spec"

CLI_Invocation :: struct {
	command: Command,
	reader: bool,
	reader_call: Reader_Invocation,
	pretty: bool,
	unsupported: bool,
}

// Scan an input-consuming route before its bounded stdin read. Returns
// the byte ceiling, zero for argv-only, or a refusal.
cli_input_limit :: proc(args: []string) -> (int, bool) {
	if len(args) == 0 {return 0, false}
	id := spec.resolve(args[0])
	if args[0] != "sdk-query" && id != .collect && id != .digest {return 0, true}
	if len(args) > 31+2*(MAX_RELATED_RIGHTS+2*MAX_FILE_RIGHTS)+3 {return 0, false}
	account, grant, inline, status := "", "", false, false
	core_seen: bit_set[Flag]
	format_seen: bit_set[Reader_Flag]
	related: [MAX_RELATED_RIGHTS]Related_Right
	read, create: [MAX_FILE_RIGHTS]string
	related_count, read_count, create_count := 0, 0, 0
	for i := 1; i < len(args); i += 1 {
		flag := args[i]
		if flag == "--json" || flag == "--pretty" {
			key := Reader_Flag.JSON if flag == "--json" else .Pretty
			if key in format_seen {return 0, false}
			format_seen += {key}
			continue
		}
		if flag == "--retry" {
			if id == .digest || .Retry in format_seen || i+1 == len(args) {return 0, false}
			format_seen += {.Retry}
			i += 1
			if _, valid := reader_decimal(args[i], 0, 0); !valid {return 0, false}
			continue
		}
		matched := false
		for spelling, key in FLAGS {
			if spelling != flag {continue}
			if key in core_seen || key == .Reader || key == .Reader_Right || key == .Reconcile || key == .Previous {return 0, false}
			core_seen += {key}
			matched = true
			if key == .Plan {break}
			i += 1
			if i == len(args) || args[i] == "" || strings.has_prefix(args[i], "--") {return 0, false}
			#partial switch key {
			case .Account: account = args[i]
			case .Grant: grant = args[i]
			case .Args: inline = true
						case .Select: if args[i] != "payload" {return 0, false}
			case .Timeout:
				if id == .digest {return 0, false}
				if _, valid := reader_decimal(args[i], 1, 600_000); !valid {return 0, false}
			case .Apply, .Confirm, .Status:
				if key == .Status {status = true}
				width := 16 if key != .Confirm else 32
				buf: [32]u8
				if !decode_fixed(args[i], buf[:width]) || buf == {} {return 0, false}
			}
			break
		}
		if matched {continue}
		i += 1
		if i == len(args) || args[i] == "" {return 0, false}
		switch flag {
		case "--related-grant":
			name, separator, alias := strings.partition(args[i], "@")
			right := spec.resolve_right(name)
			entry := Related_Right{right, alias}
			if separator == "" || !auth.valid_name(alias) || right.id == 0 || related_count == len(related) {
				return 0, false
			}
			for previous in related[:related_count] {if previous == entry {return 0, false}}
			related[related_count] = entry
			related_count += 1
		case "--read-grant": if !append_input_path(&read, &read_count, args[i]) {return 0, false}
		case "--create-grant": if !append_input_path(&create, &create_count, args[i]) {return 0, false}
		case: return 0, false
		}
	}
	if !auth.valid_name(account) {return 0, false}
	if args[0] == "sdk-query" {
		granted_id := spec.resolve(grant)
		if !spec.routable(granted_id) || spec.get(granted_id).effect != .Read || inline || status {return 0, false}
		allowed: bit_set[Reader_Flag] = {.Account, .Grant, .Origin, .Credential, .Target, .JSON, .Pretty, .Retry, .Timeout}
		filtered, count, _, _, valid := cli_memory_flags(args, 1)
		if !valid {return 0, false}
		values, _, ok := reader_flags(filtered[1:count], allowed)
		if !ok {return 0, false}
		if values[.Retry] != "" {
			if _, retry_valid := reader_decimal(values[.Retry], 0, 0); !retry_valid {return 0, false}
		}
		return READER_SDK_BYTES, true
	}
	if grant != spec.operation_right(id).name || (!status && .Select not_in core_seen) ||
	   (.Apply in core_seen) != (.Confirm in core_seen) ||
	   (.Plan in core_seen && .Apply in core_seen) {return 0, false}
	if status && (core_seen - {.Origin, .Credential}) != {.Account, .Grant, .Status} {return 0, false}
	if id == .digest && (related_count != 1 || related[0].right.id < 11 || related[0].right.id > 15 ||
	   .Origin in core_seen || .Credential in core_seen || .Target in core_seen) {return 0, false}
	for entry in related[:related_count] {if entry.account != account {return 0, false}}
	return 0 if inline || status else spec.MAX_LOCAL_INPUT, true
}

cli_parse :: proc(args: []string, input: []u8, a: mem.Allocator) -> (CLI_Invocation, bool) {
	if len(args) == 0 {return {}, false}
	switch args[0] {
	case "sdk-query", "stream", "graphql":
		start := 3 if args[0] == "graphql" else (2 if args[0] == "stream" else 1)
		if len(args) >= start {
			filtered, count, grant, paths, cleaned := cli_memory_flags(args, start)
			if cleaned {
				if parsed, ok := reader_parse(filtered[:count], input, a); ok {
					if !cli_add_memory(&parsed.command, grant, paths, a) {return {}, false}
					return {command = parsed.command, reader = true, reader_call = parsed}, true
				}
			}
		}
		if args[0] != "graphql" || len(args) < 3 || args[1] != "query" || input != nil {return {}, false}
		flags, n, pretty, ok := cli_compatibility_flags(args[3:], true, false)
		if !ok {return {}, false}
		if strings.has_prefix(args[2], "@") {
			path := args[2][1:]
			if !spec.absolute_input_path(path) || n+4 > len(flags) {return {}, false}
			flags[0] = spec.get(.send_encrypted_chat_message).name
			selection := "ok"
			for i := 1; i < n; i += 1 {
				if flags[i] == "--plan" {continue}
				if flags[i] == "--output" {selection = "ok,payload"}
				i += 1
			}
			n += copy(flags[n:], {"--input", path, "--select", selection})
			cmd, parsed := parse_network(flags[:n], a)
			cmd.protected_graphql = true
			return {command = cmd, pretty = pretty}, parsed
		}
		refs: [spec.MAX_ATTACHMENTS]spec.File_Ref
		count := 0
		for i := 1; i < n; i += 1 {
			if flags[i] == "--plan" {continue}
			if i+1 == n {return {}, false}
			if flags[i] == "--read-grant" {
				if count == len(refs) || !spec.absolute_input_path(flags[i+1]) {return {}, false}
				refs[count] = {flags[i+1], 1, {0 = 1}}
				count += 1
			}
			i += 1
		}
		o, diagnostic := lower_write_input(args[2], {files = refs[:count]}, a)
		if diagnostic != .Valid {return {unsupported = diagnostic == .Unsupported}, false}
		flags[0] = spec.get(o.id).name
		cmd, parsed := parse_network(flags[:n], a, o)
		return {command = cmd, pretty = pretty}, parsed
	case:
		id := spec.resolve(args[0])
		if id == .collect || id == .digest {
			flags, n, pretty, ok := cli_compatibility_flags(args[1:], false, id == .digest)
			if !ok {return {}, false}
			flags[0] = args[0]
			cmd, parsed := parse_input(flags[:n], input, a)
			return {command = cmd, pretty = pretty}, parsed && preflight_local_semantics(cmd, a)
		}
		cmd, parsed := parse_input(args, input, a)
		return {command = cmd}, parsed
	}
}

@(private)
CLI_MAX_FLAGS :: 31+2*(MAX_RELATED_RIGHTS+3*MAX_FILE_RIGHTS+1)+12

@(private)
cli_compatibility_flags :: proc(args: []string, writer, digest: bool) -> (flags: [CLI_MAX_FLAGS]string, n: int, pretty, valid: bool) {
	if len(args)+1 > len(flags) {return {}, 0, false, false}
	n = 1 // Reserve the first slot for the canonical operation.
	seen: bit_set[Reader_Flag]
	for i := 0; i < len(args); i += 1 {
		flag := args[i]
		compat := false
		for option in ([?]Reader_Flag{.JSON, .Pretty, .Retry, .Trace, .Backoff, .Retry_Base, .Retry_Max, .Media_Root}) {
			if flag != READER_FLAGS[option] {continue}
			if option in seen {return {}, 0, false, false}
			seen += {option}
			compat = true
			if option == .Pretty {pretty = true}
			if option == .JSON || option == .Pretty {break}
			if digest || (!writer && option != .Retry) || i+1 == len(args) {return {}, 0, false, false}
			i += 1
			#partial switch option {
			case .Retry, .Retry_Base, .Retry_Max:
				maximum := u64(max(u32)) if writer else 0
				if _, ok := reader_decimal(args[i], 0, maximum); !ok {return {}, 0, false, false}
			case: if !spec.clean(args[i], spec.MAX_PATH_BYTES) {return {}, 0, false, false}
			}
			break
		}
		if compat {continue}
		flags[n] = flag
		n += 1
		if flag == "--plan" {continue}
		if i+1 == len(args) {return {}, 0, false, false}
		i += 1
		flags[n] = args[i]
		n += 1
	}
	return flags, n, pretty, true
}

input_read :: proc(fd: posix.FD, deadline: time.Tick, live: proc(rawptr) -> bool,
                    out: []u8) -> (int, bool) {
	return account_read_input({deadline = deadline, active = live, live = live}, fd, out)
}

// Render complete selected JSON values into invocation-owned storage. Each
// journal receipt or selected result stays a separate JSON value.
cli_format :: proc(output: string, limit: int, a: mem.Allocator) -> (string, bool) {
	b := buffer_start(limit, a)
	for rest := output; rest != ""; {
		value, _, tail := strings.partition(rest, "\n")
		rest = tail
		if value == "" {return "", false}
		original := buffer_start(limit, a)
		put(&original, value)
		if original.failed {return "", false}
		formatted, rendered := reader_render(&original, true, limit, a)
		if !rendered {return "", false}
		put(&b, formatted)
		put(&b, "\n")
	}
	return buffer_text(&b), !b.failed
}


@(private)
CLI_Memory_Paths :: struct {
	paths: [MAX_FILE_RIGHTS]string,
	n: int,
}

@(private)
cli_memory_flags :: proc(args: []string, start: int) -> (filtered: [CLI_MAX_FLAGS]string, count: int,
                                                         alias: string, files: CLI_Memory_Paths, valid: bool) {
	if len(args) > len(filtered) {return {}, 0, "", {}, false}
	count = copy(filtered[:], args[:start])
	for i := start; i < len(args); i += 1 {
		flag := args[i]
		switch flag {
		case "--related-grant":
			if alias != "" || i+1 == len(args) {return {}, 0, "", {}, false}
			i += 1
			right, separator, account := strings.partition(args[i], "@")
			if right != "memory.read" || separator == "" || !auth.valid_name(account) {return {}, 0, "", {}, false}
			alias = account
		case "--read-grant":
			i += 1
			if i == len(args) || !append_input_path(&files.paths, &files.n, args[i]) {return {}, 0, "", {}, false}
		case:
			filtered[count] = flag
			count += 1
			if flag == "--json" || flag == "--pretty" {continue}
			i += 1
			if i == len(args) {return {}, 0, "", {}, false}
			filtered[count] = args[i]
			count += 1
		}
	}
	return filtered, count, alias, files, (alias == "") == (files.n == 0)
}

@(private)
cli_add_memory :: proc(cmd: ^Command, alias: string, files: CLI_Memory_Paths, a: mem.Allocator) -> bool {
	if files.n == 0 {return alias == ""}
	if alias != cmd.account || (cmd.id != .posts && cmd.id != .search_posts && cmd.id != .following_timeline) {return false}
	f := files
	paths, alloc := make([]string, f.n, a)
	if alloc != nil {return false}
	copy(paths, f.paths[:f.n])
	rights, err := make([]Related_Right, 1, a)
	if err != nil {return false}
	rights[0] = {spec.secondary_right(.Memory_Read), alias}
	cmd.read_grants, cmd.related = paths, rights
	return true
}
