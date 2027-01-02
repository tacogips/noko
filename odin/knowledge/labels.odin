package knowledge

// Pure spellings of categories and provenance used by hosts, and the next free
// note identifier.

CATEGORY_KNOWLEDGE :: "knowledge"
CATEGORY_CHAT_LOG :: "chat-log"

category_parse :: proc(text: string) -> (Category, bool) {
	switch text {
	case CATEGORY_KNOWLEDGE: return .Knowledge, true
	case CATEGORY_CHAT_LOG: return .Chat_Log, true
	}
	return .Knowledge, false
}

category_name :: proc(c: Category) -> string {
	switch c {
	case .Knowledge: return CATEGORY_KNOWLEDGE
	case .Chat_Log: return CATEGORY_CHAT_LOG
	}
	return ""
}

provenance_name :: proc(p: Provenance) -> string {
	switch p {
	case .User: return "Human"
	case .AI: return "Ai"
	case .System: return "System"
	}
	return ""
}

// One past the highest identifier ever used, live or tombstoned, so no
// identifier is recycled. False when the identifier space is exhausted.
next_note_id :: proc(s: ^State) -> (Note_ID, bool) {
	highest := Note_ID(0)
	if len(s.notes) > 0 {highest = s.notes[len(s.notes) - 1].id}
	if len(s.tombs) > 0 {highest = max(highest, s.tombs[len(s.tombs) - 1].id)}
	next, ok := succ(u64(highest))
	return Note_ID(next), ok
}
