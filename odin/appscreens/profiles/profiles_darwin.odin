#+build darwin
// The profile catalog of ~/.noko/nokoapp/profiles as the screens of the Noko app
// read it. Reading creates and changes nothing.
// docs/migration/noko-app-instances.md, section 6.2.
package screenprofiles

import "core:sys/posix"

import appmodel "../../appmodel"
import approot "../../approot"
import lc "../../localconfig"

State :: enum u8 {
	Ready,
	Absent, // no profile was made yet; the active one is "default"
	Busy, // another command holds the catalog
	Refused, // problem says why
}

// Large: callers keep it on the heap and pass a pointer.
Observed :: struct {
	state:   State,
	catalog: lc.Catalog, // Absent, Busy and Refused: catalog_initial
	problem: appmodel.Problem, // Refused only
}

@(private)
DAMAGED :: "The profile settings are damaged or not private. Look in ~/.noko/nokoapp/profiles or run: noko doctor"

// How a folder opened for one observation is released. close nil: posix, else a
// check's. Store.user of the two screens points to one in a check and is nil in
// production.
Release :: struct {
	user:  rawptr, // lifetime: the maker's, as long as the store
	close: proc(user: rawptr, fd: i32) -> bool, // the number is gone either way
}

// The release a store's user names.
release_of :: proc "contextless" (user: rawptr) -> Release {
	return (^Release)(user)^ if user != nil else Release{}
}

// One release. A failed one is never repeated.
release_folder :: proc(release: Release, fd: i32) -> bool {
	if release.close == nil {return posix.close(posix.FD(fd)) == .OK}
	return release.close(release.user, fd)
}

// The name of the active profile. Borrows o.
active_name :: proc "contextless" (o: ^Observed) -> string {
	return string(o.catalog.active.buf[:o.catalog.active.n])
}

// The profiles root, written into buf.
root :: proc(home: string, buf: []u8) -> (string, bool) {
	return approot.locate(home, .Profiles, buf)
}

@(private)
refuse :: proc(out: ^Observed, text: string) {
	lc.catalog_initial(&out.catalog)
	out.state = .Refused
	appmodel.problem_set(&out.problem, text)
}

@(private)
refuse_folder :: proc(out: ^Observed, why: approot.Refusal) {
	if why.cause == .None {
		refuse(out, "The profiles folder cannot be read.")
		return
	}
	text: [appmodel.MAX_PROBLEM]u8
	n := copy(text[:], "The profiles folder cannot be used: ")
	n += copy(text[n:], why.part)
	n += copy(text[n:], " ")
	n += copy(text[n:], approot.cause_text(why.cause))
	n += copy(text[n:], ".")
	refuse(out, string(text[:n]))
}

// True for a private root that holds neither an index nor the default profile,
// which is what a command finds before the first profile is made.
@(private)
fresh_root :: proc(path: string) -> bool {
	if lc.root_adopted(path) {return false}
	index: [approot.MAX_PATH + 16]u8
	n := copy(index[:], path)
	if n + 1 + len(lc.CATALOG_NAME) >= len(index) {return false}
	n += copy(index[n:], "/")
	n += copy(index[n:], lc.CATALOG_NAME)
	index[n] = 0
	st: posix.stat_t
	if posix.lstat(cstring(&index[0]), &st) == .OK || posix.errno() != .ENOENT {return false}
	loc, reason := lc.resolve(path, lc.CATALOG_DEFAULT_PROFILE)
	if reason != .None {return false}
	diagnosis := lc.diagnose(&loc)
	return diagnosis.status[.Root] == .Ready && diagnosis.status[.Profile] == .Missing
}

observe :: proc(home: string, out: ^Observed, release := Release{}) {
	out^ = {}
	lc.catalog_initial(&out.catalog)
	fd, status, why := approot.open_explained(home, .Profiles, false)
	switch status {
	case .Ready:
		if !release_folder(release, fd) {
			refuse(out, "The profiles folder could not be closed.")
			return
		}
	case .Absent:
		out.state = .Absent
		return
	case .No_Home:
		refuse(out, "HOME is not set.")
		return
	case .Unsafe, .IO:
		refuse_folder(out, why)
		return
	}
	buf: [approot.MAX_PATH]u8
	path, ok := root(home, buf[:])
	if !ok {
		refuse(out, DAMAGED)
		return
	}
	reason := lc.catalog_observe(path, &out.catalog)
	if reason == .None {
		out.state = .Ready
		return
	}
	// out must always hold a valid catalog.
	lc.catalog_initial(&out.catalog)
	if reason == .Busy {
		out.state = .Busy
		return
	}
	if fresh_root(path) {
		out.state = .Absent
		return
	}
	refuse(out, DAMAGED)
}

// Materialize only the implicit default after an explicit, fenced Absent
// operation. Scratch is caller-owned and holds the second observation.
bootstrap :: proc(home: string, scratch: ^Observed, release := Release{}) -> lc.Reason {
	buf: [approot.MAX_PATH]u8
	path, located := root(home, buf[:])
	if !located {return .Unsafe}
	fd, status, _ := approot.open_explained(home, .Profiles, true)
	if status != .Ready {return .Unsafe}
	if !release_folder(release, fd) {return .IO}

	observe(home, scratch, release)
	switch scratch.state {
	case .Ready: return .Exists
	case .Busy: return .Busy
	case .Refused: return .Unsafe
	case .Absent:
		loc, reason := lc.resolve(path, lc.CATALOG_DEFAULT_PROFILE)
		if reason != .None {return reason}
		_, initialized := lc.init(&loc)
		return initialized
	}
	return .Unsafe
}
