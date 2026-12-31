// Value-only fences for a single Topics disclosure.
package disclosure

import jobs "../../../topicjobs"
import tp "../../../topics"

Tab :: enum u8 { None, Receipt, History, Suggestions, Memory }

Identity :: struct { device, inode: u64 }

File :: struct {
	id: Identity,
	size: i64,
	mode, uid: u32,
	links: u64,
	modified, changed: [2]i64,
}

Profile :: struct {
	known, present: bool,
	name: [64]u8,
	revision: i64,
	generation: u64,
	uid: u32,
}

Drone :: struct {
	id: [64]u8,
	length: int,
	directory, database: Identity,
}

Subject :: struct {
	profile: Profile,
	directory: Identity,
	policy: File,
	key: tp.Key,
	drone: Drone,
	tab: Tab,
	kind: jobs.Kind,
}

Request :: struct {
	generation, ticket: u64,
	row: u64,
	subject: Subject,
	cursor: jobs.Cursor,
	previous: u64,
}

// A failed observation advances the health marker even if the feed has already
// recovered by the time the view takes its next snapshot.
visible :: proc(want, got: Request, live: Subject, accepted, acted, health_at_post, health_now: u64, healthy: bool) -> bool {
	return healthy && health_at_post == health_now && want.generation != 0 &&
	       want.ticket != 0 && accepted == want.ticket && acted >= want.ticket &&
	       want == got && live == want.subject && live.tab != .None
}

// A cursor belongs to the exact prior selection and job tab. The jobs reader
// independently verifies the scope, upper and last against the durable image.
next_page :: proc(previous, next: Request, cursor: jobs.Cursor) -> bool {
	return previous.ticket != 0 && next.previous == previous.ticket &&
	       next.ticket > previous.ticket && next.generation > previous.generation &&
	       next.subject == previous.subject && next.row == previous.row &&
	       (next.subject.tab == .History || next.subject.tab == .Suggestions) &&
	       cursor != {} && next.cursor == cursor
}
