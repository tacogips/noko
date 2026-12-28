package workboard

// The signed Delegate entry can be recovered even after the live lease ends.
// Input borrows the verified board state for the duration of its lock.
Turn_Assignment :: struct {
	topic: Topic_ID,
	task: Task_ID,
	owner, worker: Key,
	nonce: [16]u8,
	device, inode, bot, policy, topic_device, topic_inode: u64,
	attempt, generation, issued_at: u64,
	signed_entry: Digest,
	input: []u8,
}

turn_assignment :: proc(s: ^State, task: Task_ID, topic: Topic_ID) -> (Turn_Assignment, Reason) {
	i := managed_index(&s.handover, task)
	if i < 0 {return {}, .Missing_Task}
	m := &s.handover.tasks[i]
	if !m.delegated || m.topic != topic || m.input_seq == 0 || m.input_seq > u64(len(s.handover.log)) {
		return {}, .Scope_Mismatch
	}
	e := &s.handover.log[m.input_seq - 1]
	r := &e.req
	d := &r.delegation
	if d.route != .Delegate || r.task != task || r.topic != topic || r.actor != m.owner ||
	   r.device != s.handover.device || r.inode != s.handover.inode || r.nonce != s.handover.nonce ||
	   !signature_ok(r, e.sig) || entry_id(r, e.sig, e.at) != e.id {
		return {}, .Bad_Evidence
	}
	// Replay has verified that the first later request for this task names
	// the attempt issued by Assign. Without one the derived attempt is still it.
	attempt := m.attempt
	for &later in s.handover.log[m.input_seq:] {
		if later.req.task == task {
			attempt = later.req.attempt
			break
		}
	}
	return {
		topic = topic, task = task, owner = r.actor, worker = r.worker,
		nonce = r.nonce, device = r.device, inode = r.inode,
		bot = d.bot, policy = d.policy, topic_device = d.topic_device, topic_inode = d.topic_inode,
		attempt = attempt, generation = 1, issued_at = e.at,
		signed_entry = e.id, input = r.payload,
	}, .None
}

Turn_Claim :: struct {
	assignment: Turn_Assignment,
	version, revision, epoch, deadline: u64,
	name: Name,
	head, snapshot: Digest,
}

turn_claim :: proc(s: ^State, task: Task_ID, topic: Topic_ID, version, revision, now: u64, policy: Policy_Facts) -> (out: Turn_Claim, err: Reason) {
	a := turn_assignment(s, task, topic) or_return
	if !policy.active {return {}, .Inactive_Policy}
	if a.bot != policy.bot || a.topic_device != policy.device || a.topic_inode != policy.inode {return {}, .Foreign_Store}
	if a.policy != policy.revision {return {}, .Stale_Policy}
	if now == 0 || now < s.handover.last_at {return {}, .Clock_Regressed}
	m := &s.handover.tasks[managed_index(&s.handover, task)]
	if !lease_live(m, now) {return {}, .Lease_Expired}
	if m.attempt != a.attempt || m.generation != a.generation || m.worker != a.worker || m.policy != a.policy {
		return {}, .Stale_Lease
	}
	ti := find_task(s, task)
	if ti < 0 {return {}, .Missing_Task}
	if s.version != version || s.tasks[ti].revision != revision {return {}, .Stale_Revision}
	snapshot := current_snapshot(s, task) or_return
	if snapshot != m.snapshot {return {}, .Stale_Lease}
	return {a, version, revision, m.epoch, m.deadline, m.name, m.head, snapshot}, .None
}
