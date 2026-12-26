#+build darwin
// Descriptor-relative rename that never replaces: an existing destination of any
// type makes the call fail and both names stay as they were. There is no
// fallback to a replacing rename, also not on a filesystem without support.
// Gekko gap: this binding belongs in Gekko.
package renameexcl

import "core:sys/posix"

foreign import libsystem "system:c"

@(default_calling_convention = "c")
foreign libsystem {
	@(private, link_name = "renameatx_np")
	c_renameatx_np :: proc(from_dir: i32, from: cstring, to_dir: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
RENAME_EXCL :: u32(0x4)

// Move from to to in one step. On failure errno says why, EEXIST for an occupied
// destination. Both strings are borrowed for the call.
rename :: proc(from_dir: posix.FD, from: cstring, to_dir: posix.FD, to: cstring) -> bool {
	return c_renameatx_np(i32(from_dir), from, i32(to_dir), to, RENAME_EXCL) == 0
}
