package main

import cliargs "../../cliargs"
import wc "../../workflowcopy"
import "core:fmt"

// Scanned operands of `workflow checkout|create`. Strings borrow argv.
Workflow_Copy_Args :: struct {
	name, source, destination: string,
	has_name, has_source, has_destination, overwrite: bool,
	scope: wc.Scope,
}

// An empty message means success. Otherwise the call is a usage error (2) and
// nothing was opened. The last supplied value wins.
workflow_copy_parse :: proc(args: []string, scratch: []u8) -> (out: Workflow_Copy_Args, message: string) {
	INVALID :: "invalid workflow copy arguments"
	for i := 0; i < len(args); i += 1 {
		token := cliargs.classify(args[i])
		switch token.kind {
		case .Positional:
			if out.has_name {return out, INVALID}
			out.name, out.has_name = token.value, true
		case .Short:
			if token.name != "f" {return out, INVALID}
			out.overwrite = true
		case .Terminator:
			return out, INVALID
		case .Long, .Long_Attached:
			flag := token.name
			switch flag {
			case "workflow-definition-dir", "session-store", "mutable", "exclude-mutable":
				return out, fmt.bprintf(scratch, "--%s has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands", flag)
			case "overwrite", "force", "yes":
				if token.kind == .Long_Attached {return out, INVALID}
				if flag != "yes" {out.overwrite = true}
				continue
			}
			value := token.value
			if token.kind == .Long {
				if i + 1 >= len(args) {return out, cliargs.message(.Missing_Value)}
				value = args[i + 1]
				if cliargs.classify(value).kind != .Positional {return out, cliargs.message(.Flag_Like_Value)}
				i += 1
			}
			switch flag {
			case "source", "from":
				out.source, out.has_source = value, true
			case "destination", "dest", "to":
				out.destination, out.has_destination = value, true
			case "scope":
				switch value {
				case "auto":
					out.scope = .Auto
				case "project":
					out.scope = .Project
				case "user":
					out.scope = .User
				case:
					return out, "invalid scope"
				}
			case:
				return out, fmt.bprintf(scratch, "unsupported option --%s", flag)
			}
		}
	}
	if !out.has_name {return out, "missing workflow"}
	return out, ""
}
