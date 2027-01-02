#+test
#+build darwin
package cli

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:testing"
import "core:time"
import fr "../../flowrun"
import process "../../../vendor/miko/process"

// The interpreter is invoked by the executable's shebang. The fixture
// checks delivery before publishing its PID and never starts another process.
@(private)
REVIEW_TEST_FIXTURE :: `#!/usr/bin/perl
use strict;
use warnings;

sub contents {
    open my $file, '<:raw', $_[0] or die $!;
    local $/;
    return <$file>;
}

die 'arguments or environment' unless @ARGV == 0 &&
    join(',', sort keys %ENV) eq 'HOME,PATH' &&
    $ENV{PATH} eq '/usr/bin:/bin' &&
    contents("$ENV{HOME}/controlled") eq 'private';

my $mode = contents('mode');
my $request = contents('request');
binmode STDIN;
binmode STDOUT;
if ($mode ne 'short') {
    local $/;
    my $received = <STDIN>;
    die 'request bytes' unless defined $received && $received eq $request;
}
$SIG{TERM} = 'IGNORE' if $mode eq 'stall';
open my $marker, '>', 'pid.tmp' or die $!;
print {$marker} $$ or die $!;
close $marker or die $!;
rename 'pid.tmp', 'pid' or die $!;

if ($mode eq 'stall') {
    sleep 30 while 1;
}
exit 0 if $mode eq 'empty';
my $header = substr($request, 0, 56);
substr($header, 4, 1) = chr(2);
substr($header, 6, 1) = chr(1);
substr($header, 8, 1) = chr(0) if $mode eq 'wrong-ticket';
my $payload = 'reviewed';
$payload = 'x' x 4096 if $mode eq 'oversize' || $mode eq 'maximum';
my $reply = $header . pack('V', length($payload)) . $payload;
chop $reply if $mode eq 'truncated';
$reply .= '!' if $mode eq 'surplus' || $mode eq 'oversize';
print STDERR "fixture diagnostic\n";
print STDOUT $reply or die $!;
close STDOUT or die $!;
exit($mode eq 'nonzero' ? 9 : 0);
`

@(private)
Review_Test_Stop :: enum { None, Before_Spawn, Cancel_Live, Deadline, After_Reap, Before_Success }

@(private)
Review_Test_Boundary :: struct {
	start, ready: time.Tick,
	pid_file: string,
	pid: c.int,
	stop: Review_Test_Stop,
	calls, after_reap: int,
	live_stop: bool,
}

@(private)
review_test_pid :: proc(path: string) -> c.int {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return 0
	}
	defer delete(data)
	pid, ok := strconv.parse_int(string(data), 10)
	return c.int(pid) if ok else 0
}

@(private)
review_test_boundary :: proc(ctx: rawptr) -> fr.Status {
	state := (^Review_Test_Boundary)(ctx)
	state.calls += 1
	if state.stop == .Before_Spawn {
		return .Cancelled
	}
	if time.tick_since(state.start) >= 5 * time.Second {
		return .Timed_Out
	}
	if state.pid == 0 {
		state.pid = review_test_pid(state.pid_file)
		if state.pid == 0 {
			return .Ok
		}
		state.ready = time.tick_now()
	}
	if state.stop == .Cancel_Live {
		state.live_stop = state.live_stop || process.probe_pid_alive(state.pid)
		return .Cancelled
	}
	if state.stop == .Deadline && time.tick_since(state.ready) >= 30 * time.Millisecond {
		state.live_stop = state.live_stop || process.probe_pid_alive(state.pid)
		return .Timed_Out
	}
	if !process.probe_pid_alive(state.pid) {
		state.after_reap += 1
		if state.stop == .After_Reap || (state.stop == .Before_Success && state.after_reap == 2) {
			return .Cancelled
		}
	}
	return .Ok
}

@(test)
review_controller_offline_transport :: proc(t: ^testing.T) {
	root, err := os.make_directory_temp("", "noko-review-", context.temp_allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer os.remove_all(root)
	work := fmt.tprintf("%s/work", root)
	home := fmt.tprintf("%s/home", root)
	exe := fmt.tprintf("%s/offline reviewer", root)
	pid_file := fmt.tprintf("%s/pid", work)
	if !testing.expect(t, os.make_directory(work) == nil && os.make_directory(home) == nil) ||
	   !testing.expect(t, os.write_entire_file_from_string(exe, REVIEW_TEST_FIXTURE, {.Read_User, .Write_User, .Execute_User}) == nil) ||
		   !testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/controlled", home), "private") == nil) {
		return
	}
	device, inode, ok := review_work_identity(fmt.ctprintf("%s", work))
	if !testing.expect(t, ok) {
		return
	}

	grant := fr.Grant{executable = exe, working_dir = work, home = home}
	id := fr.Review_Identity{ticket = {run_id = 7, serial = 3, step = 2}, role = .Review, device = device, inode = inode, revision = 9}
	input, input_err := make([]u8, fr.MAX_JOINED_BYTES)
	if !testing.expect(t, input_err == nil) {
		return
	}
	defer delete(input)
	for &b, i in input {
		b = u8('a' + i % 26)
	}
	frame, frame_err := make([]u8, fr.REVIEW_REQUEST_BYTES)
	if !testing.expect(t, frame_err == nil) {
		return
	}
	defer delete(frame)
	n, encoded := fr.review_encode_request(frame, id, input)
	if !testing.expect(t, encoded) ||
	   !testing.expect(t, os.write_entire_file(fmt.tprintf("%s/request", work), frame[:n]) == nil) {
		return
	}
	mode_file := fmt.tprintf("%s/mode", work)

	for tc in ([?]struct {mode: string, stop: Review_Test_Stop, want: fr.Status}{
		{"valid", .None, .Ok},
		{"maximum", .None, .Ok},
		{"empty", .None, .Failed},
		{"nonzero", .None, .Failed},
		{"surplus", .None, .Failed},
		{"oversize", .None, .Failed},
		{"truncated", .None, .Failed},
		{"wrong-ticket", .None, .Failed},
		{"short", .None, .Failed},
		{"stall", .Cancel_Live, .Cancelled},
		{"stall", .Deadline, .Timed_Out},
		{"valid", .After_Reap, .Cancelled},
		{"valid", .Before_Success, .Cancelled},
	}) {
		if !testing.expect(t, os.write_entire_file_from_string(mode_file, tc.mode) == nil) {
			return
		}
		boundary := Review_Test_Boundary{start = time.tick_now(), pid_file = pid_file, stop = tc.stop}
		reply := review_controller(grant, id, string(input), review_test_boundary, &boundary, context.allocator)
		testing.expect(t, reply.status == tc.want, fmt.tprintf("%s with %v returned %v, expected %v", tc.mode, tc.stop, reply.status, tc.want))
		if tc.want == .Ok {
			testing.expect_value(t, reply.verdict, fr.Review_Verdict.Passed)
			if tc.mode == "maximum" {
				testing.expect_value(t, reply.n, fr.MAX_TEXT_BYTES)
				for b in reply.bytes {
					if !testing.expect(t, b == 'x') { break }
				}
			} else {
				testing.expect_value(t, reply.n, len("reviewed"))
				testing.expect_value(t, string(reply.bytes[:len("reviewed")]), "reviewed")
			}
		} else {
			testing.expect_value(t, reply.verdict, fr.Review_Verdict.Invalid)
			testing.expect_value(t, reply.n, 0)
		}
		pid := review_test_pid(pid_file)
		testing.expect(t, pid > 1)
		testing.expect(t, !process.probe_pid_alive(pid) && !process.probe_group_alive(pid))
		if tc.stop == .Deadline || tc.stop == .Cancel_Live {
			testing.expect(t, boundary.pid == pid && boundary.live_stop)
		}
		if !testing.expect(t, os.remove(pid_file) == nil) {
			return
		}
	}

	boundary := Review_Test_Boundary{start = time.tick_now(), pid_file = pid_file, stop = .Before_Spawn}
	reply := review_controller(grant, id, string(input), nil, nil, context.allocator)
	testing.expect_value(t, reply.status, fr.Status.Failed)
	for invalid in ([?]fr.Review_Identity{{}, {ticket = id.ticket, device = id.device, inode = id.inode + 1}}) {
		reply = review_controller(grant, invalid, string(input), review_test_boundary, &boundary, context.allocator)
		testing.expect_value(t, reply.status, fr.Status.Failed)
	}
	invalid_grant := grant
	invalid_grant.home = "relative"
	reply = review_controller(invalid_grant, id, string(input), review_test_boundary, &boundary, context.allocator)
	testing.expect_value(t, reply.status, fr.Status.Failed)
	testing.expect_value(t, boundary.calls, 0)
	reply = review_controller(grant, id, string(input), review_test_boundary, &boundary, context.allocator)
	testing.expect_value(t, reply.status, fr.Status.Cancelled)
	testing.expect_value(t, boundary.calls, 1)
	testing.expect_value(t, review_test_pid(pid_file), c.int(0))
}
