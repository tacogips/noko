package placement

// Value-only controller decisions. The host authenticates Evidence, validates
// canonical input/result bytes, and commits a step and its effects together.
LEASE_PEERS :: 2
LEASE_SILENCE_MS :: 1000
LEASE_CHILD_GRACE_MS :: 2000
Lease_Id :: [16]u8
Lease_Peer_Id :: [32]u8

Lease_Config :: struct {
	realm: Lease_Id,
	boot: Lease_Id,
	peers: [LEASE_PEERS]Lease_Enrollment,
	policy: u32,
	policy_digest: Digest,
	image: Digest,
	attempt_cap, charge_cap: u8,
}

Lease_Enrollment :: struct {
	id: Lease_Peer_Id,
	native: bool,
}

Lease_Peer :: struct {
	instance, session: Lease_Id,
	contact: u64,
	native, draining, stopped: bool,
}

Lease_Input :: struct {
	job: Lease_Id,
	name_len, head_len: u16,
	input_digest, head_digest: Digest,
}

Lease_Tuple :: struct {
	binding: Binding,
	realm: Lease_Id,
	peer: Lease_Peer_Id,
	instance: Lease_Id,
	policy: u32,
	policy_digest, image: Digest,
	attempt_cap, charge_cap: u8,
	input: Lease_Input,
	// This type denotes Remote_Only with the fixed native limits.
}

Lease_Evidence :: struct {
	peer: Lease_Peer_Id,
	instance, session: Lease_Id,
	epoch, policy: u32,
	policy_digest, image: Digest,
	capacity: u8,
	native: bool,
}

Lease_Kind :: enum u8 {
	Invalid, Open, Takeover, Tick, Join, Contact, Disconnect, Reserve,
	Ready, Authorize, Result, Cancel, Lose, Challenge, Stopped, Drain, Drained,
}

Lease_Event :: struct {
	kind: Lease_Kind,
	config: Lease_Config, // Open
	boot: Lease_Id,
	now: u64,
	epoch: u32, // Open, Takeover
	evidence: Lease_Evidence,
	peer: Lease_Peer_Id, // Reserve, Cancel
	input: Lease_Input, // Reserve
	native_consent: bool, // Reserve
	tuple: Lease_Tuple,
	code: u16,
	digest: Digest,
	challenge: Lease_Id,
}

Lease_Effect :: enum u8 {
	None, Assign, Go, Stop, Ack,
}

Lease_Reply :: struct {
	decision: Decision,
	effect: Lease_Effect,
	tuple: Lease_Tuple,
}

Lease_State :: struct {
	batch: State,
	config: Lease_Config,
	now: u64,
	peers: [LEASE_PEERS]Lease_Peer,
	tuple: Lease_Tuple,
	challenge: Lease_Id,
	charged: [MAX_ATTEMPTS]bool,
	drain_challenges: [LEASE_PEERS]Lease_Id,
}

Lease_Liveness :: enum u8 {Disconnected, Connected, Stopped}

Lease_View :: struct {
	epoch: u32,
	liveness: Lease_Liveness,
	contact: u64,
	occupied: bool,
	has_attempt: bool,
	tuple: Lease_Tuple,
	phase: Phase,
	expired: bool,
	charges, publications: u8,
	stop_pending: bool,
}

lease_peer_id_valid :: proc "contextless" (id: Lease_Peer_Id) -> bool {
	if id[0] < 'a' || id[0] > 'z' {return false}
	padding := false
	for byte in id {
		if byte == 0 {
			padding = true
			continue
		}
		if padding || !((byte >= 'a' && byte <= 'z') || (byte >= '0' && byte <= '9') || byte == '-') {return false}
	}
	return true
}

@(private = "file")
lease_index :: proc "contextless" (s: ^Lease_State, id: Lease_Peer_Id) -> int {
	for enrollment, index in s.config.peers {
		if enrollment.id == id {return index}
	}
	return -1
}

@(private = "file")
lease_config_valid :: proc "contextless" (config: Lease_Config) -> bool {
	return config.realm != {} && config.boot != {} && config.policy != 0 &&
	       config.policy_digest != {} && config.image != {} &&
	       config.attempt_cap >= 1 && config.attempt_cap <= MAX_ATTEMPTS &&
	       config.charge_cap >= 1 && config.charge_cap <= MAX_ATTEMPTS &&
	       lease_peer_id_valid(config.peers[0].id) && lease_peer_id_valid(config.peers[1].id) &&
	       config.peers[0].id != config.peers[1].id
}

@(private = "file")
lease_input_valid :: proc "contextless" (input: Lease_Input) -> bool {
	return input.job != {} && input.name_len >= 1 && input.name_len <= 64 &&
	       input.head_len <= 4096 && input.input_digest != {} && input.head_digest != {}
}

@(private = "file")
lease_connected :: proc "contextless" (peer: ^Lease_Peer, now: u64) -> bool {
	return peer.session != {} && !peer.stopped && now >= peer.contact && now - peer.contact < LEASE_SILENCE_MS
}

@(private = "file")
lease_tuple_for :: proc "contextless" (s: ^Lease_State, peer: int, input: Lease_Input) -> Lease_Tuple {
	return {
		s.batch.jobs[0].b, s.config.realm, s.config.peers[peer].id, s.peers[peer].instance,
		s.config.policy, s.config.policy_digest, s.config.image,
		s.config.attempt_cap, s.config.charge_cap, input,
	}
}

lease_invariant :: proc "contextless" (s: ^Lease_State) -> bool {
	if !s.batch.open {return s^ == {}}
	if !lease_config_valid(s.config) || s.batch.n != 1 || s.batch.epoch == 0 ||
	   s.batch.owner[0] < -1 || s.batch.owner[0] > 0 || s.batch.owner[1] != -1 ||
	   !invariant(&s.batch) {return false}
	j := &s.batch.jobs[0]
	if j.b.attempt != s.batch.launches || j.b.gen != u32(j.b.attempt) || j.b.gen != s.batch.next_gen ||
	   s.batch.launches > s.config.attempt_cap || s.batch.charges > s.config.charge_cap {return false}
	charges: u8
	for charged, index in s.charged {
		if charged {
			if index >= int(j.b.attempt) {return false}
			charges += 1
		}
	}
	if charges != s.batch.charges {return false}
	for peer, index in s.peers {
		if s.drain_challenges[index] != {} && (!peer.draining || peer.session == {}) {return false}
		if peer.contact > s.now || (peer.session != {} && (peer.instance == {} || peer.stopped)) {return false}
	}
	if j.b.attempt == 0 {return s.tuple == {} && s.challenge == {} && s.batch.owner[0] == -1}
	if j.b.idx != 0 || j.b.slot != 0 || j.b.epoch == 0 || j.b.epoch > s.batch.epoch ||
	   j.b.deadline < ATTEMPT_MS || j.b.deadline - ATTEMPT_MS > s.now ||
	   j.b.deadline > u64(max(i64)) - LEASE_CHILD_GRACE_MS {return false}
	if active(j.phase) && j.b.epoch != s.batch.epoch {return false}
	if (j.phase == .Charged || j.phase == .Done) && !s.charged[j.b.attempt - 1] {return false}
	if s.challenge != {} && (s.batch.owner[0] != 0 || (j.phase != .Lost && j.phase != .Done)) {return false}
	peer := lease_index(s, s.tuple.peer)
	return peer >= 0 && s.tuple.instance != {} && lease_input_valid(s.tuple.input) &&
	       s.tuple == lease_tuple_for(s, peer, s.tuple.input)
}

lease_view :: proc "contextless" (s: ^Lease_State, id: Lease_Peer_Id, now: u64, controller_contact: u64) -> (Lease_View, bool) {
	index := lease_index(s, id)
	if !s.batch.open || index < 0 || now < s.now || controller_contact > now {return {}, false}
	peer := &s.peers[index]
	view := Lease_View{epoch = s.batch.epoch, contact = peer.contact}
	if peer.stopped {
		view.liveness = .Stopped
	} else if now - controller_contact < LEASE_SILENCE_MS && lease_connected(peer, now) {
		view.liveness = .Connected
	}
	if s.tuple.peer == id {
		j := &s.batch.jobs[0]
		view.has_attempt = true
		view.tuple = s.tuple
		view.phase = j.phase
		if j.phase == .Queued && (s.batch.launches >= s.config.attempt_cap || s.batch.charges >= s.config.charge_cap) {
			view.phase = .Exhausted
		}
		view.expired = now >= j.b.deadline && j.phase != .Done
		view.occupied = s.batch.owner[0] == 0
		view.stop_pending = view.occupied && (j.phase == .Lost || j.phase == .Done)
		view.charges = s.batch.charges
		view.publications = j.published
	}
	return view, true
}

@(private = "file")
lease_batch_step :: proc "contextless" (s: ^Lease_State, ev: Event) -> Lease_Reply {
	decision, effect, _ := step(&s.batch, ev)
	reply := Lease_Reply{decision = decision, tuple = s.tuple}
	switch effect {
	case .None:
	case .Launch: reply.effect = .Assign
	case .Send_Go: reply.effect = .Go
	case .Send_Stop:
		if s.batch.owner[0] == 0 {reply.effect = .Stop}
	case .Ack: reply.effect = .Ack
	}
	return reply
}

@(private = "file")
lease_origin :: proc "contextless" (s: ^Lease_State, e: Lease_Evidence) -> int {
	index := lease_index(s, e.peer)
	if index < 0 || e.epoch != s.batch.epoch || e.policy != s.config.policy ||
	   e.policy_digest != s.config.policy_digest || e.image != s.config.image ||
	   e.capacity != 1 || e.instance == {} || e.session == {} {return -1}
	pinned := s.peers[index].instance
	if pinned != {} && pinned != e.instance {return -1}
	return index
}

// Clock observation is monotone. A host serializes cancellation and Tick
// before consuming a network result or sending a previously recorded Go.
lease_step :: proc "contextless" (s: ^Lease_State, ev: Lease_Event) -> Lease_Reply {
	if ev.now > u64(max(i64)) {return {}}
	if ev.kind == .Open {
		if s.batch.open || ev.epoch == 0 || ev.boot != ev.config.boot || !lease_config_valid(ev.config) {return {}}
		s^ = Lease_State{config = ev.config, now = ev.now}
		return lease_batch_step(s, {kind = .Open, n = 1, epoch = ev.epoch})
	}
	if !s.batch.open || ev.boot != s.config.boot || ev.now < s.now {return {}}
	s.now = ev.now
	j := &s.batch.jobs[0]
	b := j.b
	held := s.batch.owner[0] == 0
	#partial switch ev.kind {
	case .Takeover:
		if ev.epoch <= s.batch.epoch {return {}}
		for &peer in s.peers {peer.session = {}}
		s.challenge = {}
		s.drain_challenges = {}
		return lease_batch_step(s, {kind = .Takeover, epoch = ev.epoch})
	case .Tick:
		for &peer, index in s.peers {
			if !lease_connected(&peer, ev.now) {
				peer.session = {}
				s.drain_challenges[index] = {}
				if s.config.peers[index].id == s.tuple.peer {s.challenge = {}}
			}
		}
		if active(j.phase) && (s.batch.cancel || ev.now >= b.deadline) {return lease_batch_step(s, {kind = .Lost, b = b})}
		return {decision = .Idle}
	case .Cancel:
		if b.attempt != 0 && ev.peer != s.tuple.peer {return {decision = .Fenced}}
		return lease_batch_step(s, {kind = .Cancel})
	case .Lose:
		if !held || ev.tuple != s.tuple {return {decision = .Fenced}}
		return lease_batch_step(s, {kind = .Lost, b = b})
	case .Reserve:
		return lease_reserve(s, ev)
	case .Drain:
		index := lease_index(s, ev.peer)
		if index < 0 {return {decision = .Fenced}}
		peer := &s.peers[index]
		if peer.stopped {return {decision = .Duplicate}}
		peer.draining = true
		if held && ev.peer == s.tuple.peer && active(j.phase) {
			return lease_batch_step(s, {kind = .Lost, b = b})
		}
		return {decision = .Accepted}
	}

	index := lease_origin(s, ev.evidence)
	if index < 0 {return {decision = .Fenced}}
	peer := &s.peers[index]
	if ev.kind == .Join {
		if lease_connected(peer, ev.now) && peer.session != ev.evidence.session {return {decision = .Conflict}}
		if peer.session != ev.evidence.session {
			s.drain_challenges[index] = {}
			if held && ev.evidence.peer == s.tuple.peer {s.challenge = {}}
		}
		if peer.stopped {peer.draining = false}
		peer.instance = ev.evidence.instance
		peer.session = ev.evidence.session
		peer.contact = ev.now
		peer.native = ev.evidence.native
		peer.stopped = false
		return {decision = .Accepted}
	}
	if peer.session != ev.evidence.session || peer.native != ev.evidence.native {return {decision = .Fenced}}
	if ev.kind == .Disconnect {
		peer.session = {}
		s.drain_challenges[index] = {}
		if ev.evidence.peer == s.tuple.peer {s.challenge = {}}
		return {decision = .Accepted}
	}
	if !lease_connected(peer, ev.now) {return {decision = .Fenced}}
	if ev.kind == .Contact {
		peer.contact = ev.now
		return {decision = .Accepted}
	}
	if peer.draining && !(held && ev.evidence.peer == s.tuple.peer) {
		if ev.kind == .Challenge && ev.challenge != {} && ev.tuple == {} {
			s.drain_challenges[index] = ev.challenge
			return {decision = .Accepted, effect = .Stop}
		}
		if ev.kind == .Drained {
			if ev.challenge == {} || ev.challenge != s.drain_challenges[index] || ev.tuple != {} {
				return {decision = .Fenced}
			}
			s.drain_challenges[index] = {}
			peer.session = {}
			peer.stopped = true
			return {decision = .Accepted, effect = .Ack}
		}
	}
	if b.attempt == 0 || ev.evidence.peer != s.tuple.peer || ev.tuple != s.tuple {
		return {decision = .Fenced}
	}
	#partial switch ev.kind {
	case .Challenge:
		if !held || (j.phase != .Lost && j.phase != .Done) || ev.challenge == {} {return {}}
		s.challenge = ev.challenge
		return {decision = .Accepted, effect = .Stop, tuple = s.tuple}
	case .Stopped:
		if !held || s.challenge == {} || ev.challenge != s.challenge {return {decision = .Fenced}}
		s.challenge = {}
		return lease_batch_step(s, {kind = .Stopped, b = b})
	case .Result:
		if j.phase == .Done {
			return lease_batch_step(s, {kind = .Result, b = b, code = ev.code, digest = ev.digest, now = ev.now})
		}
	}
	if !held || b.epoch != s.batch.epoch {return {decision = .Fenced}}
	if s.batch.cancel {return {decision = .Refused_Cancelled}}
	if ev.now >= b.deadline {return {decision = .Refused_Late}}
	if !ev.evidence.native || !s.config.peers[index].native || peer.draining {return {decision = .Refused_State}}
	#partial switch ev.kind {
	case .Ready:
		return lease_batch_step(s, {kind = .Ready, b = b})
	case .Authorize:
		if j.phase == .Ready && s.batch.charges >= s.config.charge_cap {return {decision = .Refused_Limit}}
		reply := lease_batch_step(s, {kind = .Authorize, b = b, now = ev.now})
		if reply.decision == .Authorized {s.charged[b.attempt - 1] = true}
		return reply
	case .Result:
		return lease_batch_step(s, {kind = .Result, b = b, code = ev.code, digest = ev.digest, now = ev.now})
	}
	return {}
}

@(private = "file")
lease_reserve :: proc "contextless" (s: ^Lease_State, ev: Lease_Event) -> Lease_Reply {
	index := lease_index(s, ev.peer)
	if index < 0 {return {decision = .Fenced}}
	peer := &s.peers[index]
	if s.batch.cancel {return {decision = .Refused_Cancelled}}
	if s.batch.owner[0] == 0 || s.batch.jobs[0].phase != .Queued ||
	   !lease_connected(peer, ev.now) || peer.draining || !peer.native || !ev.native_consent || !s.config.peers[index].native {
		return {decision = .Refused_State}
	}
	if !lease_input_valid(ev.input) || (s.tuple.binding.attempt != 0 && s.tuple.input != ev.input) {
		return {decision = .Conflict}
	}
	if s.batch.launches >= s.config.attempt_cap || s.batch.charges >= s.config.charge_cap ||
	   ev.now > u64(max(i64)) - ATTEMPT_MS - LEASE_CHILD_GRACE_MS {return {decision = .Refused_Limit}}
	reply := lease_batch_step(s, {kind = .Schedule, now = ev.now})
	if reply.decision == .Reserved {
		s.tuple = lease_tuple_for(s, index, ev.input)
		reply.tuple = s.tuple
	}
	return reply
}

// Canonical tuple used for durable binding and authenticated traffic. Version,
// Remote_Only, native and the four enforced limits are encoded explicitly.
LEASE_TUPLE_BYTES :: 252

lease_encode_tuple :: proc "contextless" (t: ^Lease_Tuple) -> [LEASE_TUPLE_BYTES]u8 {
	out: [LEASE_TUPLE_BYTES]u8
	out[0], out[1], out[2] = 1, 1, 1
	lease_put_uint(out[3:5], 10)
	lease_put_uint(out[5:7], 32)
	lease_put_uint(out[7:11], 65536)
	lease_put_uint(out[11:15], 0)
	out[15], out[16], out[17] = t.binding.idx, t.binding.slot, t.binding.attempt
	lease_put_uint(out[18:22], u64(t.binding.epoch))
	lease_put_uint(out[22:26], u64(t.binding.gen))
	lease_put_uint(out[26:34], t.binding.deadline)
	copy(out[34:50], t.realm[:])
	copy(out[50:82], t.peer[:])
	copy(out[82:98], t.instance[:])
	lease_put_uint(out[98:102], u64(t.policy))
	copy(out[102:134], t.policy_digest[:])
	copy(out[134:166], t.image[:])
	out[166], out[167] = t.attempt_cap, t.charge_cap
	copy(out[168:184], t.input.job[:])
	lease_put_uint(out[184:186], u64(t.input.name_len))
	lease_put_uint(out[186:188], u64(t.input.head_len))
	// Both digests are fixed width. The second starts immediately after the first.
	copy(out[188:220], t.input.input_digest[:])
	copy(out[220:252], t.input.head_digest[:])
	return out
}

lease_decode_tuple :: proc "contextless" (data: []u8) -> (Lease_Tuple, bool) {
	if len(data) != LEASE_TUPLE_BYTES || data[0] != 1 || data[1] != 1 || data[2] != 1 ||
	   lease_get_uint(data[3:5]) != 10 || lease_get_uint(data[5:7]) != 32 ||
	   lease_get_uint(data[7:11]) != 65536 || lease_get_uint(data[11:15]) != 0 {return {}, false}
	t: Lease_Tuple
	t.binding = {idx = data[15], slot = data[16], attempt = data[17],
		epoch = u32(lease_get_uint(data[18:22])), gen = u32(lease_get_uint(data[22:26])),
		deadline = lease_get_uint(data[26:34])}
	copy(t.realm[:], data[34:50])
	copy(t.peer[:], data[50:82])
	copy(t.instance[:], data[82:98])
	t.policy = u32(lease_get_uint(data[98:102]))
	copy(t.policy_digest[:], data[102:134])
	copy(t.image[:], data[134:166])
	t.attempt_cap, t.charge_cap = data[166], data[167]
	copy(t.input.job[:], data[168:184])
	t.input.name_len = u16(lease_get_uint(data[184:186]))
	t.input.head_len = u16(lease_get_uint(data[186:188]))
	copy(t.input.input_digest[:], data[188:220])
	copy(t.input.head_digest[:], data[220:252])
	if t.binding.idx != 0 || t.binding.slot != 0 || t.binding.attempt < 1 || t.binding.attempt > t.attempt_cap ||
	   t.binding.gen != u32(t.binding.attempt) || t.binding.epoch == 0 ||
	   t.binding.deadline < ATTEMPT_MS || t.binding.deadline > u64(max(i64)) - LEASE_CHILD_GRACE_MS ||
	   t.realm == {} || !lease_peer_id_valid(t.peer) || t.instance == {} || t.policy == 0 ||
	   t.policy_digest == {} || t.image == {} || t.attempt_cap < 1 || t.attempt_cap > MAX_ATTEMPTS ||
	   t.charge_cap < 1 || t.charge_cap > MAX_ATTEMPTS || !lease_input_valid(t.input) {return {}, false}
	return t, true
}

@(private = "file")
lease_put_uint :: proc "contextless" (out: []u8, value: u64) {
	for i in 0 ..< len(out) {out[len(out) - i - 1] = u8(value >> uint(8 * i))}
}

@(private = "file")
lease_get_uint :: proc "contextless" (bytes: []u8) -> u64 {
	value: u64
	for byte in bytes {value = value << 8 | u64(byte)}
	return value
}
