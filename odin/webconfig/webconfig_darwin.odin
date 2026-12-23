#+build darwin
// Package webconfig is the read-only Darwin adapter between the shared
// configuration owner and the loopback web host. It copies checked scalar
// facts out of one locked transaction. It never commits, migrates, repairs or
// searches HOME. See docs/migration/noko-web-bootstrap-values.md.
package webconfig

import "core:sys/posix"
import ca "../configadmin"
import lc "../localconfig"
import lw "../localweb"

@(private)
Identity :: struct {
	device, inode: u64,
}

// One launch grant. root and profile are borrowed for the serving lifetime.
// The value is immutable after open, so a reader thread may copy it.
Source :: struct {
	root, profile: string,
	pinned:        Identity,
}

// The structural check of the grant spelling. No I/O.
root_admitted :: proc(root: string) -> bool {
	_, reason := lc.resolve(root, lc.CATALOG_DEFAULT_PROFILE)
	return reason == .None
}

// One transaction. The lock is released before this returns.
@(private)
load :: proc(root, profile: string) -> (desired: lw.Desired, found: Identity, ok: bool) {
	txn: lc.Owner_Txn
	if lc.owner_begin(root, &txn) != .Admit {return}
	defer lc.owner_end(&txn)
	if !txn.adopted {return}
	info: posix.stat_t
	if posix.fstat(posix.FD(txn.fd), &info) != .OK {return}
	state := txn.state
	if lc.name_string(&state.active) != profile {return}
	if state.revision < 1 || state.revision > lc.SHARED_MAX_REVISION {return}
	desired = lw.desired_facts(state.port, ca.DEFAULT_PORT, state.enabled == .True, u64(state.revision))
	return desired, {u64(info.st_dev), u64(info.st_ino)}, true
}

// Validate the grant at launch and pin the root identity.
open :: proc(root, profile: string) -> (source: Source, ok: bool) {
	if !root_admitted(root) {return {}, false}
	_, identity := load(root, profile) or_return
	return {root, profile, identity}, true
}

// Read afresh. A replaced root, a changed active profile or any unreadable
// state is refused.
read :: proc(source: Source) -> (desired: lw.Desired, ok: bool) {
	found: Identity
	desired, found = load(source.root, source.profile) or_return
	if found != source.pinned {return {}, false}
	return desired, true
}
