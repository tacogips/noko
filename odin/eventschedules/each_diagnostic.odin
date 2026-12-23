package eventschedules

// Additive per diagnostic form of validate. It restates only the validate loops
// and the template scan, which write into Report. each_diagnostic_test.odin
// compares both on every change.

import "core:strings"

// The printed element is message followed by subject. message is static.
// subject borrows from the config or is empty.
Diagnostic :: struct {
	message: string,
	subject: string,
}

// Returning false stops the walk.
Emit :: #type proc(diagnostic: Diagnostic, user: rawptr) -> bool

@(private = "file")
send :: proc(emit: Emit, user: rawptr, message: string, subject := "") -> bool {
	return emit(Diagnostic{message = message, subject = subject}, user)
}

@(private = "file")
each_reference :: proc(value: string, emit: Emit, user: rawptr) -> bool {
	rest := value
	for {
		start := strings.index(rest, "{{")
		if start < 0 {
			return true
		}
		rest = rest[start + 2:]
		end := strings.index(rest, "}}")
		if end < 0 {
			return send(emit, user, "unclosed template reference")
		}
		key := strings.trim_space(rest[:end])
		if !reference_ok(key) {
			send(emit, user, "unresolved template reference: ", key) or_return
		}
		rest = rest[end + 2:]
	}
}

// Order, conditions and text match validate. The walk allocates nothing, has no
// limit of its own and never truncates. complete is false after an early stop.
each_diagnostic :: proc(cfg: ^Config, root: string, emit: Emit, user: rawptr) -> (complete: bool) {
	if len(root) == 0 || root[0] != '/' {
		send(emit, user, "event root must be absolute") or_return
	}
	for &source, i in cfg.sources {
		for earlier in cfg.sources[:i] {
			if earlier.id == source.id {
				send(emit, user, "duplicate source id: ", source.id) or_return
				break
			}
		}
		if source.kind != .Cron && source.has_overlap {
			send(emit, user, "overlapPolicy is only valid for cron sources") or_return
		}
		if source.kind == .Chat_Sdk || source.kind == .Custom {
			send(emit, user, "unsupported source kind") or_return
		}
		if source.kind == .Webhooky && !webhooky_ok(&source) {
			send(emit, user, "invalid webhooky source configuration") or_return
		}
		if source.kind == .Cron {
			if _, ok := parse(source.schedule); !ok {
				send(emit, user, "invalid cron schedule") or_return
			}
		}
	}
	for rule, i in cfg.rules {
		for earlier in cfg.rules[:i] {
			if earlier.id == rule.id {
				send(emit, user, "duplicate rule id: ", rule.id) or_return
				break
			}
		}
		known := false
		for source in cfg.sources {
			if source.id == rule.source {
				known = true
				break
			}
		}
		if !known {
			send(emit, user, "unknown source: ", rule.source) or_return
		}
		for value in rule.templates {
			each_reference(value, emit, user) or_return
		}
	}
	for name in cfg.env_names {
		if !env_name_ok(name) {
			send(emit, user, "invalid environment name: ", name) or_return
		}
	}
	return true
}
