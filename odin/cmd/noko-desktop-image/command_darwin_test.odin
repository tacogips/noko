#+test

package main

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import di "../../desktopimage"

TEST_HELP :: "Usage: noko-desktop-image --help\n" +
	"       noko-desktop-image produce --build PIN --bundle PIN --request SHA256\n" +
	"       noko-desktop-image verify --manifest SHA256 --request SHA256\n" +
	"       noko-desktop-image handoff --manifest SHA256 --request SHA256\n"
TEST_PIN :: "11111111111111111111111111111111:2222222222222222222222222222222222222222222222222222222222222222"
TEST_HASH :: "3333333333333333333333333333333333333333333333333333333333333333"
TEST_REFUSAL_SUFFIX :: "\",\"status\":\"Refused\",\"phase\":\"Invalid\",\"attempt\":\"\"," +
	"\"primary\":\"Authority\",\"cleanup\":\"None\",\"publication\":\"none\"," +
	"\"completion\":\"Incomplete\",\"request\":\"\",\"build\":\"\",\"bundle\":\"\",\"manifest\":\"\",\"image\":\"\"}\n"

@(test)
image_entry_parses_before_environment_and_stdout :: proc(t: ^testing.T) {
	bad_args := [?][]string{
		{}, {"--help", "extra"}, {"Produce"}, {"verify", "--request", TEST_HASH, "--manifest", TEST_HASH},
		{"handoff", "--manifest", TEST_HASH[:63], "--request", TEST_HASH},
		{"produce", "--build", TEST_PIN, "--bundle", TEST_PIN, "--request", TEST_HASH + "0"},
	}
	for args in bad_args {
		check_entry_child(t, {args = args, env = .Unreadable, stdout_open = true}, .Usage, "")
	}
	check_entry_child(t, {args = {"--help"}, env = .Empty, stdout_open = true}, .Failure, "")
	check_entry_child(t, {args = {"--help"}, env = .Present, stdout_open = true}, .Failure, "")
}

@(test)
image_entry_exact_help_and_refusals_with_private_descriptors_intact :: proc(t: ^testing.T) {
	check_entry_child(t, {args = {"--help"}}, .Success, TEST_HELP)
	commands := [?][]string{
		{"produce", "--build", TEST_PIN, "--bundle", TEST_PIN, "--request", TEST_HASH},
		{"verify", "--manifest", TEST_HASH, "--request", TEST_HASH},
		{"handoff", "--manifest", TEST_HASH, "--request", TEST_HASH},
	}
	expected := [?]string{
		"{\"verb\":\"produce" + TEST_REFUSAL_SUFFIX,
		"{\"verb\":\"verify" + TEST_REFUSAL_SUFFIX,
		"{\"verb\":\"handoff" + TEST_REFUSAL_SUFFIX,
	}
	environments := [?]Entry_Test_Env{.Absent, .Empty, .Present}
	for args, i in commands {
		for env in environments do check_entry_child(t, {args = args, env = env}, .Failure, expected[i])
	}
}

@(test)
image_entry_invalid_stdout_and_epipe_exit_normally :: proc(t: ^testing.T) {
	modes := [?]Entry_Test_Stdout{.Missing, .Read_Only, .Broken_Pipe}
	for mode in modes {
		check_entry_child(t, {args = {"--help"}, stdout = mode}, .Failure, "")
	}
}

Entry_Test_Env :: enum {Absent, Empty, Present, Unreadable}
Entry_Test_Stdout :: enum {Pipe, Missing, Read_Only, Broken_Pipe}
Entry_Test_Case :: struct {
	args: []string,
	env: Entry_Test_Env,
	stdout: Entry_Test_Stdout,
	stdout_open: bool,
	fault: Output_Test_Fault,
}

// Serialize fixtures so another test child cannot inherit a pipe reader,
// which would prevent a broken-pipe write from returning EPIPE.
@(private = "file")
entry_test_mutex: sync.Mutex

foreign import libc "system:System"

@(default_calling_convention = "c")
foreign libc {
	@(private = "file", link_name = "_NSGetEnviron")
	test_environ :: proc() -> ^[^]cstring ---
}

// The child owns changes to descriptor slots, signals and environ. The
// parent keeps the read ends and reaps every child before checking the bytes.
@(private)
check_entry_child :: proc(t: ^testing.T, fixture: Entry_Test_Case, exit: di.Image_Command_Exit, expected: string) {
	sync.mutex_lock(&entry_test_mutex)
	defer sync.mutex_unlock(&entry_test_mutex)
	channels := [3][2]posix.FD{{-1, -1}, {-1, -1}, {-1, -1}}
	defer {
		for pair in channels {
			for fd in pair {
				if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
			}
		}
	}
	for &pair, i in channels {
		raw: [2]posix.FD
		err := posix.pipe(&raw) if i < 2 else posix.socketpair(.UNIX, .STREAM, {}, &raw)
		if !testing.expect(t, err == .OK) do return
		for fd, end in raw {
			pair[end] = posix.FD(posix.fcntl(fd, .DUPFD_CLOEXEC, i32(7)))
			testing.expect(t, posix.close(fd) == .OK)
		}
		if !testing.expect(t, pair[0] >= 7 && pair[1] >= 7) do return
	}
	if fixture.stdout == .Broken_Pipe {
		reader := channels[0][0]
		channels[0][0] = -1
		if !testing.expect(t, posix.close(reader) == .OK) do return
	}

	poison := channels[2][0]
	seed := [?]u8{0x31, 0x32, 0x33, 0x34}
	if !testing.expect(t, posix.write(poison, raw_data(seed[:]), len(seed)) == len(seed)) do return

	pid := posix.fork()
	if pid == 0 do entry_test_child(fixture, channels, seed)
	if !testing.expect(t, pid > 1) do return

	for &pair, i in channels {
		if i == 0 && fixture.stdout == .Read_Only && pair[0] >= 0 {
			fd := pair[0]
			pair[0] = -1
			testing.expect(t, posix.close(fd) == .OK)
		}
		fd := pair[1]
		pair[1] = -1
		testing.expect(t, posix.close(fd) == .OK)
	}

	status: c.int
	waited := posix.waitpid(pid, &status, {})
	for waited < 0 && posix.errno() == .EINTR do waited = posix.waitpid(pid, &status, {})
	if !testing.expect(t, waited == pid) do return
	if testing.expect(t, posix.WIFEXITED(status), "child must exit without a signal") {
		testing.expect_value(t, int(posix.WEXITSTATUS(status)), int(exit))
	}
	if channels[0][0] >= 0 do expect_entry_bytes(t, channels[0][0], expected)
	expect_entry_bytes(t, channels[1][0], "")
	expect_entry_bytes(t, poison, "")
}

@(private = "file")
expect_entry_bytes :: proc(t: ^testing.T, fd: posix.FD, expected: string) {
	bytes: [4097]u8
	at := 0
	for at < len(bytes) {
		tail := bytes[at:]
		n := posix.read(fd, raw_data(tail), uint(len(tail)))
		if n < 0 && posix.errno() == .EINTR do continue
		if !testing.expect(t, n >= 0 && n <= len(tail)) do return
		if n == 0 {
			testing.expect_value(t, string(bytes[:at]), expected)
			return
		}
		at += n
	}
	testing.expect(t, false, "unexpected output beyond the command bound")
}

@(private = "file")
entry_test_child :: proc(fixture: Entry_Test_Case, channels: [3][2]posix.FD, seed: [4]u8) -> ! {
	default_signal: posix.sigaction_t
	signals: posix.sigset_t
	if posix.sigaction(.SIGPIPE, &default_signal, nil) != .OK ||
	   posix.sigaction(.SIGALRM, &default_signal, nil) != .OK ||
	   posix.sigemptyset(&signals) != 0 || posix.sigaddset(&signals, .SIGPIPE) != .OK ||
	   posix.sigaddset(&signals, .SIGALRM) != .OK || posix.pthread_sigmask(.UNBLOCK, &signals, nil) != posix.Errno(0) {
		posix._exit(80)
	}
	_ = posix.alarm(5)

	// lifetime: envp stays on the child's stack until _exit.
	envp: [2]cstring
	environ := test_environ()
	if environ == nil do posix._exit(81)
	switch fixture.env {
	case .Absent: environ^ = raw_data(envp[:])
	case .Empty:
		envp[0] = "NOKO_PACKAGING_DRY_RUN="
		environ^ = raw_data(envp[:])
	case .Present:
		envp[0] = "NOKO_PACKAGING_DRY_RUN=present"
		environ^ = raw_data(envp[:])
	case .Unreadable:
		page := posix.mmap(nil, 4096, {}, {.ANONYMOUS, .PRIVATE})
		if page == posix.MAP_FAILED do posix._exit(82)
		environ^ = cast([^]cstring)page
	}

	out, stderr, private := channels[0], channels[1], channels[2]
	stdout := posix.FD(1)
	switch fixture.stdout {
	case .Missing:
		_ = posix.close(stdout)
	case .Read_Only:
		if posix.dup2(out[0], stdout) != stdout do posix._exit(83)
	case .Pipe, .Broken_Pipe:
		if posix.dup2(out[1], stdout) != stdout do posix._exit(83)
	}
	if posix.dup2(stderr[1], 2) != 2 do posix._exit(84)
	for fd in posix.FD(3)..=posix.FD(6) {
		if posix.dup2(private[1], fd) != fd || posix.fcntl(fd, .SETFD, i32(1)) < 0 do posix._exit(85)
	}
	// Keep the original writer as a witness for the inherited SIGPIPE setting.
	unused := [?]posix.FD{out[0], stderr[0], stderr[1], private[0], private[1]}
	for fd in unused {
		if fd >= 0 && posix.close(fd) != .OK do posix._exit(86)
	}

	exit := run_image_command(fixture.args) if fixture.fault == .None else run_output_fault(fixture.fault)
	open := posix.fcntl(stdout, .GETFD) >= 0
	setting := posix.fcntl(out[1], posix.FCNTL_Cmd(74))
	action: posix.sigaction_t
	mask: posix.sigset_t
	if open != fixture.stdout_open || setting != 0 || posix.sigaction(.SIGPIPE, nil, &action) != .OK ||
	   action.sa_handler != nil || posix.pthread_sigmask(.UNBLOCK, nil, &mask) != posix.Errno(0) ||
	   posix.sigismember(&mask, .SIGPIPE) != 0 || posix.close(out[1]) != .OK {
		posix._exit(87)
	}

	for fd in posix.FD(3)..=posix.FD(6) {
		if posix.fcntl(fd, .GETFD) != 1 do posix._exit(88)
		ready := posix.pollfd{fd = fd, events = {.IN}}
		if posix.poll(&ready, 1, 0) != 1 || .IN not_in ready.revents do posix._exit(89)
		byte: u8
		if posix.read(fd, &byte, 1) != 1 || byte != seed[int(fd)-3] do posix._exit(90)
	}
	posix._exit(c.int(exit))
}
