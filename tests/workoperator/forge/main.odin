// Writes one forged board image into a directory for the work operator gate:
// a corrupt hierarchy (a two-item cycle and an item naming a missing parent)
// carrying hostile stored text, next to a clean second topic. The image is
// encoded by the real store codec and written with mode 0600; nothing here
// is read by the operator except through the normal read path.
//
// usage: forge DIR   (DIR is an existing private directory)
package main

import wb "../../../odin/workboard"
import store "../../../odin/workboard/store"
import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"

topic :: proc(text: string) -> wb.Topic_ID {
	id, ok := wb.topic_make(text)
	if !ok {os.exit(1)}
	return id
}

must :: proc(st: ^wb.State, cmd: wb.Command) {
	r := wb.apply(st, st.version, cmd)
	if r.reason != .None {os.exit(1)}
}

main :: proc() {
	if len(os.args) != 2 {os.exit(2)}
	alpha, beta := topic("topic:alpha"), topic("topic:beta")
	st := wb.state_init()
	defer wb.state_release(&st)
	// ids: anchor 1, a 2, b 3 under a, orphan 4, hostile 5; beta anchor 6, task 7
	must(&st, wb.Create{topic = alpha, kind = .Folder, title = "cycle-a"})
	must(&st, wb.Create{topic = alpha, kind = .Folder, title = "cycle-b", parent = 2})
	must(&st, wb.Create{topic = alpha, kind = .Task, title = "orphan"})
	must(&st, wb.Create{topic = alpha, kind = .Task, title = "esc \x1b[31mred\x1b[0m c1 \u009b bidi ‮ line   end"})
	must(&st, wb.Add_Comment{task = 5, body = "note \x1b]0;title\x07 ‮"})
	must(&st, wb.Create{topic = beta, kind = .Task, title = "beta-clean"})
	// Corrupt history: a under b closes a cycle; the orphan names no parent.
	st.tasks[1].locations[0] = wb.Location{3, 0, true}
	st.tasks[1].count = 1
	st.tasks[3].locations[0].parent = 99

	image, why := store.encode(&st)
	if why != .None {os.exit(1)}
	defer delete(image)

	path := strings.clone_to_cstring(os.args[1])
	defer delete(path)
	dir := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {os.exit(1)}
	fd := posix.openat(dir, "board.img", {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {os.exit(1)}
	_ = posix.fchmod(fd, transmute(posix.mode_t)u16(0o600))
	total := int(len(image))
	done := 0
	for done < total {
		n := posix.write(fd, raw_data(image[done:]), c.size_t(total - done))
		if n <= 0 {os.exit(1)}
		done += int(n)
	}
	if posix.fsync(fd) != .OK {os.exit(1)}
	posix.close(fd)
	posix.close(dir)
}
