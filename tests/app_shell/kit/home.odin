#+build darwin
// Shared by the drivers of the five app suites. Test code only. No driver mode
// runs before check_home accepted its HOME.
package kit

import "core:mem"
import "core:strings"
import "core:sys/posix"

Home_Error :: enum u8 {
	None,
	Not_Child, // not one plain name directly below the scratch folder
	Missing,
	Not_Private, // a link, no directory, another user's or open to others
	Memory,
}

// HOME must be a direct child of the scratch folder that exists, is a real
// directory of this user and is closed to everyone else. A HOME that is a link
// is refused wherever it leads. Both paths are borrowed for the call.
check_home :: proc(home, scratch: string, a: mem.Allocator) -> Home_Error {
	if len(scratch) < 2 || scratch[0] != '/' || len(home) <= len(scratch) + 1 {return .Not_Child}
	if home[:len(scratch)] != scratch || home[len(scratch)] != '/' {return .Not_Child}
	name := home[len(scratch) + 1:]
	if name == "." || name == ".." {return .Not_Child}
	if strings.index_byte(name, '/') >= 0 || strings.index_byte(home, 0) >= 0 {return .Not_Child}
	// A ".." in the scratch folder would move the folder that is meant.
	rest := scratch
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {return .Not_Child}
	}
	path, err := strings.clone_to_cstring(home, a)
	if err != nil {return .Memory}
	defer delete(path, a)
	st: posix.stat_t
	if posix.lstat(path, &st) != .OK {return .Missing}
	if !posix.S_ISDIR(st.st_mode) || st.st_uid != posix.getuid() {return .Not_Private}
	if st.st_mode & {.IRGRP, .IWGRP, .IXGRP, .IROTH, .IWOTH, .IXOTH} != {} {return .Not_Private}
	return .None
}
