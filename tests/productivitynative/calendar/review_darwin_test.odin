package saved_calendar_test

import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import cal "../../../odin/connectors/calendar"
import review "../../../odin/connectors/productivityreview"

@(test)
expiration_and_physical_claim_survive_reopen :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil && string(tmp) != "", "a private TMPDIR is required") {return}
	template, err := strings.concatenate({string(tmp), "/calendar-review.XXXXXXXX"}, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(template)
	buf: [posix.PATH_MAX]u8
	if !testing.expect(t, len(template) < len(buf)) {return}
	copy(buf[:], template)
	if !testing.expect(t, posix.mkdtemp(raw_data(buf[:])) != nil) {return}
	defer os.remove_all(string(buf[:len(template)]))
	app := posix.open(cstring(&buf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, app >= 0) {return}
	defer posix.close(app)
	r: cal.Review_Store
	if !testing.expect(t, cal.review_open(app, true, &r)) {return}
	defer cal.review_close(&r)

	a: mem.Dynamic_Arena
	mem.dynamic_arena_init(&a)
	defer mem.dynamic_arena_destroy(&a)
	allocator := mem.dynamic_arena_allocator(&a)
	p, prepare := cal.prepare_saved({id = .Delete, args = #partial {.Calendar = "primary", .Event = "fixture"}}, "calendar", allocator)
	if !testing.expect_value(t, prepare, cal.Status.Ok) {return}
	subject := review.Subject{family = .Calendar, operation = "calendar.delete", binding = {0 = 1},
		preview = {0 = 2}, request = cal.saved_request_digest(&p)}
	frozen, freeze := cal.freeze_saved(&p, allocator)
	if !testing.expect_value(t, freeze, cal.Status.Ok) {return}
	approval, saved := cal.review_save(&r, subject, &frozen, 1000)
	if !testing.expect(t, saved) {return}
	status, _ := cal.review_status(&r, &approval, 999)
	testing.expect_value(t, status, review.State.Unavailable)
	status, _ = cal.review_status(&r, &approval, 1299)
	testing.expect_value(t, status, review.State.Ready)
	physical := review.Physical{policy = {0 = 3}, inode = 40, run = 21, serial = 1}
	testing.expect(t, !cal.review_consume(&r, &approval, physical, &frozen, 1300))
	status, _ = cal.review_status(&r, &approval, 1300)
	testing.expect_value(t, status, review.State.Expired)
	testing.expect(t, cal.review_recovery_valid(&r, &approval))

	approval, saved = cal.review_save(&r, subject, &frozen, 1301)
	if !testing.expect(t, saved && cal.review_consume(&r, &approval, physical, &frozen, 1301)) {return}
	if !testing.expect(t, cal.review_close(&r) && cal.review_open(app, false, &r)) {return}
	loaded, verified := cal.review_load(&r, approval.id)
	if !testing.expect(t, verified && loaded == approval) {return}
	other := physical
	other.serial += 1
	testing.expect(t, !cal.review_unused(&r, &loaded) && !cal.review_consume(&r, &loaded, other, &frozen, 1302))
	testing.expect(t, cal.review_dispatch_matches(&r, &loaded, physical))
	testing.expect(t, !cal.review_dispatch_matches(&r, &loaded, other))
	status, _ = cal.review_status(&r, &loaded, 1302)
	testing.expect_value(t, status, review.State.Unknown)
	receipt := review.Receipt{state = .Rejected}
	testing.expect(t, !cal.review_finish(&r, &loaded, other, receipt))
	testing.expect(t, cal.review_finish(&r, &loaded, physical, receipt))
	final_status, result := cal.review_status(&r, &loaded, 1302)
	testing.expect(t, final_status == .Rejected && result == receipt)
}
