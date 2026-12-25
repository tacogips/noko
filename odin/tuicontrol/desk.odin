// Pure decisions of the topic and Needs You screens of `noko tui`: what may be
// asked, when a confirmation counts and which child processes are live. No act
// happens here. Contract: docs/migration/noko-tui-topics.md
package tuicontrol

DESK_CHILDREN :: 4 // sends and answers this session started and that still run
SUBJECT_BYTES :: 128

Act :: enum u8 {None, Send, Cancel, Approve, Reject, Answer_Yes, Answer_No}

// What an act is about. stamp separates two versions of one id: the creation
// time of a proposal, the park revision of a question, else zero.
Subject :: struct {
	id:    [SUBJECT_BYTES]u8,
	used:  int,
	stamp: u64,
}

// Armed waits until its prompt is on the screen. Only Ready can be confirmed.
Desk_Phase :: enum u8 {Idle, Armed, Ready}

Desk_Notice :: enum u8 {
	None,
	Not_Done, // the operator went back
	Changed, // the subject is no longer offered
	Not_Eligible,
	In_Progress, // an answer to this very question is running
	Full, // every child place is taken
	Repeat_Key, // the key came together with other input
	No_Launch, // started without launch options
	Empty,
	Not_Started,
}

Desk_Child :: struct {
	act:     Act, // None is a free place
	subject: Subject,
}

Desk :: struct {
	phase:    Desk_Phase,
	act:      Act,
	subject:  Subject,
	notice:   Desk_Notice,
	children: [DESK_CHILDREN]Desk_Child,
}

// False when id is empty or too long.
subject_make :: proc "contextless" (id: string, stamp: u64) -> (s: Subject, ok: bool) {
	if len(id) == 0 || len(id) > SUBJECT_BYTES {return}
	s.used = copy(s.id[:], id)
	s.stamp = stamp
	return s, true
}

@(private)
is_answer :: proc "contextless" (a: Act) -> bool {
	return a == .Answer_Yes || a == .Answer_No
}

@(private)
desk_place :: proc "contextless" (d: ^Desk, act: Act, subject: Subject) -> int {
	for &child, i in d.children {
		if child.act == .None {
			child = {act, subject}
			return i
		}
	}
	d.notice = .Full
	return -1
}

// Ask for a decision. permitted is false when the act needs launch options that
// were not given. Send never comes here.
desk_arm :: proc "contextless" (d: ^Desk, act: Act, subject: Subject, eligible, permitted: bool) -> bool {
	if d.phase != .Idle || act == .None || act == .Send || subject.used == 0 {return false}
	d.notice = .None
	switch {
	case !eligible: d.notice = .Not_Eligible
	case !permitted: d.notice = .No_Launch
	case is_answer(act):
		for child in d.children {
			if is_answer(child.act) && child.subject == subject {d.notice = .In_Progress}
		}
	}
	if d.notice != .None {return false}
	d.phase, d.act, d.subject = .Armed, act, subject
	return true
}

// After every paint. shown: the whole prompt is on the screen and no input was
// waiting when it was drawn.
desk_drawn :: proc "contextless" (d: ^Desk, shown: bool) {
	if d.phase != .Idle {d.phase = .Ready if shown else .Armed}
}

@(private)
desk_close :: proc "contextless" (d: ^Desk, notice: Desk_Notice) {
	d.phase, d.act, d.subject, d.notice = .Idle, .None, {}, notice
}

desk_back :: proc "contextless" (d: ^Desk) {
	if d.phase != .Idle {desk_close(d, .Not_Done)}
}

// After every refresh. offered: the subject is still there and eligible.
desk_refreshed :: proc "contextless" (d: ^Desk, offered: bool) {
	if d.phase != .Idle && !offered {desk_close(d, .Changed)}
}

// The act to carry out now, exactly once, or None. alone: the key was the only
// byte of its read and no input was waiting. An answer also takes a place.
desk_confirm :: proc "contextless" (d: ^Desk, alone: bool) -> (act: Act, subject: Subject, place: int) {
	place = -1
	if d.phase != .Ready {return}
	if !alone {
		d.notice = .Repeat_Key
		return
	}
	act, subject = d.act, d.subject
	desk_close(d, .None)
	if is_answer(act) {
		place = desk_place(d, act, subject)
		if place < 0 {return .None, {}, -1}
	}
	return
}

// Submit a message to a topic. The place of the child to start, or -1.
desk_send :: proc "contextless" (d: ^Desk, topic: Subject, bytes: int, permitted, alone: bool) -> int {
	if d.phase != .Idle {return -1}
	d.notice = .None
	switch {
	case !permitted: d.notice = .No_Launch
	case bytes <= 0: d.notice = .Empty
	case !alone: d.notice = .Repeat_Key
	}
	if d.notice != .None {return -1}
	return desk_place(d, .Send, topic)
}

// The child of this place ended, or never started. A second call does nothing.
desk_ended :: proc "contextless" (d: ^Desk, place: int, started: bool) {
	if place < 0 || place >= len(d.children) || d.children[place].act == .None {return}
	d.children[place] = {}
	if !started {d.notice = .Not_Started}
}

// Seconds before a proposal expires, as the store decides it: a clock behind
// the creation time does not expire it.
expiry_left :: proc "contextless" (created, now, lifetime: i64) -> i64 {
	if now < created {return lifetime}
	age := u64(now) - u64(created)
	return 0 if age >= u64(lifetime) else lifetime - i64(age)
}
