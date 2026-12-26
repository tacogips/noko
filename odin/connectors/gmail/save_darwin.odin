#+build darwin
package gmail

// `attachment get --save`: one new private file with exactly the given bytes, or
// no file. The bytes go to a private sibling that gets the final name by an
// exclusive rename, so an interrupted write leaves no short file under that
// name, and a file that another writer put there is never removed. A file
// system without exclusive rename refuses the save.

import "core:strings"
import "core:sys/posix"
import transport "../transport"

// False when anything, a link included, already has the name. An early check so
// that nothing is downloaded in vain; save_new refuses it again atomically.
save_absent :: proc(path: string) -> bool {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return false}
	info: posix.stat_t
	return posix.lstat(cpath, &info) != .OK
}

// Creates path with mode 0600 and never replaces anything. probe is for tests.
save_new :: proc(path: string, data: []u8, probe: transport.Save_Probe = {}) -> (st: Status, reason: Reason) {
	replace := false
	when MUTANT == "save_replaces" {
		replace = true
	}
	switch transport.save_exclusive(path, data, replace, probe) {
	case .Ok:       return .Ok, .None
	case .Exists:   return .Invalid, .File_Exists
	case .Unsynced: return .Storage, .File_Unsynced
	case .Failed:
	}
	return .Storage, .File_Failed
}
