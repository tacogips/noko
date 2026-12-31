package main

// `noko service serve --once --root DIR --profile inspect|reader`
//
// One authenticated loopback GraphQL read of the service catalog compiled from the
// private root DIR. This file holds the platform independent part, the argument
// grammar, effects mode selection and the entry. The listener and the request loop are in
// service_serve_darwin.odin. Argument errors exit 2 before any file is opened, any
// stdin is read or anything binds. Refusals exit 1 and print a fixed code only.

import pdfcli "../../pdfcli"
import sm "../../servicemanifest"
import "core:strings"
import "core:time"

SERVICE_SERVE_USAGE :: "usage: noko service serve --once --root DIR --profile inspect|reader\n"
SERVICE_SERVE_EFFECTS_USAGE :: "usage: noko service serve --once --root DIR --profile inspect|reader --effects\n"

service_effects_root_help :: proc() -> int {
	return help_write(
		"usage: noko service discover [--root DIR] --profile inspect|reader [--scope discover|read ...] [--id ID] [--executable-only]\n" +
		SERVICE_EFFECTS_USAGE + SERVICE_SERVE_USAGE + SERVICE_SERVE_EFFECTS_USAGE +
		"See noko service key --help for managed loopback grants.\n")
}

SERVICE_ROOT_MAX :: 1024
SERVICE_SERVE_RUN_NS :: i64(5) * 1_000_000_000
SERVICE_SERVE_BACKSTOP_SECONDS :: 6

// Top level command words of this binary plus `quota`, sorted and without repeats.
// A plugin may not take one of them as a workflow or action spelling. The host
// passes them, the owner does not know them.
@(rodata)
SERVICE_RESERVED := [?]string {
	"ai", "apple", "auth", "board", "cache", "calendar", "call-step", "config", "connector", "doctor", "document", "drone",
	"environment", "events", "gc", "gdocs", "gmail", "google", "gql", "graphql", "help", "hook", "instance", "knowledge",
	"loop",
	"memory", "mesh", "model", "node", "notion", "package", "pdf", "plugin", "provider", "quota", "research",
	"routine", "rrun", "run", "sandbox", "search", "search-index", "send", "serve", "service", "session",
	"setup", "specialist", "storage", "task", "topic", "tui", "version", "voice", "web", "work", "worker",
	"workflow", "workflow-call",
}

Service_Serve_Options :: struct {
	root:    string, // borrowed from argv
	profile: string, // borrowed from argv, one of the local profiles
	ceiling: sm.Scopes,
	effects: bool,
}

// Match the borrowed tail. The grammar is `--once`, `--root DIR` and `--profile NAME`,
// each exactly once in any order, and optional `--effects` once. Any other word, a repeat, a missing or option shaped
// operand, a relative root or an unknown profile is invalid.
service_serve_parse :: proc(tail: []string) -> (opts: Service_Serve_Options, ok: bool) {
	once, has_root, has_profile := false, false, false
	i := 0
	for i < len(tail) {
		switch tail[i] {
		case "--effects":
			if opts.effects {return {}, false}
			opts.effects = true
			i += 1
		case "--once":
			if once {return {}, false}
			once = true
			i += 1
		case "--root", "--profile":
			if i + 1 >= len(tail) {return {}, false}
			value := tail[i + 1]
			if len(value) == 0 || strings.has_prefix(value, "--") {return {}, false}
			if tail[i] == "--root" {
				if has_root || !service_root_clean_ok(value) {return {}, false}
				has_root = true
				opts.root = value
			} else {
				if has_profile {return {}, false}
				ceiling, known := sm.profile_ceiling(value)
				if !known {return {}, false}
				has_profile = true
				opts.profile = value
				opts.ceiling = ceiling
			}
			i += 2
		case:
			return {}, false
		}
	}
	if !once || !has_root || !has_profile {return {}, false}
	return opts, true
}

// Entry for argv after `service serve`.
service_serve_main :: proc(tail: []string) -> int {
	if len(tail) == 2 && ((tail[0] == "--effects" && tail[1] == "--help") ||
	                     (tail[0] == "--help" && tail[1] == "--effects")) {
		return help_write(SERVICE_SERVE_EFFECTS_USAGE)
	}
	opts, ok := service_serve_parse(tail)
	if !ok {
		for arg in tail {
			if arg == "--effects" {
				_ = pdfcli.write_all(.Err, SERVICE_SERVE_EFFECTS_USAGE)
				return 2
			}
		}
		_ = pdfcli.write_all(.Err, SERVICE_SERVE_USAGE)
		return 2
	}
	return service_serve_run(opts, time.tick_now())
}
