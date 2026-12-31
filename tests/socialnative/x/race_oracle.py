"""Independent evidence reader for the native X race journey.

Call audit_pair(*, event_files, bindings, fixture, peer) after both physical
exits. Pass two sealed event byte strings and two Binding values in submission
order. Fixture expectations come from isolated inputs and an independent
authenticated directory inspection. Peer comes from the same execution and
uses the shared ticket for observations made at actual accept, full request
and first reply. This call has no access to stdout or stderr. Persist its
Prediction (or safe AuditError) before reading any captured output.

Then call verify_pair(*, prediction, terminals, settlement, forbidden).
Supply both raw Terminal values in submission order, and Settlement for the
two separate +301 calls. Always collect historical_predicates and the
independent scheduled controls, including on an integrated sample failure.

Use audit_fault(*, event_file, binding, fixture, peer, fault) for separate
zero-send fixtures. Use audit_status(*, event_file, binding, fixture, peer)
for an operand-free reader in a held prefix or at settlement. Both return
a Row, checked by verify_terminal. For audit_status, the inventory is the
same independently inspected snapshot before and after the reader.

The native evidence binds operands at the call sites that own them:
approval coordinates under shared apply, authority and wire under each
authorization, and matched evidence under the authenticated receipt.
The earlier offline witness format binds operands inside predicate spans.

For the exclusive-create submission binary, the caller must set
Binding(..., lock_grammar=2) when binding the independently pinned
binary_sha256. Use the same selection for the pair, fault, and status
invocations of that binary. The packed header and slots are still ABI v1.
Only a dedicated preexisting-lock control passes preexisting_submission=True
to audit_pair, with a preserved initial submission entry.
"""

from collections import defaultdict, deque
from dataclasses import dataclass
import json

from race_oracle_events import AuditError, Binding, ZERO, decode_events, require
from race_oracle_business import LEGACY_RECORD_SIZE, NATIVE_RECORD_SIZE, NativeEvidence
from race_oracle_files import (
    ACTION, CLAIM, CONSUMED, PREVIEW, RECEIPT, RESOLUTION, RECORD_SIZE,
    FileAudit, commitment, fingerprint, only, ordered, record_evidence,
)

C = "0 Complete 1 true"
U = "1 Unknown 0 false"
D = "2 Denied 0 false"
UNSENT = "1 Unsent 0 false"
COMPLETE, UNKNOWN, DENIED = 5, 7, 1
_RECORDS = (PREVIEW, CONSUMED, ACTION, CLAIM, RECEIPT)
_AUTH_APPLY = (2, 0, 0, 1, 18, 0)
_AUTH_STATUS = (7, 0, 0, 1, 18, 0)
_AUTH_PHASE = (2, 0, 1, 1, 18, 0)
_AUTH_WIRE = (2, 0, 1, 1, 18, 3)
_AUTH_PUBLISH = (6, 2, 1, 1, 18, 3)
_AUTH_PROJECT = (6, 2, 0, 1, 18, 0)


@dataclass(frozen=True)
class Fixture:
    """Parent-owned input and independently inspected evidence, in opaque form.

    records maps kind to Record from record_evidence for the expected leaves.
    initial/final map leaf commitment to Entry, including unrelated evidence.
    clock/submission/resource/resolution are leaf commitments. The submission
    commitment is derived from the independently authenticated Preview intent.
    confirmation holds the domain-4 operand commitments in role order. The runner pins
    the directory and verifies a closed, isolated process/peer topology with
    no outstanding descriptors from setup, replacement or other writers.
    ticket_count is the final atomic counter. barrier_tickets are independently
    observed parent-side ticket reservations, excluding peer tickets.
    directory_fd holds the descriptor numbers inherited by each role.
    Each decoded stream must use its role's number. The independently
    supplied bindings carry the pinned device and inode.
    grant_absent is independent evidence from the isolated account fixture
    that the current xw policy lacks create_post.
    """
    uid: int
    directory_fd: tuple
    issued: int
    expires: int
    now: tuple
    issued_tick: int
    records: dict
    initial: dict
    final: dict
    confirmation: tuple
    clock: bytes
    submission: bytes
    resource: bytes
    resolution: bytes
    ticket_count: int
    barrier_tickets: tuple = ()
    fault_consumed: bytes = ZERO
    grant_absent: bool = False


@dataclass(frozen=True)
class Request:
    connection: int
    head_ticket: int
    reply_ticket: int
    method: str
    authority: str
    target: str
    content_type: str
    body: bytes
    authorization_matches: bool  # independent exact singleton header validation
    status: int
    response: bytes


@dataclass(frozen=True)
class Peer:
    port: int
    accepts: tuple  # (connection ID, accept ticket), including pre-TLS failures
    requests: tuple
    pending: int
    unexpected: int


@dataclass(frozen=True)
class Row:
    cause: str
    header: str
    phase: int
    selected: bool = False
    frame: bool = True
    issued_overlap: bool = False


@dataclass(frozen=True)
class Prediction:
    roles: tuple
    winner: int
    inventory: tuple
    issued: int
    bounds: tuple
    submission_creator: int | None = None


@dataclass(frozen=True)
class Terminal:
    exit_code: int
    stdout: bytes
    stderr: bytes


@dataclass(frozen=True)
class Settlement:
    status: Terminal
    apply: Terminal
    inventory_after_status: dict
    inventory_after_apply: dict
    status_now: int
    apply_now: int
    peer_after_status: Peer
    peer_after_apply: Peer


class _Causal:
    """Satisfiability of ticket bounds and necessary kernel edges.

    Inner nodes are existential syscall linearization points. Sorting by
    observed end alone would misclassify both stale Missing and delayed flock.
    Within each row all consistent placements give the same cause. If there
    is no unique publisher or common identity the caller rejects the row.
    """
    def __init__(self, tickets):
        self.edges = defaultdict(set)
        self.nodes = set(tickets)
        for a, b in zip(sorted(tickets), sorted(tickets)[1:]):
            self.edge(a, b)

    def edge(self, a, b):
        self.nodes.update((a, b))
        self.edges[a].add(b)

    def inside(self, op, name):
        node = (op.begin.ticket, name)
        self.edge(op.begin.ticket, node)
        self.edge(node, op.end.ticket)
        return node

    def check(self):
        degree = dict.fromkeys(self.nodes, 0)
        for successors in self.edges.values():
            for dest in successors:
                degree[dest] += 1
        ready = deque(node for node, count in degree.items() if not count)
        count = 0
        while ready:
            node = ready.popleft()
            count += 1
            for dest in self.edges.get(node, ()):
                degree[dest] -= 1
                if not degree[dest]:
                    ready.append(dest)
        require(count == len(degree), "impossible causal order")


class _Process:
    def __init__(self, stream, fixture):
        self.role = stream.binding.role
        require(stream.directory_fd == fixture.directory_fd[self.role - 1],
                f"role {self.role} used a different directory descriptor than its inherited pin")
        self.s, self.f = stream, fixture
        self.files = FileAudit(stream, fixture)
        self.size = _record_size(fixture)
        require(stream.binding.lock_grammar == 1 or self.size == NATIVE_RECORD_SIZE,
                "exclusive submission grammar requires native evidence")
        self.native = NativeEvidence(stream, fixture, self.files) if self.size == NATIVE_RECORD_SIZE else None
        self.apply_scope = self.status_scope = self.reopen_scope = self.exchange = None
        self.reads, self.creates, self.locks = [], [], []
        self.decisive = None

    def find(self, code, args=None):
        matches = tuple(op for op in self.s.all(code) if args is None or op.args == args)
        return only(matches, "missing or duplicated branch operation")

    def one(self, code, args=None):
        return self.files.take(self.find(code, args))

    def _parent(self, op, scope):
        if self.native:
            require(op.begin.scope == (scope.begin.op if scope is not None else 0),
                    "business operation in the wrong scope")
        return op

    def pred(self, site, result=1, ordinal=0, *, optional=False, scope=None):
        if self.native:
            return self.native.site(scope, 30, (site, ordinal), result)
        if optional and not any(op.args == (site, ordinal) for op in self.s.all(30)):
            return None
        op = self.one(30, (site, ordinal))
        require(op.result == result, "branch predicate disagrees with independently determined row")
        return op

    def checks(self, *sites, ordinal=0, scope=None):
        return tuple(self.pred(site, ordinal=ordinal, scope=scope) for site in sites)

    def _compared(self, op, *expected):
        actual = self.files.nested(op, 21)
        for item in actual:
            self.files.take(item)
        require(sorted((item.args[0], item.begin.commitment) for item in actual) == list(expected),
                "live operand commitments disagree with fixture")

    def read(self, kind, scope=None):
        seq = self.s.all(1)
        require(len(seq) > len(self.reads), "required journal read missing")
        scope = self._parent(seq[len(self.reads)], scope)
        require(scope.args == (kind, self.size), "read leaf, kind or extent")
        if kind == RESOLUTION:
            leaf = self.f.resolution
        elif kind == CONSUMED and kind not in self.f.records:
            leaf = self.f.fault_consumed
        else:
            leaf = self.f.records[kind].leaf
        access = self.files.read(scope, leaf, kind)
        self.reads.append((kind, access))
        return access

    def lock(self, kind):
        scope = self._parent(self.find(5, (kind,)), self.apply_scope)
        access = self.files.locks(scope, self.f.submission if kind == 1 else self.f.resource)
        self.locks.append(access)
        return access

    def create(self, kind):
        record = self.f.records[kind]
        scope = self._parent(self.find(2, (kind, int(kind in (CLAIM, RECEIPT)), self.size)), self.apply_scope)
        access = self.files.publish(scope, record.leaf)
        self.creates.append((kind, access))
        return access

    def elapsed(self, result):
        ops = self.s.all(28)
        require(len(ops) == (4 if result == "winner" else int(result in ("expired", "stale"))),
                "missing or extra locked/send freshness check")
        for op in ops:
            self.files.take(op)
            self._parent(op, self.exchange if op is ops[-1] and result == "winner" else self.apply_scope)
            now, tick, issued, expires, start, wall = op.data
            require((now, issued, expires, start, wall) ==
                    (self.f.now[self.role - 1], self.f.issued, self.f.expires, self.f.issued_tick, 1),
                    "freshness inputs differ from the fixture")
            fresh = start > 0 and 0 <= tick - start < 300_000_000_000 and issued <= now < expires
            require(op.result == int(fresh) and fresh == (result != "expired"), "freshness result")
        ordered(*ops)
        require(all(a.data[1] <= b.data[1] for a, b in zip(ops, ops[1:])),
                "freshness monotonic tick moved backwards")
        return ops

    def enter(self, missing_grant=False, *, verb=3):
        admission = self._parent(self.one(22, (verb, 18)), None)
        bind = self._parent(self.one(23, (18, 18, 1, 1)), admission)
        require(admission.begin.ticket < bind.begin.ticket and bind.end.ticket < admission.end.ticket,
                "account bind outside init_operation")
        if self.native:
            key = self.files.read_key()
            if verb == 3:
                ordered(key.scope, self.pred(1), admission)
        if missing_grant:
            if self.native:
                require(self.f.grant_absent is True, "missing grant lacks independent account evidence")
            else:
                grant = self.pred(31, 0)
                require(bind.begin.ticket < grant.begin.ticket < bind.end.ticket,
                        "missing grant is not independently established")
            require(admission.result == DENIED and bind.result == 10, "wrong current-grant refusal")
            return admission
        require(bind.result == 0 and admission.result == COMPLETE, "account bind or admission failed")
        if not self.native:
            self.pred(31, optional=True)
        if verb == 4:
            return admission
        plan = self.native.site(None, 39, result=COMPLETE) if self.native else self.pred(30)
        clock = self._parent(only(self.s.all(24), "approval clock missing or duplicated"), None)
        if self.native:
            shape = self.pred(28, scope=clock)
            raw_clock = only(self.native.children(clock, 3), "approval clock payload scope")
            ordered(raw_clock, shape)
        read_clock = self.files.read(clock, self.f.clock)
        require(clock.data == (self.f.issued, self.f.expires), "approval clock differs from the fixture")
        ordered(admission, plan, clock)
        self._identity(read_clock, self.f.initial, self.f.clock)
        if self.native:
            require(self.f.initial[self.f.clock].fingerprint ==
                    fingerprint(b"".join(value.to_bytes(8, "little", signed=True) for value in clock.data)),
                    "approval clock bytes differ from the independent inventory")
            self.apply_scope = self.native.site(None, 40)
            ordered(clock, self.apply_scope)
        return clock

    def _identity(self, access, inventory, leaf, *, short=False):
        entry = inventory.get(leaf)
        require(entry is not None and access.stat is not None, "file identity lacks independent inventory")
        actual, expected = access.stat.data, entry.metadata.scalars()
        if short:
            require(actual[:2] == expected[:2] and actual[3:5] == expected[3:5]
                    and actual[2] == 0o100600 and not entry.metadata.extended_acl,
                    "short publication on a different or unsafe inode")
        else:
            require(actual == expected, "pinned inode or metadata mismatch")

    def _preview(self, initial, wrong_confirmation):
        scope = self.apply_scope
        preview = self.read(PREVIEW, scope)
        require(preview.state == "verified", "preview unreadable")
        self._identity(preview, self.f.initial, self.f.records[PREVIEW].leaf)
        preview_input = self.f.records[PREVIEW].commitments[2]
        require((self.f.confirmation[self.role - 1] != preview_input) == wrong_confirmation,
                "confirmation operand does not match scenario")
        confirmation = self.pred(5, int(not wrong_confirmation), scope=scope)
        checks = self.checks(3, 4, scope=scope)
        launch, plan = self.checks(1, 2, scope=scope)
        expected = self.f.records[PREVIEW].commitments
        operand = self.f.confirmation[self.role - 1]
        if self.native:
            coordinates = self.native.site(scope, 38, (self.f.issued, self.f.expires))
            host, intent, confirm, digest, launched = self.native.commitments(
                scope, ((14, self.native.fixed_commitment(14, ZERO)), (2, expected[0]),
                        (4, operand), (3, expected[1]), (9, expected[7])))
            self.apply_host = host
            self.apply_ready = self.files.ready(self.files.one(scope, 43))
            ordered(initial, host, self.apply_ready, launch, plan, coordinates, intent, confirm, digest,
                    launched, preview.scope, *checks, confirmation)
        else:
            self._compared(plan, (2, expected[0]), (3, expected[1]))
            self._compared(confirmation, (4, operand))
            ordered(initial, launch, plan, preview.scope, *checks, confirmation)
        if wrong_confirmation:
            return confirmation
        issued, expires = self.checks(6, 7, scope=scope)
        ordered(confirmation, issued, expires)
        return expires

    def apply(self):
        clock = self.enter()
        expected_confirmation = self.f.records[PREVIEW].commitments[2]
        wrong = self.f.confirmation[self.role - 1] != expected_confirmation
        previous = self._preview(clock, wrong)
        if wrong:
            return Row("wrong-confirmation", D, 0)
        consumed = self.read(CONSUMED, self.apply_scope)
        ordered(previous, consumed.scope)
        if consumed.state == "missing":
            return self._unused(consumed)
        if consumed.state == "verified":
            return self._reopen(consumed)
        require(consumed.state == "short", "unreadable first Consumed")
        self.decisive = consumed
        return Row("short-consumed", U, 0)

    def _unused(self, consumed):
        lock = self.lock(1)
        ordered(consumed.scope, lock.scope)
        if lock.state == "busy":
            self.decisive = lock
            return Row("busy", U, 0)
        if lock.state != "held":
            failed = lock.flock if lock.flock is not None else lock.opened
            initial = f", exclusive create errno {lock.lock_opens[0].errno}" if len(lock.lock_opens) == 2 else ""
            raise AuditError(f"role {self.role} submission {lock.state} (errno {failed.errno}{initial})")
        ready = self.pred(26, scope=self.apply_scope)
        if not self.s.all(2):
            fresh, = self.elapsed("expired")
            ordered(lock.scope, ready, fresh, lock.close)
            return Row("unused-expiry", D, 0)
        result = self.create(CONSUMED)
        if result.state == "exists":
            fresh, = self.elapsed("stale")
            ordered(lock.scope, ready, fresh, self.cut(0), result.scope, lock.close)
            self.decisive = result
            return Row("stale-missing", U, 0)
        require(result.state == "durable", "winner Consumed is not durable")
        self.exchange = self._parent(self.one(32, (1,)), self.apply_scope)
        first, phase, wire, send = self.elapsed("winner")
        action_lock = self.lock(2)
        action, claim, receipt = (self.create(kind) for kind in (ACTION, CLAIM, RECEIPT))
        require(action_lock.state == "held"
                and all(access.state == "durable" for access in (action, claim, receipt)),
                "winner lacks durable action, claim or receipt")
        exchange = self.exchange
        dial, write = self.one(34), self.one(35)
        if self.native:
            require(all(op.begin.scope in (0, exchange.begin.op) for op in (dial, write)),
                    "transport callback in unrelated scope")
        require(exchange.result == 0 and exchange.data == (1, 200)
                and exchange.begin.ticket < dial.begin.ticket < write.begin.ticket < exchange.end.ticket
                and exchange.begin.ticket < send.begin.ticket <= send.end.ticket < write.begin.ticket,
                "exchange, callback or first-send freshness evidence")
        matched = self.pred(25, ordinal=1, scope=self.apply_scope)
        first_write = self.pred(27, ordinal=1, scope=exchange)
        if self.native:
            lease = self.native.site(self.apply_scope, 45, (1,))
            digest, exact = self.checks(34, 35, ordinal=1, scope=self.apply_scope)
            ordered(phase, lease, digest, exact, wire)
            self.wire_equals_recipe = exact
        else:
            self._compared(matched, (8, self.f.records[RECEIPT].commitments[6]))
            self._compared(first_write, (7, self.f.records[CLAIM].commitments[5]))
        ordered(lock.scope, ready, first, self.cut(0), result.scope, self.cut(1),
                action_lock.scope, action.scope, action_lock.close, self.cut(2), phase, wire,
                claim.scope, self.anchor(0, CLAIM, 1), self.cut(3, 1), self.cut(4, 1),
                exchange, self.cut(5, 1), matched, self.cut(6, 1),
                self.anchor(2, RECEIPT, 1), receipt.scope, self.cut(7, 1), lock.close)
        ordered(send, first_write, self.pred(32, ordinal=0 if self.native else 1, scope=exchange), write)
        return Row("winner", C, 1, selected=True)

    def cut(self, point, ordinal=0):
        cut = self._parent(self.one(31, (point, ordinal)), self.apply_scope)
        require(cut.result == 1, "interrupting cut is not a clean hold")
        return cut

    def anchor(self, point, kind, ordinal=0):
        anchor = self._parent(self.one(29, (point, kind, ordinal)),
                              self.reopen_scope if point == 1 else self.apply_scope)
        require(anchor.result == 1, "failed journal anchor")
        if self.native:
            self.native.commitments(anchor, ((4, self.f.records[kind].commitments[2]),))
        return anchor

    def _reopen(self, consumed):
        checks = self.checks(8, 9, 10, scope=self.apply_scope)
        if self.native:
            self.status_scope = self.native.site(self.apply_scope, 41)
            ordered(checks[-1], self.status_scope)
        previous = self._status_preview()
        ordered(consumed.scope, *checks, self.reads[-1][1].scope)
        repeated = self.read(CONSUMED, self.reopen_scope)
        ordered(previous, repeated.scope)
        require(repeated.state == "verified", "verified Consumed regressed")
        return self._recover(repeated)

    def _status_preview(self):
        preview = self.read(PREVIEW, self.status_scope)
        require(preview.state == "verified", "status preview unreadable")
        self._identity(preview, self.f.initial, self.f.records[PREVIEW].leaf)
        checks = self.checks(11, 12, scope=self.status_scope)
        ordered(preview.scope, *checks)
        if self.native:
            self.reopen_scope = self.native.site(self.status_scope, 42)
            ordered(checks[-1], self.reopen_scope)
            tag, = self.native.commitments(self.reopen_scope, ((4, self.native.preview[2]),))
            return tag
        return checks[-1]

    def status(self, *, reapply=False):
        if reapply:
            row = self.apply()
            require(row.cause == "verified-receipt", "settled reapply lacks a matching durable receipt")
            return row
        admission = self.enter(verb=4)
        if self.native:
            self.status_scope = self.native.site(None, 41)
            ordered(admission, self.status_scope)
        previous = self._status_preview()
        consumed = self.read(CONSUMED, self.reopen_scope)
        ordered(admission, self.reads[0][1].scope)
        ordered(previous, consumed.scope)
        if consumed.state == "missing":
            action = self.read(ACTION, self.reopen_scope)
            ordered(consumed.scope, action.scope)
            require(action.state == "missing", "unused status is not isolated")
            return Row("status-before-consume", UNSENT, 0)
        require(consumed.state == "verified", "unreadable Consumed at separate status")
        row = self._recover(consumed)
        return Row("status-" + row.cause, row.header, row.phase)

    def _recover(self, consumed):
        scope = self.reopen_scope
        action = self.read(ACTION, scope)
        ordered(consumed.scope, *self.checks(13, 14, scope=scope), self.anchor(1, CONSUMED), action.scope)
        self.decisive = action
        if action.state in ("missing", "short"):
            return Row(action.state + "-action", U, 0)
        require(action.state == "verified", "unreadable Action")
        claim = self.read(CLAIM, scope)
        checks = self.checks(15, 16, 17, 18, scope=scope)
        if self.native:
            ordered(action.scope, *checks, self.native.live(scope), claim.scope)
        else:
            live = tuple(op for op in self.s.all(27) if op.args == (1,)
                         and action.scope.end.ticket < op.begin.ticket < claim.scope.begin.ticket)
            phase_live = self.files.take(only(live, "phase lacks its live check"))
            require(phase_live.result == 1, "phase advanced without live check")
            ordered(action.scope, *checks, phase_live, claim.scope)
        self.decisive = claim
        if claim.state in ("missing", "short"):
            return Row(claim.state + "-claim", U, 1)
        require(claim.state == "verified", "unreadable Claim")
        receipt = self.read(RECEIPT, scope)
        ordered(claim.scope, *self.checks(19, 20, 21, 22, 23, ordinal=int(bool(self.native)), scope=scope),
                receipt.scope)
        self.decisive = receipt
        if receipt.state == "short":
            return Row("short-receipt", U, 1)
        if receipt.state == "verified":
            ordered(receipt.scope, self.pred(24, ordinal=1, scope=scope))
            return Row("verified-receipt", C, 1)
        require(receipt.state == "missing", "unreadable Receipt")
        resolution = self.read(RESOLUTION, scope)
        ordered(receipt.scope, resolution.scope)
        require(resolution.state == "missing", "unexpected Resolution")
        return Row("outstanding", U, 1)

    def finish(self, row):
        """Cross-check outputs of decision sites only after computing the row."""
        category = {C: COMPLETE, D: DENIED, U: UNKNOWN, UNSENT: 2}[row.header]
        show = project = None
        if row.frame:
            show = self._parent(self.one(33, (row.phase, int(row.header == C), 0, int(row.header == C))),
                                self.status_scope or self.apply_scope)
            require(show.result == category, "Show differs from causal prediction")
            for op in (*self.s.all(1), *self.s.all(2), *self.s.all(18)):
                # Unrelated outer resource cleanup may follow Show.
                if op.code != 18 or any(op is access.close for access in self.locks):
                    ordered(op, show)
        if self.native:
            if self.apply_scope is not None:
                project = self.pred(29, int(row.selected))
                ordered(self.apply_scope, project)
            self._native_authorization(row, show, project)
            self.files.driver_output(required=row.frame, expected_size=len(_terminal_payload(row)),
                                     separate_lf=False)
        else:
            if not row.cause.startswith("status-"):
                project = self.pred(29, int(row.selected), optional=not row.frame)
            if project is not None and row.frame:
                ordered(show, project)
            self._legacy_authorization(row, show, project)
            for op in self.s.all(6):
                if op.begin.op not in self.files.used:
                    self.files.take(op)
                    self.files.directory(op)
            shape = self.pred(28, optional=True)
            if shape:
                clock = only(self.s.all(24), "clock-shape check without a clock read")
                require(clock.begin.ticket < shape.begin.ticket < clock.end.ticket, "clock-shape check misplaced")
        require(self.files.used == {op.begin.op for op in self.s.operations},
                "unexpected operation, duplicate check or unfinished branch")

    def _native_authorization(self, row, show, project):
        native = self.native
        if row.cause == "missing-grant":
            return

        def sequence(scope, *expected, repeat=None):
            checks = native.children(scope, 25)
            if repeat is not None:
                later = len(checks) - len(expected)
                require(later >= 1, "later request write lacks authorization")
                expected += (repeat,) * later
            require(tuple(op.args for op in checks) == expected, "scoped authorization sequence")
            for check in checks:
                self.files.take(check)
                require(check.result == 1, "shared authorization failure")
                operands = native.authorization_operands(check)
                live = native.live(check)
                callback = native.site(check, 26, check.args, result=1)
                ordered(*operands, live, callback)
                self._native_x_auth(callback)
            return checks

        if self.status_scope is not None:
            first, last = sequence(self.status_scope, _AUTH_STATUS, _AUTH_STATUS)
            preview = self.reads[2 if self.apply_scope is not None else 0][1].scope
            ordered(first, preview, self.reopen_scope, last, show)
        if self.apply_scope is None:
            return
        if not row.selected:
            first, = sequence(self.apply_scope, _AUTH_APPLY)
            ordered(self.apply_host, first, self.apply_ready)
            return

        first, second, phase_auth, wire_auth, matched, publish, returned = sequence(
            self.apply_scope, _AUTH_APPLY, _AUTH_APPLY, _AUTH_PHASE, _AUTH_WIRE, _AUTH_WIRE,
            _AUTH_PUBLISH, _AUTH_PUBLISH)
        ordered(self.apply_host, first, self.apply_ready)
        cuts = {op.args: op for op in self.s.all(31)}
        probes = {op.args: op for op in self.s.all(30)}
        _, phase, wire, send = self.s.all(28)
        resource_live = native.live(self.apply_scope)
        ordered(cuts[(1, 0)], second, resource_live, self.locks[1].scope, cuts[(2, 0)],
                phase_auth, phase, self.wire_equals_recipe, wire_auth, wire)
        ordered(cuts[(5, 1)], matched, probes[(25, 1)], publish, cuts[(6, 1)])
        ordered(cuts[(7, 1)], returned, self.locks[0].close, show)

        # perform, the hop loop and dial each authorize before connecting.
        # The first-write gate authorizes before freshness. The HTTP client
        # writes the head and body separately and can retry short writes.
        send_args = (5, 2, 1, 1, 18, 3)
        exchange_auth, start, hop, connecting, first_write, *later_writes = sequence(
            self.exchange, _AUTH_WIRE, send_args, send_args, send_args, send_args, repeat=send_args)
        dial, = self.s.all(34)
        write, = self.s.all(35)
        ordered(exchange_auth, start, hop, connecting, dial, first_write, send)
        ordered(write, *later_writes)
        self.last_write_auth = later_writes[-1]
        projection = native.site(None, 26, _AUTH_PROJECT, result=1)
        ordered(project, projection)
        self._native_x_auth(projection)

    def _native_x_auth(self, check):
        operands = self.native.authorization_operands(check)
        current = self.native.site(check, 36, (1,))
        ordered(*operands, current)

    def _legacy_authorization(self, row, show, project):
        shared = self.s.all(25)
        x_checks = self.s.all(26)
        if row.cause == "missing-grant":
            require(not shared and not x_checks and not self.s.all(27) and not self.s.all(36),
                    "protected operation after admission refusal")
            return
        for op in (*shared, *x_checks):
            self.files.take(op)
            require(op.result == 1, "authorization failure")
        # Each shared check must enclose exactly its own successful X check
        # and liveness. The callback also binds current account generation.
        covered = set()
        for op in shared:
            inner = self.files.nested(op, 26)
            x_auth = only(inner, "shared authorization lacks its exact X check")
            require(x_auth.args == op.args and x_auth.begin.op not in covered,
                    "authorization argument mismatch or reused callback")
            covered.add(x_auth.begin.op)
            self._live_and_account(op, x_auth)
        direct = tuple(op for op in x_checks if op.begin.op not in covered)
        if row.selected:
            x_auth = only(direct, "winner projection authorization")
            require(x_auth.args == _AUTH_PROJECT, "wrong projection authorization")
            ordered(show, project, x_auth)
            self._live_and_account(None, x_auth)
        else:
            require(not direct, "unexpected direct authorization")
        if row.cause == "winner":
            exchange = only(self.s.all(32), "winner exchange missing")
            outer = tuple(op.args for op in shared if op.end.ticket < exchange.begin.ticket or
                          op.begin.ticket > exchange.end.ticket)
            require(outer == (_AUTH_APPLY, _AUTH_APPLY, _AUTH_PHASE, _AUTH_WIRE,
                              _AUTH_WIRE, _AUTH_PUBLISH, _AUTH_PUBLISH), "winner authorization sequence")
            inside = tuple(op for op in shared if exchange.begin.ticket < op.begin.ticket
                           and op.end.ticket < exchange.end.ticket)
            by_ticket = {op.args: op for op in self.s.all(31)}
            first, second, phase, materialized, matched, publish, returned = (
                op for op in shared if op not in inside
            )
            live = tuple(op for op in self.s.all(27) if op.args == (1,)
                         and second.end.ticket < op.begin.ticket < self.locks[1].scope.begin.ticket)
            action_live = self.files.take(only(live, "action claim lacks its live check"))
            require(action_live.result == 1, "action claim advanced without live check")
            ordered(first, self.reads[0][1].scope, self.creates[0][1].scope,
                    by_ticket[(1, 0)], second, action_live, self.locks[1].scope, by_ticket[(2, 0)],
                    phase, self.s.all(28)[1], materialized, self.s.all(28)[2],
                    exchange, by_ticket[(5, 1)], matched)
            ordered(matched, only(tuple(op for op in self.s.all(30) if op.args == (25, 1)), "match site"),
                    publish, by_ticket[(6, 1)], self.creates[-1][1].scope,
                    by_ticket[(7, 1)], returned, self.locks[0].close, show)
            require(inside and inside[0].args == _AUTH_WIRE
                    and all(op.args == (5, 2, 1, 1, 18, 3) for op in inside[1:])
                    and any(op.end.ticket < self.s.all(28)[-1].begin.ticket for op in inside[1:]),
                    "transport authorization missing or not scoped to the wire")
        elif row.cause.startswith("status-"):
            require(tuple(op.args for op in shared) == (_AUTH_STATUS, _AUTH_STATUS),
                    "standalone status authorization sequence")
            ordered(shared[0], *(access.scope for _, access in self.reads), shared[1], show)
        elif len(self.reads) > 2:
            require(tuple(op.args for op in shared) == (_AUTH_APPLY, _AUTH_STATUS, _AUTH_STATUS),
                    "status authorization sequence")
            ordered(shared[0], self.reads[0][1].scope, self.reads[1][1].scope, shared[1],
                    *(access.scope for _, access in self.reads[2:]), shared[2], show)
        else:
            require(tuple(op.args for op in shared) == (_AUTH_APPLY,), "apply authorization sequence")
            ordered(shared[0], self.reads[0][1].scope)

    def _live_and_account(self, shared, x_auth):
        account = only(self.files.nested(x_auth, 36), "authorization lacks main account revalidation")
        self.files.take(account)
        require(account.args == (1,) and account.result == 0, "main account revalidation failed")
        if shared:
            live = self.files.take(only(self.files.nested(shared, 27, recursive=False),
                                        "shared authorization lacks liveness"))
            callback = self.files.take(only(self.files.nested(live, 27, recursive=False),
                                            "shared liveness lacks its X callback"))
            require(live.args == (1,) and callback.args == (2,)
                    and live.result == callback.result == 1, "failed or unrelated liveness")
            ordered(live, x_auth)


def _record_size(fixture):
    preview = fixture.records.get(PREVIEW)
    entry = fixture.initial.get(preview.leaf) if preview is not None else None
    require(entry is not None and entry.metadata.size in (LEGACY_RECORD_SIZE, NATIVE_RECORD_SIZE),
            "missing or unrecognized independently pinned Preview extent")
    return entry.metadata.size


def _validate_fixture(f, bindings, *, fault=None, snapshot=False, preexisting_submission=False):
    require(len(f.directory_fd) == len(f.now) == len(f.confirmation) == len(bindings)
            and all(type(fd) is int and fd >= 3 for fd in f.directory_fd)
            and f.uid >= 0 and f.issued > 0 and f.expires - f.issued == 300
            and f.issued_tick > 0 and type(f.grant_absent) is bool
            and (not f.grant_absent or fault == "missing-grant"), "invalid independent fixture coordinates")
    expected_kinds = {PREVIEW} if fault else set(_RECORDS)
    require(set(f.records) == expected_kinds, "independent journal record set")
    records = f.records
    require(all(len(record.commitments) == 11 and all(type(value) is bytes and len(value) == 32
                and value != ZERO for value in record.commitments) for record in records.values()),
            "independent record commitment shape")
    leaves = {record.leaf for record in records.values()}
    require(len(leaves) == len(records) and len(leaves | {f.clock, f.resource, f.submission, f.resolution})
            == len(records) + 4, "ambiguous fixture leaves")
    for inventory in (f.initial, f.final):
        require(all(type(leaf) is bytes and len(leaf) == 32 and leaf != ZERO and
                    type(entry.fingerprint) is bytes and len(entry.fingerprint) == 32
                    for leaf, entry in inventory.items()), "inventory commitment shape")
    size = _record_size(f)
    require(all((snapshot and record.leaf not in f.final) or
                (record.leaf in f.final and f.final[record.leaf].fingerprint == record.fingerprint)
                for record in records.values()), "authenticated record differs from inventoried bytes")
    nonce = bindings[0].nonce
    preview = records[PREVIEW].commitments
    require(all(now == f.now[0] for now in f.now)
            and all(type(value) is bytes and len(value) == 32 and value not in
                    (ZERO, commitment(nonce, 4, ZERO)) for value in f.confirmation),
            "different wall clocks or invalid confirmation operands")
    zero_launch = commitment(nonce, 9, ZERO)
    zero_previous = commitment(nonce, 12, bytes(16))
    require(all(record.commitments[7] == zero_launch and record.commitments[10] == zero_previous
                and all(record.commitments[i] == preview[i] for i in (0, 1, 4, 8, 9))
                for record in records.values()), "non-standalone or unrelated journal chain")
    if size == NATIVE_RECORD_SIZE:
        zero_wire = commitment(nonce, 7, ZERO)
        zero_evidence = commitment(nonce, 8, ZERO)
        require(all(record.commitments[5] == zero_wire for kind, record in records.items() if kind < CLAIM)
                and all(record.commitments[6] == zero_evidence for kind, record in records.items()
                        if kind != RECEIPT), "unexpected standalone wire or evidence")
    if fault:
        require(f.initial == f.final and f.fault_consumed != ZERO
                and f.fault_consumed not in leaves | {f.clock, f.resource, f.submission, f.resolution}
                and f.confirmation == (preview[2],), "fault changed the pinned inventory or misbound its operands")
        damaged = fault in ("truncated-consumed", "bad-consumed-mac")
        require((f.fault_consumed in f.initial) == damaged and f.resolution not in f.initial,
                "fault inventory has the wrong Consumed or Resolution leaf")
        if fault == "unused-expiry":
            require(f.now == (f.issued + 301,), "unused-expiry fixture clock is not +301")
        return
    for child, parent in ((CONSUMED, PREVIEW), (ACTION, CONSUMED), (CLAIM, CONSUMED), (RECEIPT, CLAIM)):
        require(records[child].parent_as_tag == records[parent].commitments[2], "broken authenticated parent chain")
    claim, receipt = (records[k].commitments for k in (CLAIM, RECEIPT))
    require(claim[5] == receipt[5] != commitment(nonce, 7, ZERO)
            and receipt[6] != commitment(nonce, 8, ZERO), "wire or matched evidence absent")
    new = {records[kind].leaf for kind in _RECORDS[1:]}
    if snapshot:
        require(f.initial == f.final and f.resolution not in f.initial
                and records[PREVIEW].leaf in f.initial, "unexpected held snapshot")
    else:
        # The integrated journey may already hold the persistent resource
        # lock inode from a prior submission. It must remain byte-identical.
        forbidden = new | {f.resolution}
        if not preexisting_submission:
            forbidden.add(f.submission)
        if size == LEGACY_RECORD_SIZE:
            forbidden.add(f.resource)
        require((f.submission in f.initial) == preexisting_submission
                and not set(f.initial) & forbidden and preview[2] in f.confirmation
                and {records[PREVIEW].leaf, f.clock} <= f.initial.keys()
                and set(f.final) == set(f.initial) | new | {f.submission, f.resource}
                and all(f.final[leaf] == entry for leaf, entry in f.initial.items()),
                "unexpected effect, replacement or changed prior evidence")
    device = bindings[0].device
    inspected = (leaves | {f.clock, f.submission, f.resource}) & f.final.keys()
    for leaf in inspected:
        entry = f.final[leaf]
        extent = 16 if leaf == f.clock else size if leaf in leaves else 0
        require(entry.metadata.scalars() == (device, entry.metadata.inode, 0o100600, f.uid, 1, extent)
                and entry.metadata.inode > 0 and not entry.metadata.extended_acl, "unsafe terminal inode or extent")
        if extent == 0:
            require(entry.fingerprint == fingerprint(b""), "persistent lock is not empty")
    observed = [f.final[leaf].metadata.inode for leaf in inspected]
    require(len(observed) == len(set(observed)), "distinct leaves share an inode")


def _tickets(fixture, streams, independent):
    values = [slot.ticket for stream in streams for slot in stream.slots]
    values += [*independent, *fixture.barrier_tickets]
    require(all(type(value) is int and value > 0 for value in values) and
            len(values) == len(set(values)) == fixture.ticket_count and
            max(values, default=0) == fixture.ticket_count, "duplicate, missing or foreign shared ticket")
    return _Causal(values)


def _empty_peer(peer):
    require(not peer.accepts and not peer.requests and peer.pending == peer.unexpected == 0,
            "traffic or unfulfilled script on zero-send path")


def _unique_request(peer, winner, graph):
    request = only(peer.requests, "missing, duplicate or partial provider request")
    accepted = only(peer.accepts, "missing or extra accepted connection")
    connection, accept = accepted
    require(0 < peer.port <= 65535 and connection > 0 and connection == request.connection
            and peer.pending == peer.unexpected == 0 and request.authorization_matches is True
            and (request.method, request.authority, request.target, request.content_type, request.status) ==
            ("POST", "api.x.com", "/2/tweets", "application/json", 200)
            and request.body == b'{"text":"Hi"}'
            and request.response == b'{"data": {"id": "81", "text": "Hi"}}'
            and winner.f.records[RECEIPT].commitments[6] ==
            commitment(winner.s.binding.nonce, 8, fingerprint(request.response)),
            "provider endpoint, authorized wire or prescribed response mismatch")
    dial, = winner.s.all(34)
    write, = winner.s.all(35)
    exchange, = winner.s.all(32)
    require(dial.args == (peer.port,) and (dial.result, write.result) == (0, 0),
            "wrong dial endpoint or callback value")
    for a, b in ((dial.end.ticket, accept), (accept, request.head_ticket),
                 (accept, write.begin.ticket),
                 (write.end.ticket, request.head_ticket), (request.head_ticket, request.reply_ticket),
                 (request.reply_ticket, exchange.end.ticket)):
        graph.edge(a, b)
    if winner.native:
        graph.edge(winner.last_write_auth.end.ticket, request.head_ticket)
    return request


def _check_read(graph, actor, kind, read, writer_create):
    leaf = actor.f.resolution if kind == RESOLUTION else actor.f.records[kind].leaf
    if kind == PREVIEW:
        require(read.state == "verified", "preview lost during race")
        return
    if kind == RESOLUTION:
        require(read.state == "missing", "unexpected resolution during race")
        return
    create = writer_create[kind]
    publication = graph.inside(create.opened, "exclusive creation")
    opening = graph.inside(read.opened, "reader open")
    if read.state == "missing":
        graph.edge(opening, publication)
        return
    graph.edge(publication, opening)
    short = read.state == "short"
    require(short or read.state == "verified", "unexplained read failure")
    actor._identity(read, actor.f.final, leaf, short=short)
    measurement = graph.inside(read.stat, "reader fstat")
    length = read.stat.data[5]
    for write in create.io:
        if write.result <= 0:  # an actual EINTR transferred no bytes
            continue
        offset = write.args[2]
        end = offset + write.result
        if length >= end:
            graph.edge(graph.inside(write, "write complete"), measurement)
        elif length <= offset:
            graph.edge(measurement, graph.inside(write, "write progressed"))
        else:
            graph.edge(write.begin.ticket, measurement)
            graph.edge(measurement, write.end.ticket)


def _pair_edges(graph, winner, observer, row, request):
    creates = dict(winner.creates)
    for actor in (winner, observer):
        for kind, read in actor.reads:
            _check_read(graph, actor, kind, read, creates)
        for lock in actor.locks:
            leaf = actor.f.submission if lock.scope.args == (1,) else actor.f.resource
            actor._identity(lock, actor.f.final, leaf)
    for kind, access in creates.items():
        winner._identity(access, winner.f.final, winner.f.records[kind].leaf)
    decisive = observer.decisive
    if row.cause in ("busy", "stale-missing"):
        held = winner.locks[0]
        contender = observer.locks[0]
        acquire = graph.inside(held.flock, "winner acquires submission")
        release = graph.inside(held.close, "winner releases submission")
        attempted = graph.inside(contender.flock, "contender flock result")
        if row.cause == "busy":
            graph.edge(acquire, attempted)
            graph.edge(attempted, release)
        else:
            graph.edge(release, attempted)
            graph.edge(graph.inside(creates[CONSUMED].opened, "exclusive creation"),
                       graph.inside(decisive.opened, "EEXIST lookup"))
    graph.check()
    if row.cause == "outstanding":
        # Receipt Missing is the decisive observation. Require the peer's
        # entire request before its begin and no reply through the miss.
        issued = (request.head_ticket < decisive.opened.begin.ticket
                  and decisive.opened.end.ticket < request.reply_ticket)
        if issued:
            return Row(row.cause, row.header, row.phase, issued_overlap=True)
    return row


def _submission_creation(graph, actors, preexisting):
    attempts = [(actor.role, lock.lock_opens[0]) for actor in actors for lock in actor.locks
                if lock.scope.args == (1,)]
    creators = [(role, attempt) for role, attempt in attempts if attempt.result >= 0]
    if preexisting:
        require(not creators, "exclusive creation of a pinned preexisting submission lock")
        return None
    role, creation = only(creators, "absent submission lock needs exactly one exclusive creation")
    created = graph.inside(creation, "exclusive submission creation")
    for _, attempt in attempts:
        if attempt is not creation:
            graph.edge(created, graph.inside(attempt, "submission EEXIST lookup"))
    return role


def audit_pair(*, event_files, bindings, fixture, peer, preexisting_submission=False):
    """Classify the unique winner and observer before either stdout is read."""
    require(len(event_files) == len(bindings) == 2
            and tuple(binding.role for binding in bindings) == (1, 2), "submission order")
    a, b = bindings
    require((a.nonce, a.binary_sha256, a.device, a.inode, a.lock_grammar) ==
            (b.nonce, b.binary_sha256, b.device, b.inode, b.lock_grammar)
            and a.invocation != b.invocation, "pair bindings")
    require(type(preexisting_submission) is bool and (not preexisting_submission or a.lock_grammar == 2),
            "preexisting submission control requires exclusive grammar")
    streams = tuple(decode_events(raw, binding) for raw, binding in zip(event_files, bindings))
    _validate_fixture(fixture, bindings, preexisting_submission=preexisting_submission)
    actors = tuple(_Process(stream, fixture) for stream in streams)
    rows = tuple(actor.apply() for actor in actors)
    require(all(row.cause != "unused-expiry" for row in rows), "expiry belongs to its separate control")
    for actor, row in zip(actors, rows):
        actor.finish(row)
    winner_index = only(tuple(i for i, row in enumerate(rows) if row.selected), "no unique winner")
    observer_index = 1 - winner_index
    winner, observer = actors[winner_index], actors[observer_index]
    require(not observer.s.all(32) and not observer.s.all(34) and not observer.s.all(35),
            "second sender")
    request = only(peer.requests, "missing or duplicate request")
    _, accept = only(peer.accepts, "missing or extra connection")
    graph = _tickets(fixture, streams, (accept, request.head_ticket, request.reply_ticket))
    creator = _submission_creation(graph, actors, preexisting_submission) if a.lock_grammar == 2 else None
    observed = _pair_edges(graph, winner, observer, rows[observer_index], _unique_request(peer, winner, graph))
    return Prediction(tuple(rows[i] if i == winner_index else observed for i in range(2)),
                      winner_index + 1, tuple(sorted(fixture.final.items())), fixture.issued,
                      tuple((min(slot.ticket for slot in stream.slots),
                             max(slot.ticket for slot in stream.slots)) for stream in streams),
                      submission_creator=creator)


def audit_fault(*, event_file, binding, fixture, peer, fault):
    """Audit an isolated policy refusal or actual no-send filesystem failure."""
    stream = decode_events(event_file, binding)
    _validate_fixture(fixture, (binding,), fault=fault)
    require(binding.role == 1, "standalone fault role")
    _empty_peer(peer)
    _tickets(fixture, (stream,), ()).check()
    actor = _Process(stream, fixture)
    if fault == "missing-grant":
        actor.enter(missing_grant=True)
        row = Row(fault, D, 0, frame=False)
    elif fault == "unused-expiry":
        row = actor.apply()
        require(row.cause == fault, "expiry was not the actual refusal")
        if actor.native:
            actor._identity(actor.locks[0], fixture.initial, fixture.submission)
        if binding.lock_grammar == 2:
            require(len(actor.locks[0].lock_opens) == 2, "exclusive creation in preserved expiry inventory")
    else:
        clock = actor.enter()
        previous = actor._preview(clock, False)
        # Fault inventories represent the targeted initial Consumed/lock
        # independently of the record's normal end-state commitments.
        consumed = actor.read(CONSUMED, actor.apply_scope)
        ordered(previous, consumed.scope)
        if fault in ("lock-unsafe-mode", "lock-symlink"):
            require(consumed.state == "missing", "lock fault occurred after consumption")
            lock = actor.lock(1)
            ordered(consumed.scope, lock.scope)
            require(lock.state == fault, "different lock failure")
            if binding.lock_grammar == 2:
                require(len(lock.lock_opens) == 2, "exclusive creation in preserved fault inventory")
            if fault == "lock-unsafe-mode":
                actor._identity(lock, fixture.initial, fixture.submission)
            else:
                entry = fixture.initial.get(fixture.submission)
                require(entry is not None and entry.metadata.mode & 0o170000 == 0o120000,
                        "ELOOP without independently observed symlink")
        elif fault in ("truncated-consumed", "bad-consumed-mac"):
            require(consumed.state == ("short" if fault == "truncated-consumed" else "bad-mac"),
                    "different Consumed failure")
            actor._identity(consumed, fixture.initial, fixture.fault_consumed)
            require(consumed.stat.data[2] == 0o100600 and
                    not fixture.initial[fixture.fault_consumed].metadata.extended_acl,
                    "unsafe fault inode")
        else:
            raise AuditError("unknown fault control")
        row = Row(fault, U, 0)
    actor.finish(row)
    return row


def audit_status(*, event_file, binding, fixture, peer, reapply=False):
    """Audit an isolated status reader on an independently held inventory.

    The expected record commitments can describe absent future records.
    Only records present in the snapshot may have successful reads. Missing
    here requires absence throughout the held snapshot, unlike a racing
    apply, whose Missing is adjudicated against the other actor's intervals.
    Set reapply for the independently invoked +301 identical apply.
    """
    stream = decode_events(event_file, binding)
    require(binding.role == 1, "status fixture binding")
    _validate_fixture(fixture, (binding,), snapshot=True)
    require(type(reapply) is bool and (not reapply or fixture.now == (fixture.issued + 301,)),
            "settled reapply needs the separate +301 clock")
    _empty_peer(peer)
    _tickets(fixture, (stream,), ()).check()
    actor = _Process(stream, fixture)
    row = actor.status(reapply=reapply)
    for kind, access in actor.reads:
        leaf = fixture.resolution if kind == RESOLUTION else fixture.records[kind].leaf
        if access.state == "verified":
            entry = fixture.initial.get(leaf)
            require(entry is not None and entry.fingerprint == fixture.records[kind].fingerprint,
                    "status read disagrees with held authenticated snapshot")
            actor._identity(access, fixture.initial, leaf)
        else:
            require(access.state == "missing" and leaf not in fixture.initial,
                    "unexpected status read or content changed in held snapshot")
    actor.finish(row)
    return row


def _json(raw):
    def unique(pairs):
        data = dict(pairs)
        require(len(data) == len(pairs), "duplicate JSON field")
        return data

    def bad_constant(_):
        raise AuditError("invalid JSON constant")

    require(type(raw) is bytes and 0 < len(raw) <= 32768, "JSON extent")
    try:
        return json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=bad_constant)
    except (UnicodeError, json.JSONDecodeError, RecursionError, ValueError):
        raise AuditError("invalid JSON framing or fields") from None


def _terminal_frame(row):
    return {"category": row.header.split()[1], "phase": row.phase,
            "confirmed": int(row.header == C), "acknowledged": 0, "durable": row.header == C}


def _terminal_payload(row):
    if not row.frame:
        return b""
    payload = json.dumps(_terminal_frame(row), separators=(",", ":")).encode("ascii") + b"\n"
    return payload + b'{"id":"81"}\n' if row.selected else payload


def verify_terminal(*, row, terminal, forbidden=()):
    """Check exact process exit, private bytes, JSON and EOF against a prediction."""
    require(type(terminal.exit_code) is int and terminal.exit_code == 0
            and terminal.stderr == b"" and type(terminal.stdout) is bytes
            and 0 < len(terminal.stdout) <= 32768, "process exit, stderr or output extent")
    raw = terminal.stdout
    prohibited = (b"synthetic-x", b"provider-only-canary", b"synthetic-consumer-secret",
                  b"synthetic-user-secret", b"synthetic-user-token", b"Authorization:")
    require(all(type(value) is bytes and value and value not in raw
                for value in (*prohibited, *forbidden)), "secret or canary in terminal")
    expected = row.header.encode("ascii") + b"\n" + _terminal_payload(row)
    if row.frame:
        lines = raw.split(b"\n")
        require(len(lines) >= 3 and _json(lines[1]) == _terminal_frame(row), "invalid receipt frame")
        if row.selected:
            require(len(lines) >= 4 and _json(lines[2]) == {"id": "81"}, "invalid selection frame")
    require(raw == expected, "terminal bytes differ from predicted frames or EOF")


def verify_pair(*, prediction, terminals, settlement, forbidden=()):
    """Check both raw terminals and zero-traffic, byte-identical +301 settlement."""
    errors = []
    require(len(terminals) == 2 and len(prediction.roles) == 2, "two raw terminals required")
    for name, row, terminal in (
        ("role 1", prediction.roles[0], terminals[0]), ("role 2", prediction.roles[1], terminals[1]),
        ("settlement status", Row("settled", C, 1), settlement.status),
        ("settlement apply", Row("settled", C, 1), settlement.apply),
    ):
        try:
            verify_terminal(row=row, terminal=terminal, forbidden=forbidden)
        except AuditError as error:
            errors.append(f"{name} {error}")
    if (settlement.status_now, settlement.apply_now) != (prediction.issued + 301,) * 2:
        errors.append("settlement clock is not +301")
    final = dict(prediction.inventory)
    if settlement.inventory_after_status != final or settlement.inventory_after_apply != final:
        errors.append("settlement changed pinned evidence")
    for peer in (settlement.peer_after_status, settlement.peer_after_apply):
        try:
            _empty_peer(peer)
        except AuditError as error:
            errors.append(str(error))
    historical = historical_predicates([t.stdout for t in terminals])
    if not historical["any"] or historical["all"] != all(row.header in (C, D) for row in prediction.roles):
        errors.append("literal historical predicates disagree with causal classification")
    require(not errors, "; ".join(errors))
    return historical


def historical_predicates(stdout):
    """Run the two unchanged historical predicates on ordered raw captures.

    A missing or blank capture is recorded separately and cannot supply a
    passing predicate. This function does not match wire or infer a phase.
    """
    headers = []
    for capture in stdout:
        try:
            lines = capture.decode("utf-8").splitlines() if type(capture) is bytes else []
        except UnicodeError:
            lines = []
        headers.append(lines[0] if lines else None)
    missing = [i for i, header in enumerate(headers) if not header]
    completed = any(header == "0 Complete 1 true" for header in headers)
    permitted = all(header in ("0 Complete 1 true", "2 Denied 0 false") for header in headers)
    return {"any": completed, "all": permitted and len(headers) == 2,
            "offendingIndices": [i for i, header in enumerate(headers)
                                 if header not in ("0 Complete 1 true", "2 Denied 0 false")],
            "missingIndices": missing}


def historical_pair(*, stdout, peer):
    """Report historical predicates and singleton take/write_wire independently.

    Invoke for every captured sample after persisting the causal audit, even
    if it failed. The later checks report whether they would pass on the same
    sample even when the historical journey itself stopped at a header.
    """
    report = historical_predicates(stdout)
    take = (peer.pending == peer.unexpected == 0 and len(peer.requests) == 1)
    request = peer.requests[0] if take else None
    take = bool(take and request.authority == "api.x.com" and request.authorization_matches is True)
    wire = False
    if take:
        try:
            wire = (request.method, request.target, request.content_type) == (
                "POST", "/2/tweets", "application/json"
            ) and _json(request.body) == {"text": "Hi"}
        except AuditError:
            pass
    failed = next((line for line, passed in ((270, report["any"]), (271, report["all"]),
                                           (272, take), (273, wire)) if not passed), None)
    return {**report, "take": take, "write_wire": wire, "firstFailureLine": failed}


def historical_extract(raw, *, name):
    """Validate an exact safe diagnostic extract; it cannot certify the wire."""
    prefix = b"observation 0 Complete 0 true\n" if name == "safe4" else b""
    index = {"safe4": 271, "attach1": 261}.get(name)
    require(index is not None, "unknown historical extract")
    expected = prefix + (
        b"observation 1 Unknown 0 false\n"
        b"observation 0 Complete 1 true\n"
        b"peer serious_outcomes pending 0 unexpected 0 methods ['POST'] paths ['/2/tweets']\n"
        + f"case index {index}\n".encode("ascii")
        + b"diagnostic result AssertionError\n"
    )
    require(raw == expected, "historical diagnostic extract differs")
    headers = [line.removeprefix(b"observation ") for line in raw.splitlines()
               if line.startswith(b"observation ")][-2:]
    historical = historical_predicates(headers)
    require(historical["any"] is True and historical["all"] is False
            and historical["offendingIndices"] == [0], "historical predicate self-check failed")
    return {"historical": historical, "take": "singleton observed", "write_wire": "untested",
            "failureIndex": index, "classification": "insufficient evidence"}


def verify_control(*, prediction, expected_observer, winner, issued_overlap=None):
    """Verify an independently scheduled clean pair without consulting stdout.

    Barrier acknowledgements, physical exit, and exact before/after prefix
    inventory remain fixture-harness inputs. This check cannot infer a
    schedule from identical headers. Call after audit_pair, before output.
    """
    require(winner in (1, 2) and winner == prediction.winner and len(prediction.roles) == 2,
            "control did not assign the expected winner")
    observer = prediction.roles[2 - winner]
    require(observer.cause == expected_observer, "control did not reach the expected causal branch")
    if issued_overlap is not None:
        require(observer.issued_overlap is issued_overlap, "control POST was not held through the decisive read")
    return observer


@dataclass(frozen=True)
class Hold:
    """Peer or callback barrier observations from the same closed fixture."""
    acknowledged: int
    observer_reaped: int
    released: int
    before: dict
    after: dict


def verify_hold(*, prediction, fixture, hold, checkpoint):
    """Audit an observer reaped under an unchanged ordinary winner prefix.

    Use the independently acquired before/after inventory, including unrelated
    leaves. All three barrier tickets must have been booked in the same
    fixture. Distinct short/verified in-write and intentionally late
    observers use audit_pair's causal rows rather than this ordinary hold.
    """
    checkpoints = {
        "Before_Consume": ("busy", ()),
        "After_Consume": ("missing-action", (CONSUMED,)),
        "After_Action_Claim": ("missing-claim", (CONSUMED, ACTION)),
        "After_Phase_Claim@1": ("outstanding", (CONSUMED, ACTION, CLAIM)),
        "Before_Wire@1": ("outstanding", (CONSUMED, ACTION, CLAIM)),
        "Held_POST": ("outstanding", (CONSUMED, ACTION, CLAIM)),
        "After_Receipt@1": ("verified-receipt", (CONSUMED, ACTION, CLAIM, RECEIPT)),
    }
    require(checkpoint in checkpoints, "unknown ordinary hold")
    expected, kinds = checkpoints[checkpoint]
    row = verify_control(prediction=prediction, expected_observer=expected,
                         winner=prediction.winner, issued_overlap=checkpoint == "Held_POST")
    begin, end = prediction.bounds[2 - prediction.winner]
    require({hold.acknowledged, hold.observer_reaped, hold.released} <= set(fixture.barrier_tickets)
            and hold.acknowledged < begin <= end < hold.observer_reaped < hold.released,
            "observer did not execute and reap during the acknowledged hold")
    inventory = dict(fixture.initial)
    leaves = {fixture.records[kind].leaf for kind in kinds} | {fixture.submission}
    if ACTION in kinds:
        leaves.add(fixture.resource)
    inventory.update((leaf, fixture.final[leaf]) for leaf in leaves)
    require(hold.before == hold.after == inventory, "ordinary hold prefix or missing suffix differs")
    return row
