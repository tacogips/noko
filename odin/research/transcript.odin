package research

// The one archived note of a thread. The store sizes an append with the pieces
// the CLI renders, so the two cannot drift.

// The knowledge Markdown limit. Redaction never grows a transcript, so a raw
// size within the bound is also a prepared size within it.
TRANSCRIPT_MAX :: 16 * 1024 * 1024

@(rodata)
ROLE_NAMES := [Role]string{.User = "User", .Bot = "Bot", .DroneRef = "DroneRef"}

@(private)
HEAD :: "# Research conversation "
@(private)
TOPIC_LINE :: "\n\nTopic: "
@(private)
ROLE_SEPARATOR :: ": "
@(private)
ARTIFACT_LINE :: "\nArtifact: "
@(private)
NEWLINE :: "\n"

// Fills out, or only counts when out is nil. n is the size of everything put.
Transcript :: struct {
	out: []u8,
	n:   int,
}

@(private)
transcript_put :: proc(t: ^Transcript, parts: ..string) {
	for part in parts {
		if t.n <= len(t.out) {copy(t.out[t.n:], part)}
		t.n += len(part)
	}
}

// The note is the header, every turn in order, then the artifact line of every
// DroneRef turn in order.
transcript_header :: proc(t: ^Transcript, ref, topic: string) {
	transcript_put(t, HEAD, ref, TOPIC_LINE, topic, NEWLINE)
}

transcript_turn :: proc(t: ^Transcript, role: Role, text: string) {
	transcript_put(t, NEWLINE, ROLE_NAMES[role], ROLE_SEPARATOR, text, NEWLINE)
}

transcript_artifact :: proc(t: ^Transcript, text: string) {
	transcript_put(t, ARTIFACT_LINE, text, NEWLINE)
}

transcript_header_bytes :: proc(topic_bytes: int) -> u64 {
	return u64(len(HEAD) + REF_BYTES + len(TOPIC_LINE) + topic_bytes + len(NEWLINE))
}

// Everything one stored turn of text_bytes adds, its artifact line included.
transcript_turn_bytes :: proc(role: Role, text_bytes: int) -> u64 {
	n := len(NEWLINE) + len(ROLE_NAMES[role]) + len(ROLE_SEPARATOR) + text_bytes + len(NEWLINE)
	if role == .DroneRef {n += len(ARTIFACT_LINE) + text_bytes + len(NEWLINE)}
	return u64(n)
}

// Whether added more bytes keep a transcript of current bytes within the bound.
// Written so that no sum can wrap.
transcript_fits :: proc(current, added: u64) -> bool {
	return added <= TRANSCRIPT_MAX && current <= TRANSCRIPT_MAX - added
}
