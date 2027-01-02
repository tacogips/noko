#+test
#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import lc "../../localconfig"
import local "../../quotaquery/local"
import cli "subscriptionargs"

@(private = "file")
test_subscription_pipe :: proc(t: ^testing.T) -> [2]posix.FD {
	pair: [2]posix.FD
	assert(testing.expect(t, posix.pipe(&pair) == .OK))
	for fd in pair {
		assert(testing.expect(t, fd >= 3 && posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC) == 0))
	}
	return pair
}

@(private = "file")
test_subscription_capture :: proc(t: ^testing.T, route: cli.Route, tail: []string,
	out, err: []u8, broken_stdout := false) -> (int, string, string) {
	output := test_subscription_pipe(t)
	errors := test_subscription_pipe(t)
	if broken_stdout {
		assert(testing.expect(t, posix.close(output[0]) == .OK))
	}
	defer if !broken_stdout {testing.expect(t, posix.close(output[0]) == .OK)}
	defer testing.expect(t, posix.close(errors[0]) == .OK)
	status := subscription_run(route, tail, output[1], errors[1])
	// Check ownership before reading to EOF. A leaked write end must not hang a test.
	assert(testing.expect(t, posix.fcntl(output[1], .GETFD) == -1 && posix.errno() == .EBADF))
	assert(testing.expect(t, posix.fcntl(errors[1], .GETFD) == -1 && posix.errno() == .EBADF))
	out_text := "" if broken_stdout else test_subscription_read(t, output[0], out)
	return status, out_text, test_subscription_read(t, errors[0], err)
}

@(private = "file")
test_subscription_read :: proc(t: ^testing.T, fd: posix.FD, buf: []u8) -> string {
	n := 0
	for n < len(buf) {
		room := buf[n:]
		got := posix.read(fd, raw_data(room), uint(len(room)))
		if got == 0 {return string(buf[:n])}
		if got < 0 && posix.errno() == .EINTR {continue}
		assert(testing.expect(t, got > 0))
		n += int(got)
	}
	testing.expect(t, false, "test stream exceeded its capture limit")
	return string(buf)
}

@(private = "file")
test_subscription_grant :: proc(t: ^testing.T, root, exe, cwd: string,
	rev: i64, generation, expiry: u64, audience := "local") -> posix.FD {
	pair := test_subscription_pipe(t)
	frame := fmt.tprintf("noko-quota-1\tcli\t%s\t%s\t%d\t1\nblue\t%d\tmuse-acp\tallowance\t7\t%d\t%s\t%s\t%s\n",
		audience, root, rev, generation, expiry, exe, cwd, cwd)
	for rest := transmute([]u8)frame; len(rest) > 0; {
		n := posix.write(pair[1], raw_data(rest), uint(len(rest)))
		if n < 0 && posix.errno() == .EINTR {continue}
		assert(testing.expect(t, n > 0))
		rest = rest[int(n):]
	}
	assert(testing.expect(t, posix.close(pair[1]) == .OK))
	return pair[0]
}

@(private = "file")
test_subscription_bridge :: proc(t: ^testing.T, home, name, document: string, exit_status := 0) -> string {
	exe := fmt.tprintf("%s/%s", home, name)
	assert(testing.expect_value(t, os.write_entire_file(exe, fmt.tprintf(`#!/bin/sh
[ "$#" -eq 3 ] && [ "$1" = quota-read ] && [ "$2" = muse ] && [ "$3" = allowance ] || exit 90
[ "$HOME" = "$PWD" ] && [ "$PATH" = /usr/bin:/bin ] || exit 91
if IFS= read -r unexpected; then exit 92; fi
printf '%%s\n' "$$" >> '%s.pids'
printf 'fixture-child-stderr\n' >&2
printf '%%s' '%s'
exit %d
`, name, document, exit_status), {.Read_User, .Write_User, .Execute_User}), nil))
	return exe
}

@(private = "file")
test_subscription_launches :: proc(t: ^testing.T, exe: string, expected: int) {
	pids, err := os.read_entire_file(fmt.tprintf("%s.pids", exe), context.temp_allocator)
	if !testing.expect_value(t, err, nil) {return}
	count := 0
	rows := string(pids)
	for len(rows) != 0 {
		word, lf, next := strings.partition(rows, "\n")
		pid, parsed := strconv.parse_int(word, 10)
		if !testing.expect(t, lf == "\n" && parsed && pid > 1 && pid <= int(max(i32))) {return}
		rows = next
		count += 1
		// These are owned fixture PIDs. Signal zero checks existence only.
		leader := posix.kill(posix.pid_t(pid), posix.Signal(0))
		testing.expect(t, leader == .FAIL && posix.errno() == .ESRCH)
		group := posix.killpg(posix.pid_t(pid), posix.Signal(0))
		testing.expect(t, group == .FAIL && posix.errno() == .ESRCH)
	}
	testing.expect_value(t, count, expected)
}

@(test)
subscription_cli_help_and_usage_leave_the_grant_unread :: proc(t: ^testing.T) {
	grant := test_subscription_pipe(t)
	defer testing.expect(t, posix.close(grant[0]) == .OK)
	defer testing.expect(t, posix.close(grant[1]) == .OK)
	sentinel := [1]u8{'x'}
	assert(testing.expect(t, posix.write(grant[1], raw_data(sentinel[:]), 1) == 1))

	out: [8193]u8
	err: [256]u8
	status, listing, diagnostic := test_subscription_capture(t, .Listing, nil, out[:], err[:])
	testing.expect_value(t, status, 0)
	testing.expect_value(t, diagnostic, "")
	expected, copied := strings.clone(listing, context.temp_allocator)
	assert(copied == nil)
	helps := [?]string{"-h", "--help"}
	for help in helps {
		status, listing, diagnostic = test_subscription_capture(t, .Leaf, []string{help}, out[:], err[:])
		testing.expect_value(t, status, 0)
		testing.expect_value(t, diagnostic, "")
		testing.expect_value(t, expected, fmt.tprintf("Subscription queries:\n%s", listing))
	}

	bad := [?]string{"--help", fmt.tprintf("--quota-grant-fd=%d", grant[0])}
	status, listing, diagnostic = test_subscription_capture(t, .Leaf, bad[:], out[:], err[:])
	testing.expect_value(t, status, 2)
	testing.expect_value(t, listing, "")
	testing.expect_value(t, diagnostic, "noko ai subscription-usage: usage\n")

	unsupported := [?]string{"--profile-dir=/unopened/catalog", "--profile=blue", "--vendor=openai",
		"--source=allowance", fmt.tprintf("--quota-grant-fd=%d", grant[0])}
	status, listing, diagnostic = test_subscription_capture(t, .Leaf, unsupported[:], out[:], err[:])
	testing.expect_value(t, status, 1)
	testing.expect_value(t, listing, "")
	testing.expect_value(t, diagnostic, "noko ai subscription-usage: unsupported\n")

	// A nonblocking read makes loss of the sentinel a failure even with the writer open.
	flags := posix.fcntl(grant[0], .GETFL)
	assert(testing.expect(t, flags >= 0))
	assert(testing.expect(t, posix.fcntl(grant[0], .SETFL, flags | transmute(i32)posix.O_Flags{.NONBLOCK}) == 0))
	got: [1]u8
	testing.expect_value(t, int(posix.read(grant[0], raw_data(got[:]), 1)), 1)
	testing.expect_value(t, got, sentinel)
}

@(test)
subscription_cli_polls_only_its_authorized_binding :: proc(t: ^testing.T) {
	// The quota path walk requires canonical spelling and a 0700 catalog root.
	temporary := os.get_env("TMPDIR", context.temp_allocator)
	suffix :: "/subscription.XXXXXX"
	template, canonical: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, len(temporary) > 0 && len(temporary) < len(template) - len(suffix),
		"use a private coordinator TMPDIR") {return}
	copy(template[:], temporary)
	copy(template[len(temporary):], suffix)
	created := posix.mkdtemp(raw_data(template[:]))
	if !testing.expect(t, created != nil, "create private subscription fixture") {return}
	defer testing.expect_value(t, os.remove_all(string(created)), nil)
	resolved_root := posix.realpath(created, raw_data(canonical[:]))
	if !testing.expect(t, resolved_root != nil, "resolve private subscription fixture") {return}
	root := string(resolved_root)
	home := fmt.tprintf("%s/home", root)
	assert(testing.expect_value(t, os.make_directory(home, {.Read_User, .Write_User, .Execute_User}), nil))

	catalog: lc.Catalog
	// The default member has no persistent store until it is initialized.
	locator, resolved := lc.resolve(root, "default")
	assert(testing.expect_value(t, resolved, lc.Reason.None))
	_, initialized := lc.init(&locator)
	assert(testing.expect_value(t, initialized, lc.Reason.None))
	_, opened := lc.catalog_locator(root, "default")
	assert(testing.expect_value(t, opened, lc.Catalog_Reason.None))
	assert(testing.expect_value(t,
		lc.catalog_change(root, {op = .Create, expected_profile = "default", name = "blue"}, &catalog),
		lc.Catalog_Reason.None))
	i, found := lc.catalog_find(&catalog, "blue")
	assert(testing.expect(t, found))
	generation := catalog.members[i].generation
	bridge := test_subscription_bridge(t, home, "ok",
		`{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":75}}}`)
	malformed := test_subscription_bridge(t, home, "malformed",
		`{"allowance":{"fiveHour":{"usedPercent":40},"weekly":{"usedPercent":-1}}}`)
	unauthorized := test_subscription_bridge(t, home, "unauthorized", "fixture-stdout-canary", 11)

	Case :: struct {
		bridge, assertion, profile, audience: string,
		expired, broken_stdout: bool,
		exit: int,
		reason: string,
	}
	cases := [?]Case{
		{bridge, bridge, "blue", "local", false, false, 0, ""},
		{bridge, "", "blue", "local", false, false, 0, ""},
		{bridge, "", "default", "local", false, false, 1, "denied"},
		{bridge, malformed, "blue", "local", false, false, 1, "denied"},
		{bridge, "", "blue", "other", false, false, 1, "denied"},
		{bridge, "", "blue", "local", true, false, 1, "expired_grant"},
		{malformed, "", "blue", "local", false, false, 1, "malformed"},
		{unauthorized, "", "blue", "local", false, false, 1, "unauthorized"},
		{bridge, "", "blue", "local", false, true, 1, "temporary"},
	}
	out: [8193]u8
	err: [256]u8
	for c in cases {
		mono, ok := local.monotonic_ms()
		assert(testing.expect(t, ok && mono <= max(u64) - 30000))
		expiry := mono if c.expired else mono + 30000
		fd := test_subscription_grant(t, root, c.bridge, home, catalog.revision, generation, expiry, c.audience)
		words := [?]string{"--profile-dir", root, "--profile", c.profile, "--vendor=muse-acp", "--source=allowance",
			fmt.tprintf("--quota-grant-fd=%d", fd), fmt.tprintf("--executable=%s", c.assertion)}
		tail := words[:] if c.assertion != "" else words[:len(words) - 1]
		start := time.to_unix_nanoseconds(time.now()) / 1_000_000
		status, value, diagnostic := test_subscription_capture(t, .Leaf, tail, out[:], err[:], c.broken_stdout)
		finish := time.to_unix_nanoseconds(time.now()) / 1_000_000
		testing.expect_value(t, status, c.exit)
		testing.expect(t, posix.fcntl(fd, .GETFD) == -1 && posix.errno() == .EBADF)
		if c.exit != 0 {
			testing.expect_value(t, value, "")
			testing.expect_value(t, diagnostic, fmt.tprintf("noko ai subscription-usage: %s\n", c.reason))
			continue
		}
		testing.expect_value(t, diagnostic, "")
		_, found_receipt, rest := strings.partition(value, `"received_ms":`)
		digits, comma, _ := strings.partition(rest, ",")
		ms, parsed := strconv.parse_int(digits, 10)
		if !testing.expect(t, found_receipt != "" && comma == "," && parsed && i64(ms) >= start && i64(ms) <= finish) {continue}
		wanted := fmt.tprintf(`{{"vendor":"muse-acp","status":"available","sample":{{"route":"muse","source":"allowance","observed_ms":%d,"received_ms":%d,"freshness":"fresh","any_limit_hit":false,"earliest_reset_ms":null,"windows":[{{"name":"five_hour","duration_seconds":18000,"used_percent":40000000,"remaining_percent":60000000,"hit":false,"reset_ms":null,"expired":null}},{{"name":"seven_day","duration_seconds":604800,"used_percent":75000000,"remaining_percent":25000000,"hit":false,"reset_ms":null,"expired":null}}],"credits":null}},"headroom":{{"remaining_numerator":25000000,"remaining_denominator":100000000,"rate_limited":false,"reset_ms":null}}}}` + "\n", ms, ms)
		testing.expect_value(t, value, wanted)
	}

	test_subscription_launches(t, bridge, 3)
	test_subscription_launches(t, malformed, 1)
	test_subscription_launches(t, unauthorized, 1)
	observed: lc.Catalog
	testing.expect_value(t, lc.catalog_observe(root, &observed), lc.Catalog_Reason.None)
	testing.expect(t, observed == catalog)
}
