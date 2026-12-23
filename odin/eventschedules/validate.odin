package eventschedules

import "core:strings"

// Diagnostics joined by "; " into a caller buffer. A full buffer truncates the
// text and never turns an invalid configuration into a valid one.
Report :: struct {
	buf:   []u8,
	n:     int,
	count: int,
}

report_text :: proc(r: ^Report) -> string {
	return string(r.buf[:r.n])
}

@(private)
put :: proc(r: ^Report, text: string) {
	r.n += copy(r.buf[r.n:], text)
}

@(private)
diagnose :: proc(r: ^Report, message: string, subject := "") {
	if r.count > 0 {
		put(r, "; ")
	}
	put(r, message)
	put(r, subject)
	r.count += 1
}

@(private)
env_name_ok :: proc(name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	for i in 0 ..< len(name) {
		c := name[i]
		if !((c >= 'A' && c <= 'Z') || c == '_' || (i > 0 && c >= '0' && c <= '9')) {
			return false
		}
	}
	return true
}

@(private)
slug_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 64 || s[0] == '-' || s[len(s) - 1] == '-' {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if !((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-') {
			return false
		}
	}
	return true
}

@(private)
webhooky_ok :: proc(s: ^Source) -> bool {
	if len(s.fetch_uuid) == 0 || len(s.fetch_uuid) > 64 {
		return false
	}
	for i in 0 ..< len(s.fetch_uuid) {
		c := s.fetch_uuid[i]
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-') {
			return false
		}
	}
	if (s.has_plugin && !slug_ok(s.plugin)) || (s.has_hook && !slug_ok(s.hook)) || len(s.env) > 32 {
		return false
	}
	for name, i in s.env {
		if !env_name_ok(name) {
			return false
		}
		for earlier in s.env[:i] {
			if earlier == name {
				return false
			}
		}
	}
	return true
}

@(private)
reference_ok :: proc(key: string) -> bool {
	switch key {
	case "event.id", "event.source_id", "event.occurred_at", "event.payload":
		return true
	}
	return strings.has_prefix(key, "event.payload.") || strings.has_prefix(key, "source.") || strings.has_prefix(key, "binding.")
}

@(private)
references :: proc(r: ^Report, value: string) {
	rest := value
	for {
		start := strings.index(rest, "{{")
		if start < 0 {
			return
		}
		rest = rest[start + 2:]
		end := strings.index(rest, "}}")
		if end < 0 {
			diagnose(r, "unclosed template reference")
			return
		}
		key := strings.trim_space(rest[:end])
		if !reference_ok(key) {
			diagnose(r, "unresolved template reference: ", key)
		}
		rest = rest[end + 2:]
	}
}

// Whole document validation in source, rule and environment order. root is the
// selected event root, which replaces any event_root stored in the file.
validate :: proc(cfg: ^Config, root: string, r: ^Report) -> bool {
	if len(root) == 0 || root[0] != '/' {
		diagnose(r, "event root must be absolute")
	}
	for &source, i in cfg.sources {
		for earlier in cfg.sources[:i] {
			if earlier.id == source.id {
				diagnose(r, "duplicate source id: ", source.id)
				break
			}
		}
		if source.kind != .Cron && source.has_overlap {
			diagnose(r, "overlapPolicy is only valid for cron sources")
		}
		if source.kind == .Chat_Sdk || source.kind == .Custom {
			diagnose(r, "unsupported source kind")
		}
		if source.kind == .Webhooky && !webhooky_ok(&source) {
			diagnose(r, "invalid webhooky source configuration")
		}
		if source.kind == .Cron {
			if _, ok := parse(source.schedule); !ok {
				diagnose(r, "invalid cron schedule")
			}
		}
	}
	for rule, i in cfg.rules {
		for earlier in cfg.rules[:i] {
			if earlier.id == rule.id {
				diagnose(r, "duplicate rule id: ", rule.id)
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
			diagnose(r, "unknown source: ", rule.source)
		}
		for value in rule.templates {
			references(r, value)
		}
	}
	for name in cfg.env_names {
		if !env_name_ok(name) {
			diagnose(r, "invalid environment name: ", name)
		}
	}
	return r.count == 0
}
