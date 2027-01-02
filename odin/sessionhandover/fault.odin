package sessionhandover

// Failures outside the signed record decision.
Fault :: enum u8 {
	None,
	Unsafe_Store,
	Unsafe_Run_Store,
	Busy,
	Run_Unavailable,
	Run_Unconfirmed,
	Board,
	Indeterminate,
	Clock,
}
