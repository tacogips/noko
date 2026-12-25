package research

// Admit one append batch of width one to MAX_BATCH. Sequences start at zero and must
// stay within the signed SQLite range, and the transcript within TRANSCRIPT_MAX.
admit_append :: proc(f: Thread_Facts, a: Admission) -> Admit_Result {
	when MUTANT != "owner_omitted" {
		if f.owner != a.owner {return .Foreign}
	}
	if f.topic != a.topic {return .Not_Writable}
	if f.status != .Open || f.failed {return .Not_Writable}
	when MUTANT != "archived_append" {
		if f.archived {return .Not_Writable}
	}
	if f.conflict {return .Not_Writable}
	if f.revision != a.revision {return .Stale}
	when MUTANT != "seq_overflow" {
		if a.width < 1 || a.width > MAX_BATCH || f.last_seq < -1 {return .Overflow}
		if f.last_seq > max(i64) - i64(a.width) {return .Overflow}
	}
	when MUTANT != "transcript_overflow" {
		if !transcript_fits(f.bytes, a.added) {return .Overflow}
	}
	return .Admitted
}

// What follows one answer turn.
Round :: enum u8 {
	Answer,
	Launch,
	Limit,
}

// round counts from zero; drones is the number already run for this question.
// A negative count refuses.
decide_round :: proc(round, drones: int, needs_drone: bool) -> Round {
	if round < 0 || drones < 0 {return .Limit}
	if !needs_drone {return .Answer}
	if round >= MAX_ROUNDS - 1 || drones >= MAX_DRONES {return .Limit}
	return .Launch
}

// The board snapshot facts the promotion recovery rule reads.
Board_Facts :: struct {
	version:       u64, // current board version
	present:       bool, // a task with the planned ID exists
	edit_version:  u64,
	revision:      u64,
	content_match: bool, // topic, Task kind, primary parent and title
}

Recovery :: enum u8 {
	Apply, // apply the recorded intent at its version
	Replace, // plan a new intent from a fresh snapshot
	Adopt, // the planned card is exactly this publication
	Corrupt, // the store is below the recorded version
	Indeterminate, // unknown origin, keep the intent and create nothing
}

recover_promotion :: proc(expected_version: u64, b: Board_Facts) -> Recovery {
	if b.version == expected_version {return .Apply}
	if b.version < expected_version {return .Corrupt}
	if !b.present {return .Replace}
	as_created := expected_version < max(u64) && b.edit_version == expected_version + 1 && b.revision == 0
	if as_created {
		when MUTANT == "title_only_adoption" {
			return .Adopt
		} else {
			return b.content_match ? .Adopt : .Replace
		}
	}
	return .Indeterminate
}

// The published knowledge facts for one archive intent.
Archive_Facts :: struct {
	live:      bool, // a live note holds the intended ID
	match:     bool, // category, place, topic and markdown are identical
	tombstone: bool,
}

Archive_Recovery :: enum u8 {
	Publish,
	Record,
	Replace,
	Indeterminate,
}

recover_archive :: proc(f: Archive_Facts) -> Archive_Recovery {
	if f.live {return f.match ? .Record : .Replace}
	if f.tombstone {return .Indeterminate}
	return .Publish
}

// The archive and the promotion intent share these two rules. Another writer may
// act between a read and a write, so both are decided again inside the write
// transaction.
Intent_Step :: enum u8 {
	Write,
	Stale, // the store no longer holds what this writer read
	Finished, // the publication is already recorded
}

// Claiming or replacing an intent. unchanged: the store holds exactly the intent
// the writer read, or still none.
claim_intent :: proc(published, unchanged: bool) -> Intent_Step {
	if published {return .Finished}
	when MUTANT != "blind_claim" {
		if !unchanged {return .Stale}
	}
	return .Write
}

// Completing a publication. recorded is the target of the finished publication,
// intent that of the open intent and target that of this writer; zero is absent.
// same: the open intent equals, field for field, the one this writer published
// under. A replacement may keep the target.
complete_intent :: proc(recorded, intent, target: u64, same: bool) -> Intent_Step {
	if target == 0 {return .Stale}
	if recorded != 0 {return recorded == target ? .Finished : .Stale}
	when MUTANT != "stale_completion" {
		if intent != target {return .Stale}
		when MUTANT != "target_only_completion" {
			if !same {return .Stale}
		}
	}
	return .Write
}

Receipt_Status :: enum u8 {
	Missing,
	Pending,
	Done,
	Failed,
}

Observation :: enum u8 {
	Wait,
	Succeed,
	Fail,
	Stopped, // the executor ended before a receipt
	Not_Found,
}

// Only a matching Done receipt succeeds.
observe_receipt :: proc(status: Receipt_Status, matches, host_running: bool) -> Observation {
	switch status {
	case .Missing:
		return .Not_Found
	case .Failed:
		return .Fail
	case .Done:
		when MUTANT != "early_success" {
			if !matches {return .Fail}
		}
		return .Succeed
	case .Pending:
		when MUTANT == "early_success" {
			return .Succeed
		} else {
			return host_running ? .Wait : .Stopped
		}
	}
	return .Fail
}

// A promotion repeats only for the same recorded owner, thread and title.
repeat_promotion :: proc(linked: bool) -> bool {
	when MUTANT == "duplicate_promotion" {
		return false
	} else {
		return linked
	}
}

// Retrieval keeps a hit only when its reread topic is still allowed.
allow_hit :: proc(source_topic: string, chosen: string, general_allowed: bool) -> bool {
	when MUTANT == "skip_recheck" {
		return true
	} else {
		if source_topic == chosen {return true}
		return general_allowed && source_topic == GENERAL_TOPIC
	}
}
