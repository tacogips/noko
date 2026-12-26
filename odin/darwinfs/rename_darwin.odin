#+build darwin
// Package darwinfs holds the Darwin file primitive that core does not offer and
// that the knowledge store, the search index and GC removal share.
// Gekko gap: descriptor-relative exclusive rename belongs in Gekko.
package darwinfs

foreign import darwinfs_libc "system:c"

@(default_calling_convention = "c")
foreign darwinfs_libc {
	@(private, link_name = "renameatx_np")
	darwinfs_renameatx_np :: proc(from_dir: i32, from: cstring, to_dir: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
RENAME_EXCL :: u32(0x00000004)

// Move `from` to the free name `to`. Whatever holds `to` is kept and the call
// fails. `errno` is that of the call.
rename_exclusive :: proc "contextless" (from_dir: i32, from: cstring, to_dir: i32, to: cstring) -> bool {
	return darwinfs_renameatx_np(from_dir, from, to_dir, to, RENAME_EXCL) == 0
}
