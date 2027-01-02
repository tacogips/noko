package main

import "core:mem"
import "core:sys/posix"
import "core:testing"
import auth "../../../../odin/connectors/auth"
import journal "../../../../odin/connectors/intentstore"
import sa "../../../../odin/connectors/socialauth"
import soc "../../../../odin/connectors/soceffects"
import spec "../../../../odin/connectors/x/spec"

_ :: mem
_ :: posix
_ :: testing
_ :: auth
_ :: sa
_ :: soc
_ :: spec

when journal.RACE_AUDIT {
	@(test)
	x_race_drop_right_denies_apply_at_current_account_bind :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			env := fixture.host.account
			pin := posix.openat(fixture.dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, pin >= 0) {return}
			defer testing.expect(t, posix.close(pin) == .OK)
			before, observed := sa.observe(env, .X_Writer, "xw")
			defer auth.summary_destroy(&before)
			if !testing.expect_value(t, observed, .Ok) {return}
			approval := fixture.apply.approval
			original, inspected := soc.x_race_inspect(pin, approval.id, approval.confirm, {0 = 1}, nil)
			if !testing.expect(t, inspected && original.entries[.Preview].state == .Verified &&
			   original.entries[.Consumed].state == .Missing) {return}

			testing.expect(t, race_drop_create_post_right(env, 0, fixture.dir) != "")
			other := posix.FD(env.store.dir)
			testing.expect(t, race_drop_create_post_right(env, other, fixture.dir) != "")
			if !testing.expect_value(t, race_drop_create_post_right(env, pin, fixture.dir), "") {return}
			after, replaced := sa.observe(env, .X_Writer, "xw")
			defer auth.summary_destroy(&after)
			if !testing.expect_value(t, replaced, .Ok) {return}
			testing.expect(t, after.state == .Active && after.generation == before.generation + 1 &&
				after.login != {} && after.login != before.login && after.expires_at == before.expires_at &&
				after.subject == before.subject && after.scopes == before.scopes)
			rights := [1]sa.Right{{sa.Operation(spec.ID.delete_post), "delete_post"}}
			targets, roots := [1]string{""}, [1]string{""}
			expected, encoded := sa.policy_encode(race_create_post_policy(rights[:], targets[:], roots[:]), env.catalog, a)
			testing.expect(t, encoded == .Ok && after.policy == expected)
			testing.expect(t, race_drop_create_post_right(env, pin, fixture.dir) != "")
			current, reopened := sa.observe(env, .X_Writer, "xw")
			defer auth.summary_destroy(&current)
			testing.expect(t, reopened == .Ok && current == after)

			call := Race_Test_Call{fixture = fixture, a = a}
			race_test_mapping(t, fixture, race_apply, &call, proc(t: ^testing.T, slots: []journal.Race_Slot) {
				binds, admissions := 0, 0
				for slot in slots {
					#partial switch slot.code {
					case .Account_Bind:
						if slot.stage == 2 {
							binds += 1
							begin := slots[slot.operation - 1]
							testing.expect(t, begin.values[0] == i64(spec.ID.create_post) &&
								begin.values[1] == i64(spec.ID.create_post) && slot.result == i64(auth.Status.Conflict))
						}
					case .X_Admission:
						if slot.stage == 2 {
							admissions += 1
							testing.expect_value(t, slot.result, i64(soc.Category.Denied))
						}
					case .Journal_Read, .Journal_Create, .Private_Lock, .Exchange, .Dialed, .First_Write:
						testing.expectf(t, false, "unexpected operation after current-right denial: %v", slot.code)
					}
				}
				testing.expect(t, binds == 1 && admissions == 1)
			})
			testing.expect(t, call.code == 2 && call.result.category == .Denied &&
				call.result.phase == 0 && call.result.written == 0 && !call.result.durable)
			final, read := soc.x_race_inspect(pin, approval.id, approval.confirm, {0 = 1}, nil)
			testing.expect(t, read && final == original)
		}, right_control = true)
	}

	@(test)
	x_race_drop_right_refuses_other_writer_policy :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, _: mem.Allocator) {
			pin := posix.openat(fixture.dir, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, pin >= 0) {return}
			defer testing.expect(t, posix.close(pin) == .OK)
			env := fixture.host.account
			before, observed := sa.observe(env, .X_Writer, "xw")
			defer auth.summary_destroy(&before)
			if !testing.expect_value(t, observed, .Ok) {return}
			testing.expect(t, race_drop_create_post_right(env, pin, fixture.dir) != "")
			after, reopened := sa.observe(env, .X_Writer, "xw")
			defer auth.summary_destroy(&after)
			testing.expect(t, reopened == .Ok && before == after)
		})
	}
}
