package main

// Independent public importer. It reopens a synthetic catalog after the writer
// process has exited and prints committed facts through public readback only.
//
//   consumer CONFIG_DIR STORE_DIR ID:SEQUENCE ...

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import catalog "../../../odin/catalog"

open_directory :: proc(path: string) -> (i32, u64, u64) {
	name, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {
		os.exit(2)
	}
	fd := i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	st: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK {
		os.exit(2)
	}
	return fd, u64(st.st_dev), u64(st.st_ino)
}

main :: proc() {
	if len(os.args) < 4 {
		os.exit(2)
	}
	config, config_device, config_inode := open_directory(os.args[1])
	store, device, inode := open_directory(os.args[2])
	root := catalog.Verified_Root{store_fd = store, config_fd = config, device = device, inode = inode, config_device = config_device, config_inode = config_inode}
	owner, err := catalog.open(root, .Existing, context.allocator)
	if err != .None {
		fmt.eprintln(err)
		os.exit(1)
	}
	defer _ = catalog.close(&owner)
	caller := catalog.Caller{principal = "consumer", read = true}
	digits := "0123456789abcdef"
	for arg in os.args[3:] {
		cut := strings.index_byte(arg, ':')
		if cut <= 0 {
			os.exit(2)
		}
		sequence, ok := strconv.parse_i64(arg[cut+1:])
		if !ok {
			os.exit(2)
		}
		key := catalog.Snapshot{authority = owner.root.authority, id = arg[:cut], sequence = sequence}
		facts, facts_err := catalog.revision_facts(&owner, caller, key)
		if facts_err != .None {
			fmt.eprintln(facts_err)
			os.exit(1)
		}
		digest: [64]u8
		for b, i in facts.revision {
			digest[2*i] = digits[int(b >> 4)]
			digest[2*i+1] = digits[int(b & 15)]
		}
		fmt.printfln("%s %d %v %v %d %s", arg[:cut], sequence, facts.active, facts.role, facts.commit, string(digest[:]))
	}
}
