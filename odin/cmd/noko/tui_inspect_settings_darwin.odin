#+build darwin
package main

import approot "../../approot"
import ca "../../configadmin"
import lc "../../localconfig"
import tui "../../tui"
import tc "../../tuicontrol"

@(private)
inspect_settings_error :: proc(why: lc.Reason) -> tui.Inspect_Status {
	#partial switch why {
	case .None: return .Ready
	case .Busy: return .Busy
	case .Missing: return .Unconfigured
	case .Unsafe, .Invalid, .Stale: return .Refused
	}
	return .Failed
}

@(private)
inspect_settings :: proc(ctx: ^Inspect_Context, stamp: tc.Inspect_Stamp, stop: tui.Inspect_Stop, page: ^tui.Inspect_Page) -> tui.Inspect_Status {
	root := ctx.cfg.profile
	scope := "Explicit profile catalog"
	buffer: [approot.MAX_PATH]u8
	if root == "" {
		scope = "HOME profile catalog"
		#partial switch approot.admit(ctx.home, .Profiles, false) {
		case .Absent: return .Unconfigured
		case .Unsafe: return .Refused
		case .Ready:
		case: return .Failed
		}
		found: bool
		root, found = approot.locate(ctx.home, .Profiles, buffer[:])
		if !found {return .Failed}
	}
	pin, why := lc.pin_dir(root)
	if why != .None {return inspect_settings_error(why)}
	catalog: lc.Catalog
	r := lc.catalog_observe(root, &catalog)
	if r == .Busy {return .Busy}
	if r != .None {return .Unconfigured if lc.catalog_unconfigured(root) else .Refused}
	if tui.inspect_stopped(stop) {return .Refused}
	active := lc.name_string(&catalog.active)
	tui.inspect_add(page, scope)
	if catalog.revision == 0 {
		inspect_line(page, "Legacy profile %s  selection revision %d", active, catalog.revision)
	} else {
		inspect_line(page, "Active profile %s  selection revision %d", active, catalog.revision)
	}
	if stamp.subject.kind == .None {
		if stamp.cursor < 0 || stamp.cursor >= i64(catalog.count) {return .Removed}
		stable := [8]u64{pin.device, pin.inode, u64(catalog.revision), 0, 0, 0, 0, 0}
		if stamp.cursor > 0 && stamp.subject.identity != stable {return .Removed}
		start := int(stamp.cursor)
		end := min(catalog.count, start + 98)
		for i in start ..< end {
			m := &catalog.members[i]
			name := lc.name_string(&m.name)
			key := tc.inspect_key(.Profile, name)
			key.identity = {pin.device, pin.inode, m.generation, u64(catalog.revision), 0, 0, 0, 0}
			inspect_item(page, key, "%s  generation %d%s", name, m.generation,
				"  active" if name == active && catalog.revision > 0 else "")
		}
		if end < catalog.count {
			more := tc.inspect_key(.More)
			more.identity = stable
			tui.inspect_add(page, "More profiles", more, i64(end))
		}
	} else {
		key := stamp.subject
		name := tc.inspect_id(&key)
		i, found := lc.catalog_find(&catalog, name)
		if !found {return .Removed}
		expected := [8]u64{pin.device, pin.inode, catalog.members[i].generation, u64(catalog.revision), 0, 0, 0, 0}
		if key.identity != expected {return .Removed}
		loc, found_reason := lc.catalog_locator(root, name)
		if found_reason == .Busy {return .Busy}
		if found_reason != .None {return .Refused}
		base, err := lc.admin_snapshot(&loc)
		if err != .None {return inspect_settings_error(err)}
		record: ca.Record
		if !ca.decode(lc.admin_string(&base.settings.admin), &record) {return .Refused}
		inspect_line(page, "%s  generation %d  settings revision %d", name, catalog.members[i].generation, base.settings.revision)
		tui.inspect_add(page, "Connection  local profile")
		if record.enabled == .Unset {
			tui.inspect_add(page, "HTTP server enabled  unconfigured")
		} else {
			inspect_line(page, "HTTP server enabled  %v", record.enabled == .True)
		}
		if record.port == 0 {
			tui.inspect_add(page, "HTTP server port  unconfigured")
		} else {
			inspect_line(page, "HTTP server port  %d", record.port)
		}
		tui.inspect_add(page, "Observed server status  unavailable")
		tui.inspect_add(page, "Monitor cadence  unavailable")
	}
	pins := [1]lc.Dir_Pin{pin}
	if tui.inspect_stopped(stop) || !lc.pins_unchanged(pins[:]) {return .Removed}
	i, found := lc.catalog_find(&catalog, active)
	if !found {return .Refused}
	guard: lc.Selection_Guard
	if !lc.selection_guard_open(&guard, root, catalog.revision, active, catalog.members[i].generation) {return .Refused}
	lc.selection_guard_close(&guard)
	return .Ready
}
