package voice

// Negative controls for the model replay. The default is the empty string and
// no shipped build sets it. Accepted values: comparator, odd_length, cap,
// reorder, double_flush, missing_reap.
VOICE_MUTANT :: #config(VOICE_MUTANT, "")

#assert(VOICE_MUTANT == "" || VOICE_MUTANT == "comparator" || VOICE_MUTANT == "odd_length" || VOICE_MUTANT == "cap" ||
	VOICE_MUTANT == "reorder" || VOICE_MUTANT == "double_flush" || VOICE_MUTANT == "missing_reap")
