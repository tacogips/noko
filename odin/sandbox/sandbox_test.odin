#+test
package sandbox

// The pure rules. Expected values are written by hand from
// docs/migration/noko-sandbox.md, sections 5 to 7.

import "core:strings"
import "core:testing"

@(private = "file")
expect_clean :: proc(t: ^testing.T, input, want: string) {
	buf: [PATH_BUF]u8
	got, ok := clean_path(input, buf[:])
	testing.expectf(t, ok, "%q was refused", input)
	testing.expectf(t, got == want, "%q became %q, want %q", input, got, want)
}

@(private = "file")
expect_refused :: proc(t: ^testing.T, input: string) {
	buf: [PATH_BUF]u8
	got, ok := clean_path(input, buf[:])
	testing.expectf(t, !ok, "%q was accepted as %q", input, got)
}

@(test)
paths_are_cleaned :: proc(t: ^testing.T) {
	expect_clean(t, "/a//b/./c/", "/a/b/c")
	expect_clean(t, "/tmp/x", "/private/tmp/x")
	expect_clean(t, "/var/x", "/private/var/x")
	expect_clean(t, "/etc", "/private/etc")
	expect_clean(t, "/tmpx", "/tmpx")
	expect_clean(t, "/a/tmp", "/a/tmp")
	for bad in ([]string{"", "a", "/", "/./", "/a/../b", "/a\nb", "/a\x7f", "/a\xff"}) {
		expect_refused(t, bad)
	}
	longest := strings.concatenate({"/", strings.repeat("a", 1022, context.temp_allocator)}, context.temp_allocator)
	testing.expect_value(t, len(longest), 1023)
	expect_clean(t, longest, longest)
	expect_refused(t, strings.concatenate({longest, "a"}, context.temp_allocator))
}

@(test)
inside_compares_components :: proc(t: ^testing.T) {
	testing.expect(t, inside("/a/b", "/a"))
	testing.expect(t, inside("/a/b", "/a/b"))
	testing.expect(t, !inside("/a/bc", "/a/b"))
	testing.expect(t, !inside("/a", "/a/b"))
}

@(test)
user_names_follow_the_rule :: proc(t: ^testing.T) {
	refused := []string {
		"", "BAD=KEY", "3X", "A-B", "HOME", "TMPDIR", "TMP", "TEMP", "NOKO_SOCKET_PATH", "NOKO_API_URL",
		"NOKO_BIN_PATH", "NOKO_STATE_DIR", "NOKO_WORKFLOW_WORKING_DIR", "NOKO_ARTIFACT_DIR",
		"RIELA_ADDON_STATE_DIR", "VEMNA_ADDON_STATE_DIR", "LD_PRELOAD", "DYLD_INSERT_LIBRARIES",
		"NOKO_PLUGIN_ROOT", "NOKO_SANDBOX_X", "NOKO_CONTAINER_X", "NOKO_DEFAULT_CONTAINER_X",
		"RIELA_SANDBOX_X", "RIELA_CONTAINER_X",
	}
	for name in refused {
		testing.expectf(t, !user_env_name(name), "%q was accepted", name)
	}
	for name in ([]string{"PATH", "_x", "LDX", "NOKO_X", "a1"}) {
		testing.expectf(t, user_env_name(name), "%q was refused", name)
	}
}

@(test)
host_names_keep_the_private_folders :: proc(t: ^testing.T) {
	testing.expect(t, host_env_name("NOKO_PLUGIN_ROOT"))
	for name in ([]string{"HOME", "TMPDIR", "TMP", "TEMP", "DYLD_X", "LD_X", "", "A=B"}) {
		testing.expectf(t, !host_env_name(name), "%q was accepted", name)
	}
}

@(private = "file")
GOLDEN_START :: `(version 1)
(deny default)
(allow process-fork)
(allow process-exec)
(allow signal (target same-sandbox))
(allow sysctl-read)
(allow file-read-metadata)
(allow file-read-data (literal "/"))
(allow file-read-data (literal "/System"))
(allow file-read-data (literal "/c"))
(allow file-read-data (literal "/private"))
(allow file-read-data (literal "/private/var"))
(allow file-read-data (literal "/private/var/db"))
(allow file-read-data (literal "/s"))
(allow file-read-data (literal "/usr"))
(allow file-read* (subpath "/System/Library"))
(allow file-read* (subpath "/bin"))
(allow file-read* (subpath "/c/k"))
(allow file-read* (subpath "/private/var/db/timezone"))
(allow file-read* (subpath "/r"))
(allow file-read* (subpath "/sbin"))
(allow file-read* (subpath "/usr/bin"))
(allow file-read* (subpath "/usr/lib"))
(allow file-read* (subpath "/usr/share"))
(allow file-read* (subpath "/s/x"))
(allow file-write* (subpath "/s/x"))
(deny process-exec (subpath "/s/x"))
(allow file-read* (subpath "/w"))
(allow file-write* (subpath "/w"))
(deny process-exec (subpath "/w"))
(allow file-read* (literal "/dev/null"))
(allow file-read* (literal "/private/etc/hosts"))
(allow file-read* (literal "/private/etc/protocols"))
(allow file-read* (literal "/private/etc/services"))
(allow file-read* (literal "/private/etc/ssl/cert.pem"))
(allow file-read* (literal "/private/etc/ssl/openssl.cnf"))
(allow file-read* (literal "/private/var/run/resolv.conf"))
(allow file-write-data (literal "/dev/null"))
(deny file-write* (subpath "/c/k"))
`

@(private = "file")
GOLDEN_EGRESS :: `(allow network-outbound (remote ip))
(allow mach-lookup (global-name "com.apple.trustd.agent"))
(allow mach-lookup (global-name "com.apple.SystemConfiguration.configd"))
(allow network-outbound (local unix-socket (literal "/private/var/run/mDNSResponder")))
`

@(private = "file")
GOLDEN_END :: `(deny file* (subpath "/a/op"))
(deny network-outbound (local unix-socket (subpath "/a/op")))
`

@(test)
profile_matches_the_golden_text :: proc(t: ^testing.T) {
	// Unsorted and repeated on purpose.
	reads := []string{"/r", "/r"}
	credentials := []string{"/c/k"}
	writes := []string{"/w", "/s/x", "/w"}
	reserved := []string{"/a/op", "/a/op"}
	grants := Grants{reads = reads, credentials = credentials, writes = writes, reserved = reserved}
	for egress in ([]bool{false, true}) {
		grants.egress = egress
		profile, why := render(grants, context.allocator)
		defer delete(profile)
		testing.expect_value(t, why, Reason.None)
		want := strings.concatenate(
			{GOLDEN_START, egress ? GOLDEN_EGRESS : "", GOLDEN_END}, context.temp_allocator)
		testing.expect_value(t, profile, want)
	}
}

@(test)
profile_escapes_paths :: proc(t: ^testing.T) {
	odd := []string{`/q"b\s`}
	profile, why := render({reads = odd}, context.allocator)
	defer delete(profile)
	testing.expect_value(t, why, Reason.None)
	testing.expect(t, strings.contains(profile, `(allow file-read* (subpath "/q\"b\\s"))`))
	for bad in ([]string{"a/b", "/a\nb", ""}) {
		list := []string{bad}
		text, reason := render({writes = list}, context.allocator)
		testing.expect_value(t, reason, Reason.Bad_Path)
		testing.expect_value(t, text, "")
	}
}

@(private = "file")
Row :: struct {
	phase: Phase,
	cause: Cause,
	facts: Facts,
	next:  Phase,
	then:  Cause,
	act:   Act,
}

@(test)
machine_follows_the_table :: proc(t: ^testing.T) {
	rows := []Row {
		{.Running, .None, {exited = true}, .Killing, .Exited, .Kill_Group},
		{.Running, .None, {cancel = true}, .Stopping, .Cancelled, .Term_Group},
		{.Running, .None, {deadline = true}, .Stopping, .Timeout, .Term_Group},
		{.Running, .None, {exited = true, cancel = true}, .Killing, .Exited, .Kill_Group},
		{.Running, .None, {}, .Running, .None, .Wait},
		{.Stopping, .Timeout, {exited = true, group = .Ending}, .Killing, .Timeout, .Kill_Group},
		{.Stopping, .Timeout, {exited = true, group = .Gone}, .Killing, .Timeout, .Kill_Group},
		{.Stopping, .Cancelled, {grace_over = true}, .Killing, .Cancelled, .Kill_Group},
		{.Stopping, .Cancelled, {exited = true, group = .Live}, .Stopping, .Cancelled, .Wait},
		{.Killing, .Exited, {exited = true, group = .Ending}, .Confirming, .Exited, .Reap},
		{.Killing, .Exited, {exited = true, group = .Live, kill_over = true}, .Lost, .Exited, .Wait},
		{.Killing, .Exited, {exited = true, group = .Live}, .Killing, .Exited, .Kill_Group},
		{.Killing, .Timeout, {group = .Ending}, .Killing, .Timeout, .Kill_Group},
		{.Confirming, .Exited, {exited = true, group = .Gone}, .Draining, .Exited, .Wait},
		{.Confirming, .Exited, {exited = true, group = .Ending, kill_over = true}, .Lost, .Exited, .Wait},
		{.Confirming, .Exited, {exited = true, group = .Ending}, .Confirming, .Exited, .Wait},
		{.Confirming, .Exited, {exited = true, group = .Live}, .Confirming, .Exited, .Wait},
		{.Draining, .Exited, {drained = true}, .Done, .Exited, .Wait},
		{.Draining, .Timeout, {drain_over = true}, .Done, .Timeout, .Wait},
		{.Draining, .Exited, {cancel = true, deadline = true}, .Draining, .Exited, .Wait},
		{.Done, .Exited, {cancel = true}, .Done, .Exited, .Wait},
		{.Lost, .Timeout, {group = .Gone}, .Lost, .Timeout, .Wait},
	}
	for row, i in rows {
		got, act := step({row.phase, row.cause}, row.facts)
		testing.expectf(t, got == Machine{row.next, row.then} && act == row.act, "row %d: %v %v", i, got, act)
	}
}
