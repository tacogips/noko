#+build darwin
package connector_transport

import "core:sys/posix"

// The caller pins and validates parent, then claims the exact dispatch from
// admission immediately before publication. The staging owner is a duplicate.
gmail_action_save_at :: proc(parent: posix.FD, leaf: string, data: []u8, admission: Save_Admission) -> Save_Result {
	if admission.allowed == nil {return .Failed}
	dir := posix.openat(parent, ".", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if dir < 0 {return .Failed}
	p: Part
	if !part_create_owned(&p, i32(dir), leaf, false, {}) {return .Failed}
	defer part_abort(&p)
	if !write_all(p.fd, data) {return .Failed}
	return part_commit(&p, admission = admission)
}
