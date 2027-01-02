package eventschedules

// Pure decisions for `noko events schedules list|inspect|cancel` over the
// configured sources of events.json. Time and snapshot facts arrive as values.
// Nothing here reads a file, a clock, the environment or a database.
// Follows noko-events contract.rs and validate.rs at a5e62e1.

Kind :: enum u8 {
	Cron,
	Webhook,
	Webhooky,
	Discord,
	File_Change,
	Slack,
	Telegram,
	Matrix,
	S3_Repository,
	Sequential_List,
	Chat_Sdk,
	Custom,
}

Overlap :: enum u8 {
	Skip,
	Queue,
	Cancel_Running,
	Concurrent,
}

OVERLAP_NAMES := [Overlap]string {
	.Skip           = "skip",
	.Queue          = "queue",
	.Cancel_Running = "cancel-running",
	.Concurrent     = "concurrent",
}

// One typed source. Strings are borrowed from the caller.
Source :: struct {
	kind:        Kind,
	id:          string,
	schedule:    string, // cron only
	paused:      bool, // cron and file-change
	overlap:     Overlap,
	has_overlap: bool, // a non-null overlap policy on a non-cron source
	fetch_uuid:  string, // webhooky only, as are the next five
	plugin:      string,
	has_plugin:  bool,
	hook:        string,
	has_hook:    bool,
	env:         []string,
}

Rule :: struct {
	id:        string,
	source:    string,
	workflow:  string,
	templates: []string, // every string value inside input_template, in order
}

Config :: struct {
	sources:   []Source,
	rules:     []Rule,
	env_names: []string,
}

// One schedule row. next is meaningful only when has_next.
Row :: struct {
	id:       string,
	schedule: string,
	paused:   bool,
	overlap:  Overlap,
	has_next: bool,
	next:     i64,
}
