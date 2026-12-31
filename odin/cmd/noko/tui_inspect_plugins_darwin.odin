#+build darwin
package main

import "core:fmt"
import "core:sys/posix"
import reg "../../pluginregistry"
import rl "../../pluginregistry/local"
import pp "../../pluginpolicy"
import pl "../../pluginpolicy/local"
import tui "../../tui"
import tc "../../tuicontrol"

@(private)
Inspect_Plugin_View :: struct {
	page: ^tui.Inspect_Page,
	stop: tui.Inspect_Stop,
	scope: reg.Scope,
	detail: bool,
	truncated: bool,
	inspect_release: bool,
	version: [256]u8,
	version_len: int,
}

@(private)
inspect_plugin_row :: proc(user: rawptr, item: rl.Inspect_Plugin) -> bool {
	v := (^Inspect_Plugin_View)(user)
	if tui.inspect_stopped(v.stop) {return false}
	state := "enabled" if item.enabled else "disabled"
	if !v.detail {
		key := tc.inspect_key(.Plugin, item.id, i64(v.scope))
		key.identity = {item.device, item.inode, 0, 0, 0, 0, 0, 0}
		key.manifest = item.manifest
		return inspect_item(v.page, key, "%s  %s  %s  %v  tier %v", item.id, item.version, state, item.source, item.tier)
	}
	inspect_line(v.page, "%s  %s  %s  %v  tier %v", item.id, item.version, state, item.source, item.tier)
	if v.scope == .User && item.enabled && item.source == .Installed && len(item.version) <= len(v.version) {
		v.inspect_release = true
		v.version_len = copy(v.version[:], item.version)
	}
	if len(item.actions) == 0 {tui.inspect_add(v.page, "No declared actions")}
	action_count := min(40, len(item.actions))
	for action in item.actions[:action_count] {inspect_line(v.page, "Action  %s", action)}
	if item.log_status == .Ok {
		inspect_line(v.page, "Validated log  %d lines", item.log_lines)
		for _ in 0 ..< min(50, item.log_lines) {tui.inspect_add(v.page, "[redacted]")}
	} else {
		tui.inspect_add(v.page, "Log withheld")
	}
	v.truncated = action_count < len(item.actions) || item.log_lines > 50
	return true
}

@(private)
inspect_plugin_policy :: proc(user: rawptr, mine, project, merged: pp.Settings) -> pl.Error {
	v := (^Inspect_Plugin_View)(user)
	if tui.inspect_stopped(v.stop) {return .Stale}
	if auto, ok := merged.auto_install.?; ok {
		by := "user"
		if configured, has := project.auto_install.?; has && !configured {by = "project restriction"}
		inspect_line(v.page, "Auto-install %v  source %s", auto, by)
	} else {
		tui.inspect_add(v.page, "Auto-install unknown")
	}
	if !merged.has_rules {tui.inspect_add(v.page, "Deny rules unconfigured")}
	if merged.has_rules && len(merged.rules) == 0 {tui.inspect_add(v.page, "Deny rules empty")}
	for rule in merged.rules {
		if v.page.count >= 100 {v.truncated = true; break}
		by := "project"
		for owned in mine.rules {
			if owned == rule {by = "user"; break}
		}
		inspect_line(v.page, "Deny  %s  source %s", rule, by)
	}
	return .None
}

@(private)
inspect_release_policy :: proc(user: rawptr, row: pl.Inspect_Release) -> bool {
	v := (^Inspect_Plugin_View)(user)
	if tui.inspect_stopped(v.stop) {return false}
	if !row.verified {
		return tui.inspect_add(v.page, "Release sandbox and egress policy unknown")
	}
	inspect_line(v.page, "Unsandboxed exception %s  source HOME release policy", "present" if row.unsandboxed else "absent")
	if len(row.egress) == 0 {return tui.inspect_add(v.page, "Egress exception absent  source HOME release policy")}
	for allowed in row.egress {
		if v.page.count >= len(v.page.rows) {v.truncated = true; break}
		inspect_line(v.page, "Egress host %s  source HOME release policy", allowed)
	}
	return true
}

@(private)
inspect_plugins :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	key := stamp.subject
	if key.kind == .None {
		tui.inspect_add(page, "HOME plugins", tc.inspect_key(.Plugin_List, number = i64(reg.Scope.User)))
		tui.inspect_add(page, "Project plugins", tc.inspect_key(.Plugin_List, number = i64(reg.Scope.Project)))
		tui.inspect_add(page, "Effective plugin configuration", tc.inspect_key(.Plugin_Policy))
		return .Ready
	}
	if key.number < 0 || key.number > i64(reg.Scope.Project) || stamp.cursor < 0 {return .Refused}
	scope := reg.Scope(key.number)
	view := Inspect_Plugin_View{page = page, stop = stop, scope = scope, detail = key.kind == .Plugin}
	base := string(posix.getenv("XDG_CONFIG_HOME"))
	config_buf: [2048]u8
	if base == "" && ctx.home != "" && len(ctx.home) + len("/.config") <= len(config_buf) {
		base = fmt.bprintf(config_buf[:], "%s/.config", ctx.home)
	}
	roots := pl.Roots{base, ".", ctx.home}
	if key.kind == .Plugin_Policy {
		if base == "" {return .Unconfigured}
		err := pl.inspect_intent(roots, context.allocator, &view, inspect_plugin_policy)
		#partial switch err {
		case .None: return .Truncated if view.truncated else .Ready
		case .Busy: return .Busy
		case .IO, .Memory: return .Failed
		case: return .Refused
		}
	}
	if key.kind != .Plugin_List && key.kind != .Plugin {return .Refused}
	req := rl.Inspect_Request{scope = scope, id = tc.inspect_id(&key), offset = int(stamp.cursor),
		device = key.identity[0], inode = key.identity[1], manifest = key.manifest, user = &view, emit = inspect_plugin_row}
	err := rl.inspect(ctx.home, &req, context.allocator)
	#partial switch err {
	case .Ok:
	case .Busy: return .Busy
	case .Not_Registered, .Stale: return .Removed
	case .Memory, .IO: return .Failed
	case: return .Refused
	}
	if view.detail {
		if view.inspect_release && !tui.inspect_stopped(stop) {
			policy_error := pl.inspect_release(roots, req.id, string(view.version[:view.version_len]),
				context.allocator, &view, inspect_release_policy)
			if policy_error != .None {inspect_line(page, "Release policy unavailable (%v)", policy_error)}
		} else {
			tui.inspect_add(page, "Release sandbox and egress policy unknown")
		}
	}
	if req.more && stamp.cursor <= max(i64) - 100 {tui.inspect_add(page, "More plugins", tc.inspect_key(.More), stamp.cursor + 100)}
	if req.hidden {tui.inspect_add(page, "Some registrations require trust migration")}
	return .Truncated if view.truncated else .Ready
}
