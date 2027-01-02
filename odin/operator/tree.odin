package operator

// Registry entries of the work hierarchy and prerequisite actions. Membership
// conveys no authority: the parser, the planner and the store still check every
// grant, the exact version, the topic scope and the revision.

@(private)
TREE_EDIT_FLAGS :: ` --profile local --target local --operation noko.work.`

ENTRY_WORK_TREE :: Entry {
	op        = .Work_Tree,
	id        = "noko.work.tree",
	group     = .Work,
	label     = "read the bounded placement graph below one item",
	syntax    = "noko work tree READ ROOT DEPTH",
	example   = `noko work tree --store "$DIR" --topic topic:demo 2 3`,
	effect    = {.Reads_Store},
	effect_in = "reads board.img; never creates, locks or repairs; refuses a malformed graph as corrupt_graph",
	grant     = .None,
	condition = WORK_READ_AUTH,
	offline   = "itself; noko work tree --help",
	limit     = "DEPTH 0 to 4095; each item once at its least distance; every traversed placement edge listed",
	result    = .Report,
}

ENTRY_WORK_DEPENDENCIES :: Entry {
	op        = .Work_Dependencies,
	id        = "noko.work.dependencies",
	group     = .Work,
	label     = "read direct prerequisites, blockers and readiness of one task",
	syntax    = "noko work dependencies READ TASK",
	example   = `noko work dependencies --store "$DIR" --topic topic:demo 3`,
	effect    = {.Reads_Store},
	effect_in = "reads board.img; never creates, locks or repairs; refuses a malformed graph as corrupt_graph",
	grant     = .None,
	condition = WORK_READ_AUTH,
	offline   = "itself; noko work dependencies --help",
	limit     = "one task of the selected topic; blockers are every reachable prerequisite that is not done",
	result    = .Report,
}

ENTRY_WORK_UNLINK :: Entry {
	op        = .Work_Unlink,
	id        = "noko.work.unlink",
	group     = .Work,
	label     = "remove one directed generic link",
	syntax    = "noko work unlink EDIT FROM TO",
	example   = `noko work unlink --store "$DIR" --topic topic:demo` + TREE_EDIT_FLAGS + `unlink --write --expected 8 3 2`,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = WORK_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = WORK_EDIT_AUTH,
	offline   = WORK_EDIT_OFFLINE,
	limit     = "the exact directed link must exist; prerequisites and placements stay",
	result    = .Report,
}

ENTRY_WORK_DEPEND :: Entry {
	op        = .Work_Depend,
	id        = "noko.work.depend",
	group     = .Work,
	label     = "require one task to be done before another starts or closes",
	syntax    = "noko work depend EDIT TASK REQUIRED",
	example   = `noko work depend --store "$DIR" --topic topic:demo` + TREE_EDIT_FLAGS + `depend --write --expected 9 3 2`,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = WORK_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = WORK_EDIT_AUTH,
	offline   = "noko work dependencies --store DIR --topic TOPIC TASK; noko work depend --help",
	limit     = "two tasks of one topic; no self, duplicate or cyclic prerequisite; 4096 prerequisites; changes only the board version",
	result    = .Report,
}

ENTRY_WORK_UNDEPEND :: Entry {
	op        = .Work_Undepend,
	id        = "noko.work.undepend",
	group     = .Work,
	label     = "remove one prerequisite",
	syntax    = "noko work undepend EDIT TASK REQUIRED",
	example   = `noko work undepend --store "$DIR" --topic topic:demo` + TREE_EDIT_FLAGS + `undepend --write --expected 10 3 2`,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = WORK_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = WORK_EDIT_AUTH,
	offline   = "noko work dependencies --store DIR --topic TOPIC TASK; noko work undepend --help",
	limit     = "the exact prerequisite must exist; indirect paths and statuses stay; changes only the board version",
	result    = .Report,
}

ENTRY_WORK_UNBLOCK :: Entry {
	op        = .Work_Unblock,
	id        = "noko.work.unblock",
	group     = .Work,
	label     = "move a blocked task back to todo when its prerequisites are done",
	syntax    = "noko work unblock EDIT TASK REVISION",
	example   = `noko work unblock --store "$DIR" --topic topic:demo` + TREE_EDIT_FLAGS + `unblock --write --expected 11 3 2`,
	effect    = {.Reads_Store, .Writes_Store},
	effect_in = WORK_EDIT_EFFECT,
	grant     = .Store_Write,
	condition = WORK_EDIT_AUTH,
	offline   = "noko work dependencies --store DIR --topic TOPIC TASK; noko work unblock --help",
	limit     = "blocked, unmanaged task at the exact REVISION; every transitive prerequisite done; unsatisfied_dependency otherwise",
	result    = .Report,
}
