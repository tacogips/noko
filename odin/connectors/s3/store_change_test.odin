#+test
#+build darwin
// Login and logout against a private store: what they say when the store is
// uncertain or damaged, and that no refused allocation follows a change.
package connector_s3

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import auth "../auth"
import secret "../secret"
import transport "../transport"

@(private = "file")
KEY :: `{"version":1,"active":{"accessKeyId":"AKIAFIXTURE","secretAccessKey":"canary-secret-key-0123456789"}}`
@(private = "file")
LINE :: `{"status":"ok","account":"a"}` + "\n"

// Standard output and error of one command, in fixed memory.
@(private = "file")
Said :: struct {
	out, err:   [1024]u8,
	out_n, errs: int,
	refuse_out: bool,
	// When set, live allocations that hold the key are counted at each
	// connection and result.
	track:      ^mem.Tracking_Allocator, // lifetime: the test's, for one run
	exposed:    int,
	connects:   int,
}

@(private = "file")
CANARY :: "canary-secret-key-0123456789"

@(private = "file")
count_exposed :: proc(said: ^Said) {
	if said.track == nil {return}
	for _, entry in said.track.allocation_map {
		if strings.contains(string(([^]u8)(entry.memory)[:entry.size]), CANARY) {said.exposed += 1}
	}
}

@(private = "file")
said_env :: proc(store: ^auth.Store, said: ^Said) -> Env {
	return {
		store = store,
		ctx = said, // lifetime: the caller's, for one run
		now = proc(_: rawptr) -> i64 {return 1369353600},
		// The last step before the network, which these tests never reach.
		connect = proc(ctx: rawptr, _: ^transport.Client, _: []string) -> transport.Code {
			said := (^Said)(ctx) // lifetime: the caller's, for one run
			said.connects += 1
			count_exposed(said)
			return .Host_Refused
		},
		input = proc(_: rawptr, _: bool, limit: int, out: ^[dynamic]u8) -> Input {
			if reserve(out, limit + 1) != nil {return .Memory}
			n, err := append(out, KEY)
			return err == nil && n == len(KEY) ? .Ok : .Memory
		},
		write = proc(ctx: rawptr, to: Stream, data: []u8) -> bool {
			said := (^Said)(ctx) // lifetime: the caller's, for one run
			if to == .Err {
				said.errs += copy(said.err[said.errs:], data)
				return true
			}
			count_exposed(said)
			if said.refuse_out {return false}
			said.out_n += copy(said.out[said.out_n:], data)
			return true
		},
	}
}

// A store root that is private and spelled canonically.
@(private = "file")
private_root :: proc(t: ^testing.T) -> (string, bool) {
	dir, err := os.make_directory_temp("", "connector-s3-*", context.temp_allocator)
	if !testing.expectf(t, err == nil, "no directory: %v", err) {return "", false}
	full, aerr := os.get_absolute_path(dir, context.temp_allocator)
	if !testing.expectf(t, aerr == nil, "no absolute path: %v", aerr) {return "", false}
	merr := os.change_mode(full, os.Permissions{.Read_User, .Write_User, .Execute_User})
	if !testing.expectf(t, merr == nil, "not private: %v", merr) {return "", false}
	return full, true
}

// Account "a" at generation 1 with a subject that no login writes, or no record.
@(private = "file")
reset :: proc(t: ^testing.T, root: string) {
	store, st := auth.open(root, true)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	defer auth.close(&store)
	_ = auth.delete_account(&store, SERVICE, "a")
	access, made := secret.make_secret("canary-old-secret-0123456789", context.temp_allocator)
	testing.expect(t, made)
	_, st = auth.put(&store, SERVICE, "a", {subject = "old", scopes = "old", access = access})
	testing.expect_value(t, st, auth.Status.Ok)
}

// The generation of "a" as a store opened anew reads it, 0 when absent.
@(private = "file")
generation :: proc(t: ^testing.T, root: string) -> u64 {
	store, st := auth.open(root, false)
	if !testing.expect_value(t, st, auth.Status.Ok) {return 0}
	defer auth.close(&store)
	summary, found := auth.inspect(&store, SERVICE, "a", context.temp_allocator)
	return found == .Ok ? summary.generation : 0
}

@(private = "file")
change :: proc(t: ^testing.T, root: string, verb: Verb, said: ^Said, allocator := context.allocator) -> int {
	store, st := auth.open(root, false)
	if !testing.expect_value(t, st, auth.Status.Ok) {return -1}
	defer auth.close(&store)
	args := []string{"logout", "--account", "a"}
	if verb == .Login {
		args = {"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--replace"}
	}
	request, ok := parse(args)
	testing.expect(t, ok)
	env := said_env(&store, said)
	// Only the command itself runs on the given allocator.
	context.allocator = allocator
	return run(&env, &request)
}

@(test)
an_uncertain_change_is_told_apart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, made := private_root(t)
	if !made {return}
	defer os.remove_all(root)
	defer store_answer = nil
	for verb in ([]Verb{.Login, .Logout}) {
		// The change is made, then the store cannot say that it will last.
		reset(t, root)
		store_answer = proc(_: auth.Status) -> auth.Status {return .Ambiguous}
		said: Said
		testing.expect_value(t, change(t, root, verb, &said), 6)
		text := string(said.err[:said.errs])
		testing.expectf(t, strings.contains(text, `"UNKNOWN_RESULT"`) && strings.contains(text, "storage s3 accounts"), "%v: %s", verb, text)
		testing.expect(t, said.out_n == 0 && !strings.contains(text, "canary"))
		// Once, not repeated: the record holds one change.
		testing.expect_value(t, generation(t, root), verb == .Login ? u64(2) : u64(0))

		reset(t, root)
		store_answer = proc(_: auth.Status) -> auth.Status {return .Corrupt}
		said = {}
		testing.expect_value(t, change(t, root, verb, &said), 1)
		text = string(said.err[:said.errs])
		testing.expectf(t, strings.contains(text, `"STORE"`), "%v: %s", verb, text)

		// A failure before the change leaves the record.
		store_answer = nil
		reset(t, root)
		service := strings.concatenate({root, "/", SERVICE}, context.temp_allocator)
		testing.expect(t, os.change_mode(service, os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group}) == nil)
		said = {}
		testing.expect_value(t, change(t, root, verb, &said), 1)
		testing.expect(t, os.change_mode(service, os.Permissions{.Read_User, .Write_User, .Execute_User}) == nil)
		testing.expect_value(t, generation(t, root), u64(1))

		// A result that cannot be written after the change says that it was made.
		reset(t, root)
		said = {refuse_out = true}
		testing.expect_value(t, change(t, root, verb, &said), 1)
		text = string(said.err[:said.errs])
		testing.expectf(t, strings.contains(text, `"OUTPUT"`) && strings.contains(text, "was changed"), "%v: %s", verb, text)
		testing.expect_value(t, generation(t, root), verb == .Login ? u64(2) : u64(0))
	}
}

// Every allocation of a replacing login and of a logout is refused in turn. A
// refusal leaves the old record; success says exactly the one line.
@(test)
memory_never_follows_a_change :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, made := private_root(t)
	if !made {return}
	defer os.remove_all(root)
	for verb in ([]Verb{.Login, .Logout}) {
		finished := false
		for fail_at in 1 ..= 500 {
			reset(t, root)
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			f := Failing{backing = mem.tracking_allocator(&track), fail_at = fail_at}
			said: Said
			code := change(t, root, verb, &said, {failing_proc, &f})
			after := generation(t, root)
			if code == 0 {
				testing.expectf(t, string(said.out[:said.out_n]) == LINE, "%v at %d: %q", verb, fail_at, string(said.out[:said.out_n]))
				testing.expect_value(t, after, verb == .Login ? u64(2) : u64(0))
			} else {
				testing.expectf(t, after == 1 && said.out_n == 0, "%v at %d: generation %d after exit %d", verb, fail_at, after, code)
			}
			testing.expectf(t, len(track.allocation_map) == 0, "%v at %d leaks", verb, fail_at)
			if !f.failed {
				testing.expect_value(t, code, 0)
				finished = true
				break
			}
		}
		testing.expectf(t, finished, "%v never succeeded", verb)
	}
}

// The raw key is wiped before a connection is made and before a login is
// reported, on a refusal too.
@(test)
the_raw_key_ends_before_connect_and_output :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, made := private_root(t)
	if !made {return}
	defer os.remove_all(root)
	reset(t, root)
	for args in ([][]string{
		{"login", "--account", "a", "--endpoint", "https://h.test", "--region", "r", "--bucket", "bkt", "--replace"},
		{"head", "--account", "a", "--key", "k"},
		{"list", "--account", "a"},
	}) {
		store, st := auth.open(root, false)
		if !testing.expect_value(t, st, auth.Status.Ok) {return}
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		said := Said{track = &track}
		env := said_env(&store, &said)
		request, ok := parse(args)
		testing.expect(t, ok)
		code: int
		{
			context.allocator = mem.tracking_allocator(&track)
			code = run(&env, &request)
		}
		auth.close(&store)
		testing.expectf(t, said.exposed == 0, "%s: the key was still held %d times", args[0], said.exposed)
		login := args[0] == "login"
		testing.expectf(t, code == (login ? 0 : 3) && said.connects == (login ? 0 : 1), "%s: exit %d, %d connections", args[0], code, said.connects)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "%s: one release per owner", args[0])
	}
}
