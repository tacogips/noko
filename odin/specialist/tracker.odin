package specialist

import "core:unicode/utf8"

TRACKER_TTL :: 300
TRACKER_TITLE_SCALARS :: 200
TRACKER_DESCRIPTION_SCALARS :: 3000

Tracker_Lifecycle :: enum {Active, Succeeded, Failed, Cancelled}
Tracker_Status_Map :: [Tracker_Lifecycle]string

tracker_lifecycle :: proc(state: Task_State) -> Tracker_Lifecycle {
	#partial switch state {
	case .Completed: return .Succeeded
	case .Failed: return .Failed
	case .Cancelled: return .Cancelled
	case: return .Active
	}
}

tracker_prefix :: proc(text: string, scalars: int) -> string {
	at := 0
	for _ in 0..<scalars {
		if at == len(text) {break}
		_, width := utf8.decode_rune_in_string(text[at:])
		at += width
	}
	return text[:at]
}
