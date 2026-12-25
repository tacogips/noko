#+test
#+build darwin
package main

import "core:testing"
import objectfs "../../../vendor/soko/odin/objectfs"
import storage "../../storage"

@(test)
worker_map_error_covers_every_objectfs_error :: proc(t: ^testing.T) {
	want := [objectfs.Error]storage.Status {
		.None                  = .Ok,
		.Invalid_Input         = .Invalid_Input,
		.Not_Found             = .Not_Found,
		.Read_Only             = .Storage,
		.Access_Denied         = .Storage,
		.Range_Not_Satisfiable = .Storage,
		.Alias_Conflict        = .Storage,
		.Io                    = .Storage,
		.Out_Of_Memory         = .Storage,
		.Cleanup_Failed        = .Cleanup_Failed,
		.Aborted               = .Limit,
		.Not_Directory         = .Storage,
	}
	for e in objectfs.Error {
		testing.expect_value(t, map_error(e), want[e])
		// A failure never turns into success.
		testing.expect(t, (e == .None) == (map_error(e) == .Ok))
	}
}

@(test)
worker_map_error_never_leaks_provider_detail_as_distinct_status :: proc(t: ^testing.T) {
	// Only the stable public categories may come out.
	for e in objectfs.Error {
		switch map_error(e) {
		case .Ok, .Invalid_Input, .Not_Found, .Limit, .Storage, .Cleanup_Failed:
		case .Denied, .Cancelled, .Timeout, .Unavailable, .Protocol, .Unknown_Mutation:
			testing.expectf(t, false, "unexpected public status for %v", e)
		}
	}
}

@(test)
worker_tree_status_maps_scan_errors :: proc(t: ^testing.T) {
	testing.expect_value(t, tree_status(.None), storage.Status.Ok)
	testing.expect_value(t, tree_status(.Limit), storage.Status.Limit)
	testing.expect_value(t, tree_status(.Unsafe), storage.Status.Storage)
	testing.expect_value(t, tree_status(.Io), storage.Status.Storage)
	for e in Tree_Error {
		testing.expect(t, (e == .None) == (tree_status(e) == .Ok))
	}
}

@(test)
worker_io_status_maps_transfer_outcomes :: proc(t: ^testing.T) {
	testing.expect_value(t, io_status(.Ok), storage.Status.Ok)
	testing.expect_value(t, io_status(.Eof), storage.Status.Protocol)
	testing.expect_value(t, io_status(.Timeout), storage.Status.Timeout)
	testing.expect_value(t, io_status(.Failed), storage.Status.Unavailable)
}

@(test)
worker_only_put_and_delete_mutate :: proc(t: ^testing.T) {
	testing.expect(t, mutates(.Put))
	testing.expect(t, mutates(.Delete))
	testing.expect(t, !mutates(.Get))
	testing.expect(t, !mutates(.Head))
	testing.expect(t, !mutates(.List))
}

@(test)
worker_reply_is_bound_to_the_request :: proc(t: ^testing.T) {
	c: Ctx
	c.frame = storage.Request_Frame {
		attempt = 42,
		req = storage.Request{verb = .Head, name = "a/x", generation = 7},
	}
	// Fields a lower layer set are replaced by the request identity.
	rep := storage.Reply {
		attempt    = 1,
		generation = 2,
		verb       = .Put,
		target     = "other/key",
		status     = .Ok,
		size       = 5,
		etag       = "tag",
	}
	r := bound(&c, rep)
	testing.expect_value(t, r.attempt, u64(42))
	testing.expect_value(t, r.generation, u64(7))
	testing.expect_value(t, r.verb, storage.Verb.Head)
	testing.expect_value(t, r.target, "a/x")
	testing.expect_value(t, r.size, u64(5))
	testing.expect_value(t, r.etag, "tag")
	testing.expect_value(t, r.status, storage.Status.Ok)

	frame := storage.encode_reply(r)
	testing.expect(t, frame != nil)
	defer delete(frame)
	good := storage.Expect {
		attempt    = 42,
		generation = 7,
		verb       = .Head,
		target     = "a/x",
	}
	got, err := storage.decode_reply(frame, good)
	testing.expect_value(t, err, storage.Wire_Error.None)
	testing.expect_value(t, got.size, u64(5))
	testing.expect_value(t, got.etag, "tag")

	// Each binding field is checked independently by the reader.
	for i in 0 ..< 4 {
		bad := good
		switch i {
		case 0:
			bad.attempt = 43
		case 1:
			bad.generation = 8
		case 2:
			bad.verb = .Get
		case 3:
			bad.target = "a/y"
		}
		_, e := storage.decode_reply(frame, bad)
		testing.expect_value(t, e, storage.Wire_Error.Mismatch)
	}
}

@(test)
worker_error_reply_carries_cause_only_for_cleanup_and_unknown :: proc(t: ^testing.T) {
	c: Ctx
	c.frame = storage.Request_Frame {
		attempt = 3,
		req = storage.Request{verb = .Put, name = "a/x", generation = 1},
	}
	want := storage.Expect {
		attempt    = 3,
		generation = 1,
		verb       = .Put,
		target     = "a/x",
	}
	// What `fail` encodes for each status: the cause survives only where it is allowed.
	for status in storage.Status {
		if status == .Ok {
			continue
		}
		cause := storage.Status.Ok
		if status == .Cleanup_Failed || status == .Unknown_Mutation {
			cause = .Storage
		}
		frame := storage.encode_reply(bound(&c, storage.Reply{status = status, cause = cause}))
		testing.expect(t, frame != nil)
		got, err := storage.decode_reply(frame, want)
		testing.expect_value(t, err, storage.Wire_Error.None)
		testing.expect_value(t, got.status, status)
		testing.expect_value(t, got.cause, cause)
		testing.expect_value(t, len(got.data), 0)
		testing.expect_value(t, len(got.etag), 0)
		delete(frame)
	}
}

@(test)
worker_deadlines_expire_by_budget :: proc(t: ^testing.T) {
	testing.expect(t, deadline_expired(spent_deadline()))
	testing.expect(t, deadline_expired(deadline_after(-1)))
	testing.expect(t, !deadline_expired(live_deadline()))
}
