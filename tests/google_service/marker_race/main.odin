package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import intent "../../../odin/connectors/googleservice/intent"

race :: proc() -> int {
	if len(os.args) != 3 || (os.args[2] != "a" && os.args[2] != "b") {return 2}
	path, err := strings.clone_to_cstring(os.args[1], context.temp_allocator)
	if err != nil {return 2}
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return 2}
	result := contend(dir, os.args[2] == "a")
	if posix.close(dir) != .OK {return 2}
	// Outcome is one line of fixture data. No provider can be reached here.
	fmt.println(result)
	return 0 if result != .Uncertain else 2
}

contend :: proc(dir: posix.FD, first: bool) -> intent.Consumption {
	mine, peer := cstring("b.ready"), cstring("a.ready")
	if first {mine, peer = peer, mine}
	ready := posix.openat(dir, mine, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if ready < 0 || posix.close(ready) != .OK {return .Uncertain}
	limit := time.tick_add(time.tick_now(), 5 * time.Second)
	for time.tick_diff(time.tick_now(), limit) > 0 {
		info: posix.stat_t
		if posix.fstatat(dir, peer, &info, {.SYMLINK_NOFOLLOW}) == .OK {
			return intent.consume_at(dir, {0 = 1}, {0 = 2})
		}
		if posix.errno() != .ENOENT {return .Uncertain}
		time.sleep(time.Millisecond)
	}
	return .Uncertain
}

main :: proc() {
	os.exit(race())
}
