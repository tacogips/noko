#+test
#+build darwin
package desktopjobs

import "core:testing"
import app "../appmodel"

@(test)
future_reload_binding_freezes_cohort_without_reserving_session :: proc(t: ^testing.T) {
	profile, _ := app.desktop_text("default")
	identity, _ := app.desktop_text("nightly")
	instance := app.Desktop_Instance{
		root = {device = 1, inode = 2}, profile = profile, identity = identity, scope = .User,
		revision = 1, selected = true, selection_revision = 1,
		birth = {revision = {0 = 1}, instance = {0 = 2}}, digests = {revision = {0 = 1}, instance = {0 = 2}},
	}
	args := [?]string{"instance", "reload", "--store", "/private/fixture/.noko/nokoapp/instances",
		"--profile", "default", "--scope", "user", "--identity", "nightly", "--if-revision", "1",
		"--definition", "/private/fixture/reload.json"}
	ad := app.Desktop_Admission{
		choice = {mode = .Instance_Reload, instance = instance, active_count = 2, active_sessions = {1, 2, 0}},
		args = args[:],
	}
	ad.key.stamp.profile_n = u8(copy(ad.key.stamp.profile[:], "default"))
	reviewed := Reviewed{replacement = {revision = {0 = 3}, instance = {0 = 4}}, deadline_ms = 2000}
	b, duration, ok := binding_of(&ad, "/private/fixture", reviewed)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, duration, 2000)
	testing.expect_value(t, b.number, 0)
	testing.expect_value(t, b.revision, instance.revision)
	testing.expect_value(t, b.active_count, 2)
	testing.expect_value(t, b.active, ad.choice.active_sessions)
	testing.expect_value(t, b.plan_revision, instance.digests.revision)
	testing.expect_value(t, b.plan_instance, instance.digests.instance)
	testing.expect_value(t, b.replacement_revision, reviewed.replacement.revision)
	testing.expect_value(t, b.replacement_instance, reviewed.replacement.instance)

	for invalid in ([5][3]u64{{0, 2, 0}, {2, 1, 0}, {2, 2, 0}, {1, 2, 3}, {1, max(u64), 0}}) {
		ad.choice.active_sessions = invalid
		_, _, valid := binding_of(&ad, "/private/fixture", reviewed)
		testing.expect(t, !valid)
	}
	ad.choice.active_sessions = {1, 2, 0}
	ad.choice.next_session = 3
	_, _, reserved := binding_of(&ad, "/private/fixture", reviewed)
	testing.expect(t, !reserved)
	ad.choice.next_session = 0
	_, _, missing := binding_of(&ad, "/private/fixture", {})
	testing.expect(t, !missing)

	// Concurrent Run still requires a proposed session after the cohort.
	args[1] = "run"
	args[12] = "--wait"
	ad.args = args[:13]
	ad.choice.mode = .Instance_Concurrent
	ad.choice.next_session = 2
	_, _, collides := binding_of(&ad, "/private/fixture", reviewed)
	testing.expect(t, !collides)
	ad.choice.next_session = 3
	run, _, accepted := binding_of(&ad, "/private/fixture", reviewed)
	testing.expect(t, accepted)
	testing.expect_value(t, run.number, 3)
}
