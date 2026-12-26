package runstore

import "core:sys/posix"

// Releases through an owner. Every publication of the owner closes its
// descriptors here, natively and each exactly once. No caller chooses how.

// For a descriptor whose failed close refuses the operation itself, because
// nothing was selected yet. The caller reports the failure as its own reason.
// A nil owner closes the same way and observes nothing.
@(private)
owner_close_fd :: proc "contextless" (owner: ^Owner, fd: i32) -> bool {
	closed := posix.close(posix.FD(fd)) == .OK
	probe: Release_Probe
	if owner != nil {probe = owner.release_probe}
	return release_result(probe, closed)
}

// For a descriptor released after the outcome is settled. A failed close never
// undoes a commit: it stays on the owner until close reports it.
@(private)
owner_release_fd :: proc "contextless" (owner: ^Owner, fd: i32) {
	if !owner_close_fd(owner, fd) {owner.cleanup_failed = true}
}

// owner_close_fd as the Release of a pin that belongs to an owner; ctx is that
// owner.
@(private)
release_for_owner :: proc "contextless" (fd: i32, ctx: rawptr) -> bool {
	return owner_close_fd(cast(^Owner)ctx, fd)
}
