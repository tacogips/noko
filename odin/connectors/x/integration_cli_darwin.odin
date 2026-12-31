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
	for i := 1; i < len(args); i += 1 {
		flag := args[i]
		switch flag {
		case "--json", "--pretty", "--plan": continue
		case "--account", "--grant", "--arguments", "--status", "--select", "--timeout-ms",
		     "--retry", "--origin", "--credential", "--target-account", "--related-grant",
		     "--read-grant", "--create-grant", "--apply", "--confirm", "--correlation":
			i += 1
			if i == len(args) || args[i] == "" || strings.has_prefix(args[i], "--") {return 0, false}
			switch flag {
			case "--account":
				if account != "" {return 0, false}
				account = args[i]
			case "--grant":
				if grant != "" {return 0, false}
				grant = args[i]
			case "--arguments": inline = true
			case "--status": status = true
			}
		case: return 0, false
		}
	}
	if !auth.valid_name(account) {return 0, false}
	if args[0] == "sdk-query" {
		granted_id := spec.resolve(grant)
		if !spec.routable(granted_id) || spec.get(granted_id).effect != .Read || inline || status {return 0, false}
		allowed: bit_set[Reader_Flag] = {.Account, .Grant, .Origin, .Credential, .Target, .JSON, .Pretty, .Retry, .Timeout}
		values, _, ok := reader_flags(args[1:], allowed)
		if !ok {return 0, false}
		if values[.Retry] != "" {
			if _, valid := reader_decimal(values[.Retry], 0, 0); !valid {return 0, false}
		}
		return READER_SDK_BYTES, true
	}
	if grant != spec.operation_right(id).name {return 0, false}
	return 0 if inline || status else spec.MAX_LOCAL_INPUT, true
}

cli_parse :: proc(args: []string, input: []u8, a: mem.Allocator) -> (CLI_Invocation, bool) {
	if len(args) == 0 {return {}, false}
	switch args[0] {
	case "sdk-query", "stream", "graphql":
		if parsed, ok := reader_parse(args, input, a); ok {return {command = parsed.command, reader = true, reader_call = parsed}, true}
		if args[0] != "graphql" || len(args) < 3 || args[1] != "query" || input != nil {return {}, false}
		flags, n, pretty, ok := cli_compatibility_flags(args[3:], true, false)
		if !ok {return {}, false}
		refs: [spec.MAX_ATTACHMENTS]spec.File_Ref
		count := 0
		for i := 1; i < n; i += 1 {
			if flags[i] == "--plan" || flags[i] == "--reconcile" {continue}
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
			return {command = cmd, pretty = pretty}, parsed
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
		if flag == "--plan" || flag == "--reconcile" {continue}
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
