#+test
package catalog

import "core:testing"

@(test)
activation_decision_table :: proc(t: ^testing.T) {
 key := Snapshot{id = "demo", sequence = 2}
 stale := key
 stale.sequence = 1
 // Every combination of head flags, preconditions, desired bit and fence.
 for mask in 0..<512 {
  exists := mask & 1 != 0
  head := Head{key = key, ordinal = 1, live = mask & 2 != 0, user_owned = mask & 4 != 0, claimed = mask & 8 != 0, inactive = mask & 16 != 0}
  expected := stale if mask & 32 != 0 else key
  expected_active := mask & 64 != 0
  desired := mask & 128 != 0
  fence := mask & 256 != 0
  d := decide_activation(head, exists, expected, expected_active, desired, fence)
  want: Activation_Error
  switch {
  case !exists || !head.user_owned || !head.live: want = .Missing
  case head.claimed: want = .Reserved
  case expected != head.key || expected_active == head.inactive: want = .Conflict
  case !fence: want = .Pinned
  }
  testing.expect_value(t, d.error, want)
  if d.error != .None {
   testing.expect(t, !d.write && d.next == head)
   continue
  }
  testing.expect_value(t, d.next.inactive, !desired)
  testing.expect_value(t, d.write, desired == head.inactive)
  same := d.next
  same.inactive = head.inactive
  testing.expect(t, same == head, "a setter changes only the activation bit")
 }
}

@(test)
activation_launch_admission :: proc(t: ^testing.T) {
 head := Head{live = true}
 testing.expect_value(t, launch_admission(head, true), Launch_Admission.None)
 testing.expect_value(t, launch_admission(head, false), Launch_Admission.Missing)
 head.inactive = true
 testing.expect_value(t, launch_admission(head, true), Launch_Admission.Inactive)
 head.live = false
 testing.expect_value(t, launch_admission(head, true), Launch_Admission.Missing)
}

@(test)
activation_cli_forms :: proc(t: ^testing.T) {
 origin := "01000000000000000000000000000000/demo"
 snapshot := "01000000000000000000000000000000/demo/3"
 parsed, ok := activation_parse([]string{"deactivate", "demo"})
 testing.expect(t, ok && !parsed.json && !parsed.help && !parsed.request.active && parsed.request.id == "demo")
 testing.expect(t, !parsed.request.has_origin && !parsed.request.has_expected && !parsed.request.has_expected_active)
 parsed, ok = activation_parse([]string{"activate", "--scope", "user", "demo", "--origin-id", origin, "--output", "json", "--expected", snapshot, "--expected-active", "false"})
 testing.expect(t, ok && parsed.json && parsed.request.active && parsed.request.has_origin && parsed.request.origin.id == "demo")
 testing.expect(t, parsed.request.has_expected && parsed.request.expected.sequence == 3 && parsed.request.has_expected_active && !parsed.request.expected_active)
 parsed, ok = activation_parse([]string{"activate", "--help"})
 testing.expect(t, ok && parsed.help)
 invalid := [?][]string{
  {}, {"activate"}, {"enable", "demo"}, {"activate", "a", "b"}, {"activate", "../demo"},
  {"activate", "demo", "--scope", "project"}, {"activate", "demo", "--scope", "auto", "--scope", "auto"},
  {"activate", "demo", "--output", "yaml"}, {"activate", "demo", "--origin-id", snapshot},
  {"activate", "demo", "--origin-id", "demo"}, {"activate", "demo", "--expected", origin},
  {"activate", "demo", "--expected", "01000000000000000000000000000000/other/1"},
  {"activate", "demo", "--expected-active", "yes"}, {"activate", "demo", "--expected-active"},
  {"activate", "demo", "--reason", "x"}, {"activate", "--help", "demo"}, {"activate", "demo", "--help"},
 }
 for form in invalid {
  _, valid := activation_parse(form)
  testing.expect(t, !valid)
 }
}
