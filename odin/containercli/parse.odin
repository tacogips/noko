// Package containercli serves `noko sandbox container`: argument grammar, host
// settings, bounded availability checks, rendering and exit codes. Registry
// decisions come from odin/containerregistry.
package containercli

import "core:strings"
import reg "../containerregistry"

USAGE :: "usage: noko sandbox container {list|register|remove|default|show} [arguments]"
PATH_MESSAGE :: "runner path must be absolute"
RUNTIME_MESSAGE :: "runtime must be podman, docker, or apple-container"

Operation :: enum u8 {
	Register,
	List,
	Show,
	Default,
	Remove,
}

Flag :: enum u8 {
	Runtime,
	Image,
	Runner_Path,
	Output,
	Replace,
	Resolve,
	Default,
	Clear,
	Force,
}

// Every string is borrowed from argv.
Command :: struct {
	op:          Operation,
	name:        string,
	has_name:    bool,
	flags:       bit_set[Flag;u16],
	runtime:     reg.Runtime,
	image:       string,
	runner_path: string,
	json:        bool,
}

@(private)
flag_of :: proc(word: string) -> (Flag, bool) {
	switch word {
	case "runtime": return .Runtime, true
	case "image": return .Image, true
	case "runner-path": return .Runner_Path, true
	case "output": return .Output, true
	case "replace": return .Replace, true
	case "resolve": return .Resolve, true
	case "default": return .Default, true
	case "clear": return .Clear, true
	case "force": return .Force, true
	}
	return .Force, false
}

// Parse the words after `sandbox container`. A non-empty message is a usage
// error with exit status 2.
parse :: proc(args: []string) -> (cmd: Command, message: string) {
	if len(args) == 0 {return {}, USAGE}
	switch args[0] {
	case "register": cmd.op = .Register
	case "list": cmd.op = .List
	case "show": cmd.op = .Show
	case "default": cmd.op = .Default
	case "remove": cmd.op = .Remove
	case: return {}, USAGE
	}
	runtime_text, runner, output: string
	positionals := 0
	i := 1
	for i < len(args) {
		word := args[i]
		i += 1
		if !strings.has_prefix(word, "-") {
			positionals += 1
			cmd.name = word
			continue
		}
		if len(word) < 3 || !strings.has_prefix(word, "--") {return {}, USAGE}
		body := word[2:]
		value := ""
		attached := false
		if at := strings.index_byte(body, '='); at >= 0 {
			value = body[at + 1:]
			body = body[:at]
			attached = true
		}
		flag, known := flag_of(body)
		if !known {return {}, USAGE}
		if flag in cmd.flags {return {}, "duplicate option"}
		cmd.flags += {flag}
		#partial switch flag {
		case .Runtime, .Image, .Runner_Path, .Output:
			if attached {
				if value == "" {return {}, USAGE}
			} else {
				if i >= len(args) || strings.has_prefix(args[i], "--") {return {}, USAGE}
				value = args[i]
				i += 1
			}
			#partial switch flag {
			case .Runtime: runtime_text = value
			case .Image: cmd.image = value
			case .Runner_Path: runner = value
			case .Output: output = value
			}
		case:
			if attached {return {}, USAGE}
		}
	}
	allowed: bit_set[Flag;u16]
	switch cmd.op {
	case .Register: allowed = {.Runtime, .Image, .Runner_Path, .Replace}
	case .List: allowed = {.Output}
	case .Show: allowed = {.Default, .Resolve, .Output}
	case .Default: allowed = {.Runtime, .Image, .Runner_Path, .Clear}
	case .Remove: allowed = {.Force}
	}
	if cmd.flags - allowed != {} {return {}, USAGE}
	if .Output in cmd.flags {
		if output != "text" && output != "json" {return {}, USAGE}
		cmd.json = output == "json"
	}
	cmd.has_name = positionals == 1
	target := .Runtime in cmd.flags && .Image in cmd.flags
	valid := false
	switch cmd.op {
	case .Register: valid = positionals == 1 && target
	case .List: valid = positionals == 0
	case .Show: valid = positionals <= 1 && !(.Default in cmd.flags && positionals == 1)
	case .Default:
		valid = (positionals == 1 && cmd.flags == {}) ||
			(positionals == 0 && cmd.flags == {.Clear}) ||
			(positionals == 0 && target && .Clear not_in cmd.flags)
	case .Remove: valid = positionals == 1
	}
	if !valid {return {}, USAGE}
	if .Runtime in cmd.flags {
		runtime, ok := reg.runtime_parse(runtime_text)
		if !ok {return {}, RUNTIME_MESSAGE}
		cmd.runtime = runtime
	}
	if .Runner_Path in cmd.flags {
		if !strings.has_prefix(runner, "/") {return {}, PATH_MESSAGE}
		cmd.runner_path = runner
	}
	return cmd, ""
}
