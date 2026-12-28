// Caller-visible workflow descriptions for inspect, usage and status.
// The package is pure. It holds no SQL, environment, transport or provider code.
package workflowdescription

import "core:mem"
import "core:strings"

Verb :: enum u8 {Inspect, Usage, Status, Validate}
Scope :: enum u8 {Auto, User, Project}
Format :: enum u8 {Text, Json, Jsonl}

// Every string borrows argv.
Request :: struct {
	verb: Verb,
	id: string,
	scope: Scope,
	format: Format,
	working_dir, host, file: string,
	has_host, strict_host, structure, executable, has_patch: bool,
	patch: string,
}

Parse_Result :: enum u8 {Ok, Usage, Out_Of_Memory}

@(private)
flag_name :: proc(token: string) -> string {
	at := strings.index_byte(token, '=')
	return token if at < 0 else token[:at]
}

@(private)
definition_option :: proc(name: string) -> bool {
	switch name {
	case "--scope", "--working-dir", "--host", "--strict-host", "--output", "--structure", "--executable", "--node-patch":
		return true
	}
	return false
}

// Route selection from argv tokens alone. args starts at the word after
// `workflow`. A declined tail belongs to the older readers.
claims :: proc(args: []string) -> bool {
	if len(args) == 0 {return false}
	tail := args[1:]
	switch args[0] {
	case "usage":
		return true
	case "status":
		// Bare status, durable help and every durable spelling stay with runhost.
		if len(tail) == 0 {return false}
		if len(tail) == 1 && (tail[0] == "--help" || tail[0] == "-h") {return false}
		for token in tail {
			name := flag_name(token)
			if name == "--store" || name == "--run-id" {return false}
		}
		return true
	case "inspect":
		for token in tail {
			name := flag_name(token)
			if name == "--file" || name == "--check-agent" {return false}
		}
		for token in tail {
			if definition_option(flag_name(token)) {return true}
		}
	}
	return false
}

@(private)
valid_workflow_id :: proc(id: string) -> bool {
	if len(id) == 0 || len(id) > 128 {return false}
	for i in 0 ..< len(id) {
		c := id[i]
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		if i == 0 || (c != '.' && c != '_' && c != '-') {return false}
		if c == '.' && id[i - 1] == '.' {return false}
	}
	return true
}

// Legacy file validation and help stay with the digest reader.
claims_validation :: proc(tail: []string) -> bool {
	if len(tail) == 0 {return false}
	if len(tail) == 2 && tail[0] == "--file" {return false}
	if len(tail) == 3 && tail[0] == "--check-agent" && tail[1] == "--file" {return false}
	for token in tail {
		if definition_option(flag_name(token)) {return true}
	}
	return valid_workflow_id(tail[0])
}

// Each occurrence of a repeated option is validated and the last value wins.
// The allocator is used only to check patch syntax and is left balanced.
parse :: proc(args: []string, a: mem.Allocator) -> (request: Request, result: Parse_Result) {
	if len(args) == 0 {return {}, .Usage}
	switch args[0] {
	case "inspect": request.verb = .Inspect
	case "usage": request.verb = .Usage
	case "status": request.verb = .Status
	case "validate": request.verb = .Validate
	case: return {}, .Usage
	}
	has_id := false
	for i := 1; i < len(args); i += 1 {
		token := args[i]
		if !strings.has_prefix(token, "-") {
			if has_id || !valid_workflow_id(token) {return {}, .Usage}
			request.id, has_id = token, true
			continue
		}
		name := flag_name(token)
		attached := len(name) != len(token)
		if !definition_option(name) && !(name == "--file" && request.verb == .Validate) {return {}, .Usage}
		switch name {
		case "--strict-host", "--structure", "--executable":
			if attached || (name != "--strict-host" && request.verb == .Status) {return {}, .Usage}
			switch name {
			case "--strict-host": request.strict_host = true
			case "--structure": request.structure = true
			case "--executable": request.executable = true
			}
			continue
		}
		value: string
		if attached {
			value = token[len(name) + 1:]
		} else {
			if i + 1 >= len(args) || strings.has_prefix(args[i + 1], "--") {return {}, .Usage}
			i += 1
			value = args[i]
		}
		if len(value) == 0 {return {}, .Usage}
		switch name {
		case "--file":
			if request.file != "" {return {}, .Usage}
			request.file = value
		case "--scope":
			switch value {
			case "auto": request.scope = .Auto
			case "user": request.scope = .User
			case "project": request.scope = .Project
			case: return {}, .Usage
			}
		case "--output":
			switch value {
			case "text": request.format = .Text
			case "json": request.format = .Json
			case "jsonl": request.format = .Jsonl
			case: return {}, .Usage
			}
		case "--working-dir":
			request.working_dir = value
		case "--host":
			request.host, request.has_host = value, true
		case "--node-patch":
			if request.verb == .Status {return {}, .Usage}
			switch check_patch(value, a) {
			case .None:
			case .Out_Of_Memory: return {}, .Out_Of_Memory
			case .Invalid: return {}, .Usage
			}
			request.patch, request.has_patch = value, true
		}
	}
	if has_id == (request.file != "") {return {}, .Usage}
	return request, .Ok
}
