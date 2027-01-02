// Owner decisions for install, link, unlink, uninstall, update and trust. Pure
// edits of one scoped document. No result here confers execution permission.
package pluginregistry

import "base:runtime"

Tier :: enum u8 {
	Read,
	Write,
	Emit,
}

// One admitted inert source. Strings are borrowed and must outlive encoding.
// The digest covers every manifest byte, so it binds version and actions too.
Candidate :: struct {
	id:         string,
	digest:     string,
	root_path:  string,
	source_uri: string,
}

Intent :: struct {
	verb:      Op,
	// The named registration. Install and link take the candidate ID instead.
	id:        string,
	candidate: Candidate,
	// Root of the managed copy that install and update publish.
	managed:   string,
	tier:      Tier,
	explicit:  bool,
	confirmed: bool,
	// The registered content still verifies, as observed by the caller.
	current:   bool,
	now:       Instant,
}

// The one spelling of every written tier.
@(private)
TIER_NAMES := [Tier]string {
	.Read  = "Read",
	.Write = "Write",
	.Emit  = "Emit",
}

// The historical alias of the highest tier.
@(private)
TIER_ALIAS :: "Admin"

// A registration that was created or verified locally, never from a release.
local_record :: proc(r: ^Record) -> bool {
	return r.binaries == 0 && is_file_uri(r.source_uri)
}

// Elevated use needs matching content. Drift denies even a stored elevation.
effective_tier :: proc(r: ^Record, current: bool) -> (tier: Tier, granted: bool) {
	if !current || !r.tiered {return .Read, false}
	return r.tier, true
}

@(private)
confirmation :: proc(intent: Intent) -> Status {
	return intent.explicit && !intent.confirmed ? .Unconfirmed : .Ok
}

@(private)
chosen_tier :: proc(intent: Intent) -> Tier {
	return intent.explicit ? intent.tier : .Read
}

// The named visible registration of the required kind, locally admitted.
@(private)
target :: proc(doc: ^Document, id: string, source: Source) -> (r: ^Record, status: Status) {
	r = find_visible(doc, id)
	if r == nil {return nil, .Not_Registered}
	if r.source != source {return nil, .Wrong_Kind}
	if !local_record(r) {return nil, .Not_Local}
	return r, .Ok
}

// Applies one intent to the document. A refusal leaves the document as it was.
// changed is the write intent.
decide :: proc(doc: ^Document, intent: Intent, journal: bool) -> (changed: bool, status: Status) {
	if journal {return false, .Journal}
	confirmation(intent) or_return
	#partial switch intent.verb {
	case .Install, .Link:
		return add(doc, intent)
	case .Unlink:
		r := find_visible(doc, intent.id)
		if r == nil {return false, .Not_Registered}
		// A broken link stays removable, so content is not consulted.
		if r.source != .Linked {return false, .Wrong_Kind}
		return remove(doc, intent.id)
	case .Uninstall:
		_ = target(doc, intent.id, .Installed) or_return
		if !intent.current {return false, .Mismatch}
		return remove(doc, intent.id)
	case .Update:
		return update(doc, intent)
	case .Trust:
		return trust(doc, intent)
	}
	return false, .Unsupported
}

@(private)
add :: proc(doc: ^Document, intent: Intent) -> (changed: bool, status: Status) {
	c := intent.candidate
	// Hidden registrations also occupy their ID.
	for &r in doc.records {
		if r.id == c.id {return false, .Already_Registered}
	}
	count := len(doc.records)
	if count >= MAX_RECORDS {return false, .Limit}
	list, err := make([]Record, count + 1, doc.allocator)
	if err != nil {return false, .Memory}
	at := 0
	for at < count && doc.records[at].id < c.id {at += 1}
	copy(list[:at], doc.records[:at])
	copy(list[at + 1:], doc.records[at:])
	linked := intent.verb == .Link
	list[at] = Record {
		id           = c.id,
		root_path    = linked ? c.root_path : intent.managed,
		source_uri   = c.source_uri,
		digest       = c.digest,
		installed_at = intent.now,
		updated_at   = intent.now,
		source       = linked ? .Linked : .Installed,
		enabled      = true,
		tiered       = true,
		tier         = chosen_tier(intent),
		rewritten    = true,
		replaced     = {.Binary_Digests, .Trust_Tier, .ID, .Installed_At, .Manifest_Digest, .Root_Path, .Source_Kind, .Source_URI},
	}
	delete(doc.records, doc.allocator)
	doc.records = list
	return true, .Ok
}

@(private)
remove :: proc(doc: ^Document, id: string) -> (changed: bool, status: Status) {
	count := len(doc.records)
	list, err := make([]Record, count - 1, doc.allocator)
	if err != nil {return false, .Memory}
	at := 0
	for r in doc.records {
		if r.id == id {continue}
		list[at] = r
		at += 1
	}
	delete(doc.records, doc.allocator)
	doc.records = list
	return true, .Ok
}

// The timestamp of a replacement strictly follows the previous one.
@(private)
following :: proc(previous, now: Instant) -> (at: Instant, status: Status) {
	if before(now, previous) {return {}, .Stale_Clock}
	if now != previous {return now, .Ok}
	at = now
	at.nanos += 1
	if at.nanos == 1_000_000_000 {
		if at.seconds == max(i64) {return {}, .Stale_Clock}
		at.seconds += 1
		at.nanos = 0
	}
	return at, .Ok
}

@(private)
update :: proc(doc: ^Document, intent: Intent) -> (changed: bool, status: Status) {
	r := target(doc, intent.id, .Installed) or_return
	if !intent.current || intent.candidate.id != intent.id {return false, .Mismatch}
	at := following(r.updated_at, intent.now) or_return
	// The old approval never survives a replacement, even of identical content.
	tier := chosen_tier(intent)
	when MUTANT == "carry_tier" {
		if !intent.explicit {tier = r.tier}
	}
	r.source_uri = intent.candidate.source_uri
	r.digest = intent.candidate.digest
	r.updated_at = at
	r.tier = tier
	r.rewritten = true
	r.replaced += {.Trust_Tier, .Manifest_Digest, .Source_URI}
	return true, .Ok
}

@(private)
trust :: proc(doc: ^Document, intent: Intent) -> (changed: bool, status: Status) {
	r := find_visible(doc, intent.id)
	if r == nil {return false, .Not_Registered}
	if !local_record(r) {return false, .Not_Local}
	when MUTANT != "ignore_drift" {
		if !intent.current {return false, .Mismatch}
	}
	if !intent.explicit {return false, .Unconfirmed}
	if r.tier == intent.tier {return false, .Ok}
	r.tier = intent.tier
	r.replaced += {.Trust_Tier}
	return true, .Ok
}

// Bytes of a canonical file URL that the writer always escapes.
@(private)
escaped_in_file_url :: proc(c: u8) -> bool {
	switch c {
	case 0x00 ..= 0x20, 0x7f ..= 0xff, '"', '#', '<', '>', '?', '`', '{', '}', '\\', '%':
		return true
	}
	return false
}

// The canonical file URI of one clean absolute path. The caller owns it.
file_uri :: proc(path: string, allocator: runtime.Allocator) -> (uri: string, status: Status) {
	if !valid_path(path) {return "", .Invalid_Source}
	out := make([dynamic]u8, allocator)
	defer if status != .Ok {delete(out)}
	if !put(&out, "file://") {return "", .Memory}
	digits := "0123456789ABCDEF"
	for i in 0 ..< len(path) {
		c := path[i]
		ok: bool
		if escaped_in_file_url(c) {
			escape := [3]u8{'%', digits[c >> 4], digits[c & 15]}
			ok = put(&out, string(escape[:]))
		} else {
			ok = put(&out, path[i:i + 1])
		}
		if !ok {return "", .Memory}
	}
	if len(out) > MAX_PATH_BYTES {return "", .Limit}
	return string(out[:]), .Ok
}

@(private)
is_file_uri :: proc(uri: string) -> bool {
	buf: [MAX_PATH_BYTES]u8
	_, ok := decode_file_url(uri, &buf)
	return ok
}
