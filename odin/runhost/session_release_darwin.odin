#+build darwin
package runhost

// Checked releases of the descriptors and owner a session holds. A failed
// close does not change what was committed. It is kept on the session or report
// and only makes a successful exit nonzero.

import st "../runstore"
import "core:sys/posix"

// Closes one descriptor natively and says whether that succeeded. The
// descriptor is consumed either way and is never closed again.
@(private)
release_fd :: proc "contextless" (probe: st.Release_Probe, fd: i32) -> bool {
	return st.release_result(probe, posix.close(posix.FD(fd)) == .OK)
}

// Empties the slot, then closes it. True for an empty slot.
@(private)
release_slot :: proc "contextless" (probe: st.Release_Probe, slot: ^i32) -> bool {
	fd := slot^
	if fd < 0 {return true}
	slot^ = -1
	return release_fd(probe, fd)
}

@(private)
session_close_fd :: proc(s: ^Session, slot: ^i32) -> bool {
	ok := release_slot(s.platform.release_probe, slot)
	if !ok {s.cleanup_failed = true}
	return ok
}

// Closes the store owner once. False when a release of this owner failed,
// now or after one of its earlier publications.
@(private)
session_close_owner :: proc(s: ^Session) -> bool {
	if !s.owner_live {return true}
	s.owner_live = false
	ok := st.close(&s.owner, s.token).reason == .None
	if !ok {s.cleanup_failed = true}
	return ok
}

// A fresh acquisition forgets the probe of the one before it. Only a test build
// has one to hand on.
@(private)
session_arm_owner :: proc(s: ^Session) {
	when st.RELEASE_FAULTS {s.owner.release_probe = s.platform.release_probe}
}

// Releases everything this session holds of the store before another owner
// opens the run. False stops the handoff.
@(private)
session_release_store :: proc(s: ^Session) -> bool {
	ok := session_close_owner(s)
	if !session_close_fd(s, &s.host_fd) {ok = false}
	if !session_close_fd(s, &s.root_fd) {ok = false}
	return ok
}
