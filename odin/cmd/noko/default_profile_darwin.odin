#+build darwin
package main

// The default profile, HOME/.noko/nokoapp/profiles/default, used by provider,
// model and doctor when the profile pair is omitted. The path and the walk to
// it come from odin/approot. Reads create nothing.

import approot "../../approot"
import lc "../../localconfig"
import pv "../../providers"
import "core:sys/posix"

// HOME, empty when unset. Borrowed from the environment.
process_home :: proc() -> string {
	home := posix.getenv("HOME")
	return home == nil ? "" : string(home)
}

// Locator of the default profile. No IO.
default_profile_locator :: proc(home, actor: string) -> (lc.Locator, pv.Reason) {
	buf: [approot.MAX_PATH]u8
	root, ok := approot.locate(home, .Profiles, buf[:])
	if !ok {return {}, .Unsafe}
	// The locator copies root and name.
	return provider_resolve(root, approot.PROFILE_NAME, actor)
}

@(private = "file")
admission_reason :: proc(status: approot.Status) -> pv.Reason {
	switch status {
	case .Ready, .Absent: return .None
	case .No_Home: return .Bad_Locator
	case .Unsafe: return .Unsafe
	case .IO: return .IO
	}
	return .IO
}

@(private = "file")
init_reason :: proc(r: lc.Reason) -> pv.Reason {
	#partial switch r {
	case .None, .Exists: return .None
	case .Busy: return .Busy
	case .Unsafe: return .Unsafe
	case .Uncertain: return .Uncertain
	case .Invalid: return .Invalid
	}
	return .IO
}

default_provider_fresh :: proc(home: string, loc: ^lc.Locator) -> (bool, pv.Reason) {
	status := approot.admit(home, .Profiles, false)
	if r := admission_reason(status); r != .None {return false, r}
	buf: [approot.MAX_PATH]u8
	root, located := approot.locate(home, .Profiles, buf[:])
	if !located {return false, .Unsafe}
	fresh := status == .Absent || (!lc.root_adopted(root) && lc.diagnose(loc).status[.Profile] == .Missing)
	return fresh, .None
}

// provider_apply for the default profile, including the fresh state.
default_provider_apply :: proc(home: string, scope: ^Provider_Scope, cmd: ^pv.Command, out: ^pv.Snapshot) -> pv.Reason {
	out^ = {}
	fresh, reason := default_provider_fresh(home, &scope.loc)
	if reason != .None {return reason}
	writes := pv.is_write(cmd.op)
	if !fresh && !writes {return provider_apply(scope, cmd, out)}
	if fresh {
		// Decide against the empty profile before any directory is made.
		cmd.grant = scope.grant
		cmd.expected = scope.expected
		out^ = {}
		if r := pv.precheck(out, cmd); r != .None {return r}
		if !writes {return .None}
		created := approot.admit(home, .Profiles, true)
		if created != .Ready {return created == .Absent ? .IO : admission_reason(created)}
	}
	// A first writer may have stopped before publishing the settings.
	initialize := fresh
	if !initialize {
		_, found := lc.inspect(&scope.loc)
		initialize = found == .Missing
	}
	if initialize {
		_, made := lc.init(&scope.loc)
		if r := init_reason(made); r != .None {return r}
	}
	return provider_apply(scope, cmd, out)
}
