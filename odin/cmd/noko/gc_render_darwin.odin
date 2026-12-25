#+build darwin
package main

// The `noko gc` report as JSON and text. Object keys are written in bytewise
// order.

import gs "../../gcsweep"
import "core:strings"

@(private = "file")
gc_text :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch {
		case c == '"': strings.write_string(b, "\\\"")
		case c == '\\': strings.write_string(b, "\\\\")
		case c == '\n': strings.write_string(b, "\\n")
		case c == '\r': strings.write_string(b, "\\r")
		case c == '\t': strings.write_string(b, "\\t")
		case c < 0x20:
			digits := "0123456789abcdef"
			strings.write_string(b, "\\u00")
			strings.write_byte(b, digits[c >> 4])
			strings.write_byte(b, digits[c & 15])
		case: strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
gc_number :: proc(b: ^strings.Builder, v: u64) {
	strings.write_u64(b, v)
}

@(private = "file")
gc_flag :: proc(b: ^strings.Builder, v: bool) {
	strings.write_string(b, "true" if v else "false")
}

@(private = "file")
gc_key :: proc(b: ^strings.Builder, key: string, first := false) {
	if !first {strings.write_byte(b, ',')}
	gc_text(b, key)
	strings.write_byte(b, ':')
}

@(private = "file")
gc_strings :: proc(b: ^strings.Builder, items: []string) {
	strings.write_byte(b, '[')
	for item, i in items {
		if i > 0 {strings.write_byte(b, ',')}
		gc_text(b, item)
	}
	strings.write_byte(b, ']')
}

@(private = "file")
gc_state_name :: proc(state: gs.State, inactive: string) -> string {
	switch state {
	case .Active: return "active"
	case .Keep_Forever: return "keepForever"
	case .Not_Configured:
	}
	return inactive
}

@(private = "file")
gc_category :: proc(b: ^strings.Builder, c: gs.Category_Report) {
	strings.write_byte(b, '{')
	gc_key(b, "beforeBytes", true)
	gc_number(b, c.before)
	if c.has_cap {
		gc_key(b, "capAchieved")
		gc_flag(b, c.cap_achieved)
	}
	gc_key(b, "orphanSessionCount")
	gc_number(b, c.orphans)
	gc_key(b, "pendingCleanupCount")
	gc_number(b, c.pending)
	if c.has_policy {
		gc_key(b, "policy")
		strings.write_byte(b, '{')
		if c.limits.has_age {
			gc_key(b, "maxAgeDays", true)
			gc_number(b, u64(c.limits.age_days))
		}
		if c.limits.has_bytes {
			gc_key(b, "maxTotalBytes", !c.limits.has_age)
			gc_number(b, c.limits.bytes)
		}
		strings.write_byte(b, '}')
	}
	if c.has_source {
		gc_key(b, "policySource")
		gc_text(b, gs.SOURCE_NAMES[c.source])
	}
	gc_key(b, "protected")
	strings.write_byte(b, '{')
	first := true
	for n, reason in c.protected {
		if n == 0 {continue}
		gc_key(b, gs.REASON_CODES[reason], first)
		gc_number(b, n)
		first = false
	}
	strings.write_byte(b, '}')
	gc_key(b, "protectedFamilies")
	strings.write_byte(b, '[')
	for f, i in c.families {
		if i > 0 {strings.write_byte(b, ',')}
		strings.write_byte(b, '{')
		gc_key(b, "reason", true)
		gc_text(b, gs.REASON_CODES[f.reason])
		gc_key(b, "rootId")
		gc_text(b, f.root)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
	gc_key(b, "remainingBytes")
	gc_number(b, c.remaining)
	gc_key(b, "removedBytes")
	gc_number(b, c.removed_bytes)
	gc_key(b, "removedCount")
	gc_number(b, c.removed_count)
	gc_key(b, "selectedBytes")
	gc_number(b, c.selected_bytes)
	gc_key(b, "selectedCount")
	gc_number(b, c.selected_count)
	gc_key(b, "state")
	gc_text(b, gc_state_name(c.state, "notConfigured"))
	gc_key(b, "workLimitReached")
	gc_flag(b, c.work_limit_reached)
	strings.write_byte(b, '}')
}

@(private = "file")
gc_reclamation :: proc(b: ^strings.Builder, t: gs.Target_Report) {
	strings.write_byte(b, '[')
	if t.reclamation.present {
		r := t.reclamation
		strings.write_byte(b, '{')
		gc_key(b, "action", true)
		gc_text(b, r.action)
		gc_key(b, "autoVacuum")
		gc_text(b, r.auto_vacuum)
		gc_key(b, "database")
		gc_text(b, t.reclaimed_database)
		gc_key(b, "fileBytesAfter")
		gc_number(b, r.after)
		gc_key(b, "fileBytesBefore")
		gc_number(b, r.before)
		gc_key(b, "reclaimedBytes")
		gc_number(b, r.reclaimed)
		gc_key(b, "reusableFreeBytes")
		gc_number(b, r.reusable)
		strings.write_byte(b, '}')
	}
	strings.write_byte(b, ']')
}

@(private = "file")
gc_target :: proc(b: ^strings.Builder, t: gs.Target_Report) {
	strings.write_byte(b, '{')
	gc_key(b, "generated", true)
	strings.write_string(b, `{"removedBytes":0,"removedEntryCount":0}`)
	gc_key(b, "kind")
	gc_text(b, "user" if t.kind == .User else "project")
	gc_key(b, "logs")
	gc_category(b, t.logs)
	gc_key(b, "messages")
	gc_category(b, t.messages)
	if t.has_orphans {
		gc_key(b, "orphanLocks")
		strings.write_string(b, `{"removedCount":0,"selectedCount":0,"skippedBusy":0}`)
	}
	gc_key(b, "reclamation")
	gc_reclamation(b, t)
	gc_key(b, "results")
	gc_category(b, t.results)
	gc_key(b, "root")
	gc_text(b, t.root)
	if len(t.skipped) > 0 {
		gc_key(b, "skippedArtifacts")
		strings.write_byte(b, '[')
		for s, i in t.skipped {
			if i > 0 {strings.write_byte(b, ',')}
			strings.write_byte(b, '{')
			gc_key(b, "path", true)
			gc_text(b, s.path)
			gc_key(b, "reason")
			gc_text(b, s.reason)
			gc_key(b, "sessionId")
			gc_text(b, s.session)
			strings.write_byte(b, '}')
		}
		strings.write_byte(b, ']')
	}
	gc_key(b, "status")
	gc_text(b, "failed" if t.warnings != {} else "completed")
	gc_key(b, "warnings")
	strings.write_byte(b, '[')
	first := true
	for w in gs.Warning {
		if w not_in t.warnings {continue}
		if !first {strings.write_byte(b, ',')}
		gc_text(b, gs.WARNING_CODES[w])
		first = false
	}
	strings.write_string(b, "]}")
}

// The top level `results` or `messages` object. A category that examined no
// store keeps the shorter form.
@(private = "file")
gc_family_summary :: proc(b: ^strings.Builder, s: gs.Summary) {
	strings.write_byte(b, '{')
	gc_key(b, "beforeBytes", true)
	gc_number(b, s.before)
	gc_key(b, "capAchieved")
	gc_flag(b, s.cap_achieved)
	if s.examined {
		gc_key(b, "changedDuringAdmission")
		gc_number(b, s.changed)
	}
	gc_key(b, "deletedFamilies")
	gc_number(b, s.deleted)
	if s.examined {
		gc_key(b, "executionLocked")
		gc_number(b, s.locked)
		gc_key(b, "pendingCleanup")
		gc_number(b, s.pending)
	}
	gc_key(b, "protectedFamilies")
	gc_number(b, s.protected)
	gc_key(b, "remainingBytes")
	gc_number(b, s.remaining)
	gc_key(b, "selectedFamilies")
	gc_number(b, s.selected)
	gc_key(b, "state")
	gc_text(b, "followsResults" if s.follows else gc_state_name(s.state, "inactive"))
	if s.examined {
		gc_key(b, "workLimitReached")
		gc_flag(b, s.work_limit_reached)
	}
	strings.write_byte(b, '}')
}

gc_json :: proc(b: ^strings.Builder, r: ^gs.Report) {
	dry := r.mode == .Preview
	strings.write_byte(b, '{')
	gc_key(b, "dryRun", true)
	gc_flag(b, dry)
	gc_key(b, "dry_run")
	gc_flag(b, dry)
	gc_key(b, "logs")
	strings.write_byte(b, '{')
	gc_key(b, "beforeBytes", true)
	gc_number(b, r.log_before)
	gc_key(b, "capAchieved")
	gc_flag(b, r.logs.cap_achieved)
	gc_key(b, "remainingBytes")
	gc_number(b, r.log_remaining)
	gc_key(b, "removed")
	gc_number(b, r.log_removed)
	gc_key(b, "selected")
	gc_number(b, r.log_selected)
	gc_key(b, "state")
	gc_text(b, gc_state_name(r.logs.state, "inactive"))
	strings.write_byte(b, '}')
	gc_key(b, "messages")
	gc_family_summary(b, r.messages)
	// Generated entries are only listed, never removed.
	gc_key(b, "removed")
	strings.write_string(b, "[]")
	gc_key(b, "results")
	gc_family_summary(b, r.results)
	gc_key(b, "skipped")
	gc_strings(b, r.skipped[:])
	gc_key(b, "targets")
	strings.write_byte(b, '[')
	for t, i in r.targets[:r.count] {
		if i > 0 {strings.write_byte(b, ',')}
		gc_target(b, t)
	}
	strings.write_byte(b, ']')
	gc_key(b, "trigger")
	gc_text(b, "manual")
	gc_key(b, "would_delete")
	strings.write_string(b, "[]}\n")
}

gc_summary_text :: proc(b: ^strings.Builder, r: ^gs.Report) {
	strings.write_string(b, "gc (dry run)\n" if r.mode == .Preview else "gc complete\n")
	strings.write_string(b, "  removed: 0\n  would delete: 0\n  skipped: ")
	gc_number(b, u64(len(r.skipped)))
	strings.write_byte(b, '\n')
	names := [2]string{"results", "messages"}
	for s, i in ([2]gs.Summary{r.results, r.messages}) {
		strings.write_string(b, "  ")
		strings.write_string(b, names[i])
		strings.write_string(b, ": state=")
		strings.write_string(b, "followsResults" if s.follows else gc_state_name(s.state, "inactive"))
		strings.write_string(b, " selectedFamilies=")
		gc_number(b, s.selected)
		strings.write_string(b, " deletedFamilies=")
		gc_number(b, s.deleted)
		strings.write_string(b, " protectedFamilies=")
		gc_number(b, s.protected)
		strings.write_string(b, " beforeBytes=")
		gc_number(b, s.before)
		strings.write_string(b, " remainingBytes=")
		gc_number(b, s.remaining)
		strings.write_string(b, " capAchieved=")
		gc_flag(b, s.cap_achieved)
		if s.pending > 0 {
			strings.write_string(b, " pendingCleanup=")
			gc_number(b, s.pending)
		}
		if s.locked > 0 {
			strings.write_string(b, " executionLocked=")
			gc_number(b, s.locked)
		}
		strings.write_byte(b, '\n')
	}
	strings.write_string(b, "  logs: state=")
	strings.write_string(b, gc_state_name(r.logs.state, "inactive"))
	strings.write_string(b, " selected=")
	gc_number(b, r.log_selected)
	strings.write_string(b, " removed=")
	gc_number(b, r.log_removed)
	strings.write_string(b, " beforeBytes=")
	gc_number(b, r.log_before)
	strings.write_string(b, " remainingBytes=")
	gc_number(b, r.log_remaining)
	strings.write_string(b, " capAchieved=")
	gc_flag(b, r.logs.cap_achieved)
	strings.write_byte(b, '\n')
	for t in r.targets[:r.count] {
		strings.write_string(b, "  target: ")
		strings.write_string(b, t.root)
		strings.write_byte(b, '\n')
	}
	if r.mode == .Preview {strings.write_string(b, "  nothing was deleted; add --yes to delete\n")}
}
