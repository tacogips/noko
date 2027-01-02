#+test
#+build darwin
package connector_auth

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import secret "../secret"

// Two records of the first format with one account, state, generation and
// scopes, told apart by their tokens only.
@(private = "file")
LEGACY_A :: "noko-credential 1\ngeneration 1\nstate active\nservice gmail\naccount forced\n" +
	"subject \nscopes send\nclient-id cid\nclient-private \nexpires-at 0\naccess forced-access-a\nrefresh forced-refresh-a\nend\n"

@(private = "file")
Counting :: struct {
	calls:  int,
	result: Refresh_Result,
}

@(private = "file")
counted_refresh :: proc(ctx: rawptr, g: ^Grant, out: ^Refreshed) -> Refresh_Result {
	c := (^Counting)(ctx)
	c.calls += 1
	if c.result != .Ok {return c.result}
	out.access, _ = secret.make_secret("forced-next")
	out.expires_at = 5000
	return .Ok
}

// In one step, as the store does: the new text is another file.
@(private = "file")
install :: proc(t: ^testing.T, root, text: string) {
	temporary := fmt.tprintf("%s/gmail/swap.new", root)
	mode := os.Permissions{.Read_User, .Write_User}
	testing.expect(t, os.write_entire_file(temporary, text, mode) == nil)
	testing.expect(t, os.change_mode(temporary, mode) == nil)
	testing.expect(t, os.rename(temporary, fmt.tprintf("%s/gmail/forced.cred", root)) == nil)
}

@(private = "file")
record_text :: proc(t: ^testing.T, root: string) -> string {
	data, err := os.read_entire_file(fmt.tprintf("%s/gmail/forced.cred", root), context.temp_allocator)
	testing.expect(t, err == nil)
	return string(data)
}

// The pinned descriptor no longer leads to the file it was taken from. A number
// that another test reused since then names another file.
@(private = "file")
released :: proc(pin: Pinned) -> bool {
	s: posix.stat_t
	return posix.fstat(posix.FD(pin.fd), &s) != .OK || s.st_dev != pin.dev || s.st_ino != pin.ino
}

// Begins a forced attempt that has to wait for the lock.
@(private = "file")
forced_begin :: proc(t: ^testing.T, attempt: ^Attempt, s: ^Store, a: Acquire, summary: ^Summary) {
	next, early, st := attempt_begin(attempt, s, a, summary)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, next, Next.Lock)
	testing.expect(t, early == Lease{})
}

@(private = "file")
refused_replacement :: proc(t: ^testing.T, s: ^Store, a: Acquire, c: ^Counting, root, seen, replacement: string) {
	for result in ([]Refresh_Result{.Ok, .Rejected}) {
		c.result, c.calls = result, 0
		install(t, root, seen)
		attempt: Attempt
		summary: Summary
		forced_begin(t, &attempt, s, a, &summary)
		install(t, root, replacement)
		testing.expect_value(t, attempt_lock(&attempt), Status.Ok)
		lease, st := attempt_finish(&attempt)
		testing.expect_value(t, st, Status.Conflict)
		testing.expect(t, lease == Lease{}, "a lease of a refusal")
		testing.expect(t, summary == Summary{}, "a summary of a refusal")
		testing.expect_value(t, c.calls, 0)
		testing.expect(t, record_text(t, root) == replacement, "the replacement changed")
		lease_destroy(&lease)
		summary_destroy(&summary)
		attempt_abandon(&attempt)
	}
	c.result = .Ok
}

// Runs inside store_lifecycle, so that the test count of the gate stays.
@(private)
forced_refresh_is_for_the_record_first_read :: proc(t: ^testing.T, s: ^Store, root: string) {
	c := Counting{result = .Ok}
	a := Acquire{service = "gmail", account = "forced", now = proc(_: rawptr) -> i64 {return 1000}, refresh = counted_refresh, ctx = &c, force = true}
	legacy_b, _ := strings.replace_all(LEGACY_A, "-a\n", "-b\n", context.temp_allocator)
	testing.expect(t, legacy_b != LEGACY_A)

	// An identified, fresh and refreshable record at the same generation.
	access, aok := secret.make_secret("forced-access-id", context.temp_allocator)
	refresh_key, rok := secret.make_secret("forced-refresh-id", context.temp_allocator)
	testing.expect(t, aok && rok)
	generation, pst := put(s, "gmail", "forced", {scopes = "send", access = access, refresh_key = refresh_key})
	testing.expect_value(t, pst, Status.Ok)
	testing.expect_value(t, generation, 1)
	identified := record_text(t, root)

	// Another legacy record and an identified one both take a legacy record's
	// place: neither is sent, rejected or rewritten.
	refused_replacement(t, s, a, &c, root, LEGACY_A, legacy_b)
	refused_replacement(t, s, a, &c, root, LEGACY_A, identified)

	// An unchanged legacy record is refreshed once, into the second format with
	// no login.
	install(t, root, LEGACY_A)
	c.calls = 0
	lease, sum, st := acquire_with_summary(s, a)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, c.calls, 1)
	testing.expect_value(t, sum.generation, 2)
	testing.expect_value(t, sum.login, Login{})
	lease_destroy(&lease)
	summary_destroy(&sum)
	second_format := record_text(t, root)
	testing.expect(t, strings.has_prefix(second_format, "noko-credential 2\n"))
	// That zero-login form is bound to its file in the same way.
	other, _ := strings.replace_all(second_format, "forced-refresh-a", "forced-refresh-c", context.temp_allocator)
	testing.expect(t, other != second_format)
	refused_replacement(t, s, a, &c, root, second_format, other)
	refused_replacement(t, s, a, &c, root, second_format, identified)

	// A caller's zero login still matches nothing, and the pin is released.
	install(t, root, LEGACY_A)
	zero := a
	zero.bound = Login{}
	attempt: Attempt
	next, early, bst := attempt_begin(&attempt, s, zero)
	testing.expect_value(t, next, Next.Lock)
	testing.expect_value(t, bst, Status.Conflict)
	testing.expect(t, early == Lease{})
	pin := attempt.seen
	attempt_abandon(&attempt)
	testing.expect(t, pin.held && released(pin))

	// Given up before the lock, and cancelled while waiting for it.
	c.calls = 0
	forced_begin(t, &attempt, s, a, nil)
	pin = attempt.seen
	testing.expect(t, pin.held && !released(pin))
	attempt_abandon(&attempt)
	testing.expect(t, !attempt.seen.held && released(pin))
	attempt_abandon(&attempt)
	cancelled := a
	cancelled.cancelled = proc(_: rawptr) -> bool {return true}
	lease, sum, st = acquire_with_summary(s, cancelled)
	testing.expect_value(t, st, Status.Cancelled)
	testing.expect(t, lease == Lease{} && sum == Summary{})
	testing.expect_value(t, c.calls, 0)

	// Two forced refreshes of one known sign-in: the second takes the generation
	// that the first one stored, and nothing is sent twice.
	install(t, root, identified)
	first, second: Attempt
	forced_begin(t, &first, s, a, nil)
	testing.expect(t, !first.seen.held, "a known login needs no file")
	forced_begin(t, &second, s, a, nil)
	for attempt_in in ([]^Attempt{&first, &second}) {
		testing.expect_value(t, attempt_lock(attempt_in), Status.Ok)
		got, fst := attempt_finish(attempt_in)
		testing.expect_value(t, fst, Status.Ok)
		testing.expect_value(t, got.generation, 2)
		testing.expect_value(t, secret.expose(got.access), "forced-next")
		lease_destroy(&got)
		attempt_abandon(attempt_in)
	}
	testing.expect_value(t, c.calls, 1)
	testing.expect_value(t, delete_account(s, "gmail", "forced"), Status.Ok)
}
