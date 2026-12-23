// An independent consumer of the public catalog API over a private fixture.
//
//   consumer import  CONFIG STORE ID FILE
//   consumer current CONFIG STORE ID      prints "VERSION REVISION" and the document
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import catalog "../../../odin/catalog"

directory :: proc(path: string) -> (i32, posix.stat_t) {
	name := strings.clone_to_cstring(path)
	defer delete(name)
	fd := i32(posix.open(name, {}))
	st: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK {os.exit(3)}
	return fd, st
}

run :: proc(args: []string) -> int {
	if len(args) < 4 {return 2}
	config_fd, cs := directory(args[1])
	defer posix.close(posix.FD(config_fd))
	store_fd, ds := directory(args[2])
	defer posix.close(posix.FD(store_fd))
	root := catalog.Verified_Root{store_fd = store_fd, config_fd = config_fd, device = u64(ds.st_dev), inode = u64(ds.st_ino), config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino)}
	owner, err := catalog.open(root, .Existing, context.allocator)
	if err != .None {return 1}
	defer _ = catalog.close(&owner)
	caller := catalog.Caller{principal = "local", read = true, source = true, author = true}
	switch args[0] {
	case "import":
		if len(args) != 5 {return 2}
		bytes, read_err := os.read_entire_file_from_path(args[4], context.allocator)
		if read_err != nil {return 1}
		defer delete(bytes)
		items := [1]catalog.Change_Item{{id = args[3], bytes = bytes}}
		request: catalog.Request_ID
		request[0] = 0xc0
		request[1] = u8(len(args[3]))
		request[2] = args[3][0]
		receipt, apply_err := catalog.apply(&owner, caller, request, {intent = .Import, items = items[:], reason = "consumer import"}, context.allocator)
		if apply_err != .None {return 1}
		catalog.release_receipt(&receipt)
	case "current":
		result, read_err := catalog.current_definition(&owner, caller, args[3], context.allocator)
		if read_err != .None {return 1}
		defer catalog.release_definition_result(&result)
		fmt.printfln("%d %d", result.version, result.revision)
		fmt.print(string(result.document))
	case:
		return 2
	}
	return 0
}

main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := run(os.args[1:])
	// Every catalog result must be released by its documented procedure.
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintfln("consumer: %d leaked, %d bad frees", len(track.allocation_map), len(track.bad_free_array))
		code = 4
	}
	os.exit(code)
}
