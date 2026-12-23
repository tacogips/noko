package workplan

// Typed input of one signed session record. The reason bytes inside the intent
// are borrowed from the caller. The expected version is the board version the
// caller was granted, and the store compares it again under its writer lock.

import wb "../workboard"

// Largest canonical session intent. Callers use it to bound wire input.
MAX_SESSION_WIRE :: 1024 + wb.MAX_TEXT

Session_Req :: struct {
	signed:   wb.Session_Intent,
	sig:      wb.Signature,
	expected: u64,
	// Set only when the caller asserted a task. It is compared, never chosen.
	task:     Maybe(wb.Task_ID),
}
