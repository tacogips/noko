#+build darwin
package handoff

import "core:fmt"

@(private)
SERIAL_MAX :: (u64(1) << 56) - 1

@(private)
MODEL :: "tests/deskproof/handoff.qnt"

@(private)
Site :: struct {path: string, step: int}

@(private)
fail :: proc(s: Site, field: string, expected, actual: any) -> bool {
	fmt.eprintfln("handoff trace=%q step=%d field=%s expected=%v actual=%v",
		s.path, s.step, field, expected, actual)
	return false
}

@(private)
same :: proc(s: Site, field: string, expected, actual: $T) -> bool {
	return expected == actual || fail(s, field, expected, actual)
}

@(private)
Op :: enum {
	init, offerPublish, offerInvalidate, offerTake, review, peer, launch, generationBoundary, spawn,
	frame, persist, queue, flush, receive, reserve, competingReserve, mkdir, start, issue, finish, stop,
	loss, exit, reconcile, retire, signal,
	offerSuccessor, offerTakeExact, offerInvalidateExact, allocateTicket, enterKey, beforeQueue,
	queueFailed, childFailure, sampleRunningWait,
}

@(private)
Phase :: enum {
	Idle, Enqueued, Active, Rejected, Blocked, Exited, Reconciled, Retired,
}

@(private)
Child :: enum {
	None, Intent, PreparedReceived, Reserved, StartReceived, Directory, Started,
}

@(private)
Disk :: enum {
	Idle, Intent, Prepared, Confirmed, Acknowledged,
}

@(private)
Pending :: enum {
	None, Prepared, Confirmed, Acknowledged,
}

@(private)
Ack :: enum {
	None, PreparedQueued, PreparedFlushed, StartQueued, StartFlushed,
}

@(private)
Mode :: enum {
	Instance, Concurrent, Reload, Catalog,
}

@(private)
Peer :: enum {
	None, Full, UntargetedBlock, Confirmed, Prepared, AckPending, Blocked, Settled, Won,
}

@(private)
Winner :: enum {
	None, Completed, Cancelled, Failed,
}

@(private)
Loss :: enum {
	None, Prepared, Start, owner, expiry,
}

@(private)
Status :: enum {
	Idle, Pending, Busy, Indeterminate, Stale, Refused, Requested, Committed, AdmissionInterrupted,
	Completed, Cancelled, Failed,
}

@(private)
Result :: enum {
	Idle, Published, Refused, Invalidated, Stale, Taken, Affirmative, Full, UntargetedBlock, Confirmed,
	Prepared, AckPending, Blocked, Settled, Pending, Indeterminate, Busy, Max, Acknowledged,
	AdmissionInterrupted, Queued, Flushed, Received, Reserve, Created, Start, Issued, Completed,
	Cancelled, Failed, Ignored, Requested, PreparedLost, Interrupted, Exited, Signalled, Suppressed,
	Allocated, Observed, Locked, None, TERM, KILL,
}

@(private)
Binding :: struct {
	session: u64,
	plan: u64,
	instance: u64,
	grant: u64,
	stamp: u64,
	access: u64,
	bytes: u64,
	route: u64,
	level: u64,
	consent: bool,
}

@(private)
Projection :: struct {
	phase: Phase,
	child: Child,
	disk: Disk,
	durable: Disk,
	pending: Pending,
	ack: Ack,
	visible: bool,
	premature: bool,
	committed: bool,
	offer: u64,
	serial: u64,
	ticket: u64,
	lastTicket: u64,
	generation: u64,
	nextSession: u64,
	mode: Mode,
	frozen: Binding,
	actual: Binding,
	reviewed: bool,
	owner: bool,
	live: bool,
	stop: bool,
	exited: bool,
	locked: bool,
	uncertain: bool,
	blocked: bool,
	retryable: bool,
	reaped: bool,
	orphan: bool,
	peer: Peer,
	reserved: bool,
	abandoned: bool,
	mkdir: bool,
	started: bool,
	issued: u64,
	winner: Winner,
	loss: Loss,
	status: Status,
	physical: bool,
	takenSerial, takenKey, offerKey, hubCounter: u64,
	keyHeld: bool,
	sendCut: Send_Cut,
	fileSynced: bool,
	childFailure, childResult: Failure,
	pid, birth: u64,
	waited: Wait,
	elapsed: u64,
	termSent, killSent: bool,
}

@(private)
Argument :: enum {
	Instance, Concurrent, Reload, Catalog,
	Full, UntargetedBlock, Confirmed, Prepared, AckPending, Blocked, Settled,
	Prepare, Reserved, Admitted, rename, directorySync, broken, wrongPredecessor,
	Prepared_Ack, Start_Ack, PreparedQueued, StartQueued, PreparedFlushed, StartFlushed,
	exact, rows, bytes, route, level, grant, stamp, consent,
	Completed, Cancelled, Failed, socket, owner, expiry, wait, orphan, uncertain,
	absent, settled, damaged, busy, wrongBirth, wrongPin, physical, fileSync,
}

@(private)
Stimulus :: struct {op: Op, arg: string, key: u64, review: Binding, offer_key: u64}

@(private)
Schema :: enum {Legacy, Frozen, Current}

@(private)
Start :: struct {
	physical: bool,
	serial_before, hub_before: u64,
}

@(private)
Failure :: enum {None, AdmissionInterrupted, Indeterminate}

@(private)
Exchange :: enum {None, Prepare, Reserved}

@(private)
Send_Cut :: enum {None, Prepared_Ack, Start_Ack}

@(private)
Wait :: enum {None, Running, Exited, Uncertain}

@(private)
History :: struct {
	prevFailure, prevResult: Failure,
	exchange: Exchange,
	expected: Failure,
}

@(private)
Event :: struct {
	op: Op,
	arg: string,
	key: u64,
	input: Binding,
	result: Result,
}

@(private)
Row :: struct {
	event: Event,
	after: Projection,
	dispatched: bool,
	history: History,
}

// Stable fixture names for the two synthetic bindings in the reviewed model.
@(private)
PLAN_A :: Binding{session = 1, plan = 1, instance = 11, grant = 21, stamp = 1,
	access = 1, bytes = 1, route = 1, level = 1, consent = true}

@(private)
PLAN_B :: Binding{session = 1, plan = 2, instance = 12, grant = 22, stamp = 1,
	access = 1, bytes = 1, route = 1, level = 1, consent = true}
