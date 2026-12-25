#+test
#+build darwin
// Sign-in and logout against a private store: what they say when the store is
// uncertain or damaged, and that no refused allocation follows a change.
package connector_notion

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import auth "../auth"
import secret "../secret"
import transport "../transport"

@(private = "file")
TOKEN :: "secret_canary_token_0123456789"
@(private = "file")
USER :: `{"object":"user","id":"00000000-0000-4000-8000-000000000001","bot":{"workspace_name":"W"}}`
@(private = "file")
SIGNED_IN :: `{"access":"read-write","account":"default","status":"ok","workspace":"W"}` + "\n"
@(private = "file")
SIGNED_OUT :: `{"account":"default","status":"ok","notice":"The local token was removed. It stays valid in Notion until you delete it in the integration settings."}` + "\n"

// Fails every allocation from the number fail_at on.
@(private = "file")
Refusing :: struct {
	backing:        mem.Allocator,
	count, fail_at: int,
	failed:         bool,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := (^Refusing)(data) // lifetime: the test's, for one command
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			f.count += 1
			if f.count >= f.fail_at {
				f.failed = true
				return nil, .Out_Of_Memory
			}
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
private_root :: proc(t: ^testing.T) -> (string, bool) {
	dir, err := os.make_directory_temp("", "connector-notion-*", context.temp_allocator)
	if !testing.expectf(t, err == nil, "no directory: %v", err) {return "", false}
	full, aerr := os.get_absolute_path(dir, context.temp_allocator)
	if !testing.expectf(t, aerr == nil, "no absolute path: %v", aerr) {return "", false}
	merr := os.change_mode(full, os.Permissions{.Read_User, .Write_User, .Execute_User})
	if !testing.expectf(t, merr == nil, "not private: %v", merr) {return "", false}
	return full, true
}

// The account at generation 1 with a workspace that no sign-in here names.
@(private = "file")
reset :: proc(t: ^testing.T, root: string) {
	store, st := auth.open(root, true)
	if !testing.expect_value(t, st, auth.Status.Ok) {return}
	defer auth.close(&store)
	_ = auth.delete_account(&store, SERVICE, DEFAULT_ACCOUNT)
	access, made := secret.make_secret("secret_canary_old_0123456789", context.temp_allocator)
	testing.expect(t, made)
	_, st = auth.put(&store, SERVICE, DEFAULT_ACCOUNT, {subject = "Old", scopes = READ_SCOPE, access = access})
	testing.expect_value(t, st, auth.Status.Ok)
}

// The generation as a store opened anew reads it, 0 when absent.
@(private = "file")
generation :: proc(t: ^testing.T, root: string) -> u64 {
	store, st := auth.open(root, false)
	if !testing.expect_value(t, st, auth.Status.Ok) {return 0}
	defer auth.close(&store)
	summary, found := auth.inspect(&store, SERVICE, DEFAULT_ACCOUNT, context.temp_allocator)
	return found == .Ok ? summary.generation : 0
}

// One command; out is owned by the caller.
@(private = "file")
change :: proc(t: ^testing.T, root: string, verb: Verb, out: ^Sink, allocator := context.allocator) -> int {
	store, st := auth.open(root, false)
	if !testing.expect_value(t, st, auth.Status.Ok) {return -1}
	defer auth.close(&store)
	r := Request{verb = verb, account = DEFAULT_ACCOUNT, write = true}
	env := Env{store = &store}
	// Only the command itself runs on the given allocator.
	context.allocator = allocator
	return cli_run(&env, &r, verb == .Login ? TOKEN : "", out)
}

@(test)
an_uncertain_sign_in_or_logout_is_told_apart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, made := private_root(t)
	if !made {return}
	defer os.remove_all(root)
	identity := USER
	identity_answer = transmute([]u8)identity
	defer identity_answer = nil
	defer store_answer = nil
	for verb in ([]Verb{.Login, .Logout}) {
		// The change is made, then the store cannot say that it will last.
		reset(t, root)
		store_answer = proc(_: auth.Status) -> auth.Status {return .Ambiguous}
		out: Sink
		defer sink_destroy(&out)
		testing.expect_value(t, change(t, root, verb, &out), 1)
		text := sink_text(&out)
		testing.expectf(t, strings.contains(text, `"code":"STORE_UNKNOWN"`) && strings.contains(text, "auth accounts"), "%v: %s", verb, text)
		testing.expectf(t, !strings.contains(text, "logout --account") && !strings.contains(text, "canary"), "%v: %s", verb, text)
		testing.expect_value(t, generation(t, root), verb == .Login ? u64(2) : u64(0))

		reset(t, root)
		store_answer = proc(_: auth.Status) -> auth.Status {return .Corrupt}
		damaged: Sink
		defer sink_destroy(&damaged)
		testing.expect_value(t, change(t, root, verb, &damaged), 1)
		text = sink_text(&damaged)
		testing.expectf(t, strings.contains(text, `"code":"STORE"`) && strings.contains(text, "logout --account"), "%v: %s", verb, text)

		// A failure before the change leaves the record.
		store_answer = nil
		reset(t, root)
		service := strings.concatenate({root, "/", SERVICE}, context.temp_allocator)
		testing.expect(t, os.change_mode(service, os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group}) == nil)
		before: Sink
		defer sink_destroy(&before)
		testing.expect(t, change(t, root, verb, &before) != 0)
		testing.expect(t, os.change_mode(service, os.Permissions{.Read_User, .Write_User, .Execute_User}) == nil)
		testing.expect_value(t, generation(t, root), u64(1))
		testing.expect(t, !strings.contains(sink_text(&before), "canary"))
	}
}

// Every allocation of a replacing sign-in and of a logout is refused in turn,
// through the final output. A refusal leaves the old record; success is exact.
@(test)
memory_never_follows_a_sign_in_or_logout :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, made := private_root(t)
	if !made {return}
	defer os.remove_all(root)
	identity := USER
	identity_answer = transmute([]u8)identity
	defer identity_answer = nil
	for verb in ([]Verb{.Login, .Logout}) {
		finished := false
		for fail_at in 1 ..= 500 {
			reset(t, root)
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			defer mem.tracking_allocator_destroy(&track)
			f := Refusing{backing = mem.tracking_allocator(&track), fail_at = fail_at}
			out: Sink
			code := change(t, root, verb, &out, {refusing_proc, &f})
			after := generation(t, root)
			if code == 0 {
				want := verb == .Login ? SIGNED_IN : SIGNED_OUT
				testing.expectf(t, sink_text(&out) == want, "%v at %d: %q", verb, fail_at, sink_text(&out))
				testing.expect_value(t, after, verb == .Login ? u64(2) : u64(0))
			} else {
				testing.expectf(t, after == 1, "%v at %d: generation %d after exit %d", verb, fail_at, after, code)
			}
			// The builder frees through the allocator it was made with.
			sink_destroy(&out)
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

@(private = "file")
PREFIX :: "kept:"

// sign_in or logout called directly on a sink that already holds text. Returns
// the status.
@(private = "file")
direct :: proc(t: ^testing.T, root: string, verb: Verb, account: string, out: ^Sink, cancel: ^transport.Cancel = nil) -> Status {
	store, st := auth.open(root, false)
	if !testing.expect_value(t, st, auth.Status.Ok) {return .Ok}
	defer auth.close(&store)
	env := Env{store = &store, cancel = cancel}
	if verb == .Login {return sign_in(&env, account, TOKEN, true, out).status}
	return logout(&env, account, out).status
}

// The success text is staged before the store changes, so every other result
// must take it back and keep what the caller had.
@(test)
a_failed_change_leaves_the_callers_sink_as_it_was :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root, made := private_root(t)
	if !made {return}
	defer os.remove_all(root)
	identity := USER
	identity_answer = transmute([]u8)identity
	defer identity_answer = nil
	service := strings.concatenate({root, "/", SERVICE}, context.temp_allocator)

	// A logout of an account that is not there.
	reset(t, root)
	out: Sink
	defer sink_destroy(&out)
	put(&out, PREFIX)
	testing.expect_value(t, direct(t, root, .Logout, "nobody", &out), Status.Not_Signed_In)
	testing.expect_value(t, sink_text(&out), PREFIX)

	// A put the store really refuses, after the identity was accepted.
	testing.expect(t, os.change_mode(service, os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group}) == nil)
	testing.expect_value(t, direct(t, root, .Login, DEFAULT_ACCOUNT, &out), Status.Store_Failed)
	testing.expect(t, os.change_mode(service, os.Permissions{.Read_User, .Write_User, .Execute_User}) == nil)
	testing.expect_value(t, sink_text(&out), PREFIX)
	testing.expect_value(t, generation(t, root), u64(1))

	// A cancellation after the identity and before the change.
	cancelled: transport.Cancel
	transport.cancel(&cancelled)
	testing.expect_value(t, direct(t, root, .Login, DEFAULT_ACCOUNT, &out, &cancelled), Status.Cancelled)
	testing.expect_value(t, sink_text(&out), PREFIX)
	testing.expect_value(t, generation(t, root), u64(1))

	// Success adds exactly one object behind the text already there.
	testing.expect_value(t, direct(t, root, .Login, DEFAULT_ACCOUNT, &out), Status.Ok)
	testing.expect_value(t, sink_text(&out), PREFIX + SIGNED_IN[:len(SIGNED_IN) - 1])
	testing.expect_value(t, generation(t, root), u64(2))
	clear(&out.b.buf)
	put(&out, PREFIX)
	testing.expect_value(t, direct(t, root, .Logout, DEFAULT_ACCOUNT, &out), Status.Ok)
	testing.expect_value(t, sink_text(&out), PREFIX + SIGNED_OUT[:len(SIGNED_OUT) - 1])
	testing.expect_value(t, generation(t, root), u64(0))

	// The sink cannot grow for the staged text. The first allocation holds the
	// prefix; the growth is refused.
	reset(t, root)
	f := Refusing{backing = context.allocator, fail_at = 2}
	small: Sink
	small.b.buf.allocator = {refusing_proc, &f}
	defer sink_destroy(&small)
	put(&small, PREFIX)
	testing.expect_value(t, direct(t, root, .Logout, DEFAULT_ACCOUNT, &small), Status.Memory)
	testing.expect(t, f.failed)
	testing.expect_value(t, sink_text(&small), PREFIX)
	testing.expect_value(t, generation(t, root), u64(1))
}
