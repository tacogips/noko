"""Expected observations for control actions, independent of the Odin decoder."""
import json
import unicodedata

MANIFEST = "noko/record-manifest"
UTTERANCE = "noko/utterance-match"
TRACKER = "noko/progress-tracker"
TIME = "noko/time-signal"
SCHEDULED = {"scheduledAt": "2026-01-01T00:00:00Z", "timezone": "UTC"}


def envelope(payload, **when):
    return {"payload": payload, "when": {"always": True, **when}}


def partition(available=(), oversized=(), pending=(), missing=()):
    return dict(available=list(available), oversized=list(oversized), pending=list(pending),
                acknowledgedMissing=list(missing), needsRecovery=bool(pending))


def utterance(text, normalized, command, normalized_command, wake=None, matches=(), ids=(), required=False, **more):
    proceeds = wake is not None or not required
    details = {"text": text, "normalized": normalized, "command": command, "normalizedCommand": normalized_command,
               "wake": wake is not None, "wakePhrase": wake, "intent": next(iter(matches), None),
               "intents": list(matches)}
    flags = {"wake": wake is not None, "no_wake": wake is None, "intent": bool(matches),
             "freeform": proceeds and not matches}
    flags.update({"intent_" + name: name in matches for name in ids})
    return envelope({"utterance": details, **more}, **flags)


def tracker(mode, count, maximum=64, state=None, **payload):
    prior = dict(version=1, mode=mode, maximumTurns=maximum, count=count, **(state or {}))
    return envelope(dict(state=prior, count=count, **payload))


def identity(count=0, maximum=64, *, done=False, known=(), excluded=(), eligible=(), tokens=None):
    state = dict(done=done, known=list(known), excluded=list(excluded), eligible=list(eligible),
                 seen=[{"identity": name, "tokens": (tokens or {}).get(name, [])} for name in known])
    return tracker("identity-sweep", count, maximum, state, canContinue=not done and count < maximum,
                   excludedIds=list(excluded))


def counter(count, minimums, eligible, maximum=64):
    return tracker("decreasing-counters", count, maximum,
                   dict(observed=bool(count), eligible=eligible, minimums=minimums),
                   canContinue=eligible and count < maximum)


def robin(count, ids, cursor, item, first, reason, maximum=64):
    return tracker("round-robin", count, maximum, dict(ids=ids, cursor=cursor), item=item,
                   firstTurn=first, reason=reason)


def time_signal(utc, zone, local, interval, announce):
    return envelope(dict(status="ok", addon=TIME, scheduledAt=utc, timezone=zone, intervalMinutes=interval,
                         localTime=local, shouldAnnounce=announce,
                         replyText=f"時報です。{zone} の現在時刻は {local} です。" if announce else ""),
                    should_announce=announce)


BASELINE = [
    (MANIFEST, {"action": "partition", "value": {"entries": [], "availableKeys": []}}, SCHEDULED,
     envelope(partition())),
    (UTTERANCE, {"options": {"text": "hi", "requireWakePhrase": False}}, SCHEDULED,
     utterance("hi", "hi", "hi", "hi")),
    (TRACKER, {"mode": "identity-sweep"}, SCHEDULED, identity()),
    (TIME, {}, SCHEDULED, time_signal("2026-01-01T00:00:00.000Z", "UTC", "2026-01-01 00:00", 5, True)),
]


def entry(key, value=None, version="v1"):
    return dict(key=key, version=version, value=value)


def ack(row):
    return {k: row[k] for k in ("key", "version")}


def body(row, payload):
    return dict(**ack(row), payload=payload)


def manifest_vectors():
    a, b, c, d, e = [entry(k, {"opaque": k}) for k in "abcde"]
    cfg = dict(entries=[c, b, a, d, e], availableKeys=["a"], oversizedKeys=["b"],
               selectedKeys=["a", "b", "c", "d"], unavailableAcknowledgedKeys=["e"], acknowledged=[ack(d), ack(e)])
    want = partition([a], [b], [c], [d, e])
    yield MANIFEST, dict(action="partition", value=cfg), {}, envelope(want)
    for path, status, reason in (("/pending", True, {}), ("/missing", False, dict(reason="input-shape-or-limit", retryProvider=False))):
        expected = dict(want, postprocess=dict(status="ok" if status else "failed", **reason))
        if status:
            expected["processed"] = [c]
        yield (MANIFEST, dict(action="partition", value=cfg, postprocess=[{"pick": path}]), {},
               envelope(expected, postprocessPassed=status, postprocessFailed=not status))
    yield MANIFEST, dict(action="partition", value=cfg, postprocess=[{"unknown": 0}]), {}, "config"
    literal = dict(entries=[entry("a", "{{missing}}")], availableKeys=[])
    yield MANIFEST, dict(action="partition", value="{{input}}", postprocess=[{"pick": "/pending/0/value"}]), literal, envelope(
        dict(partition(pending=literal["entries"]), processed="{{missing}}", postprocess={"status": "ok"}),
        postprocessPassed=True, postprocessFailed=False)
    yield MANIFEST, dict(action="partition", value=dict(cfg, entries=[a, entry("a", version="v2")])), {}, "identity"
    yield MANIFEST, dict(action="partition", value=dict(cfg, oversizedKeys=["a"])), {}, "identity"

    current = [entry("a", "new", "v2"), entry("new")]
    yield MANIFEST, dict(action="merge", value=dict(entries=[b, a, c], current=current, retainKeys=["a", "b"])), {}, envelope(
        {"entries": [*current, b], "retainedKeys": ["b"]})
    yield MANIFEST, dict(action="merge", value=dict(entries=[b], current=current, retainKeys=["a"])), {}, "identity"

    recover = dict(entries=[c, b, a, d, e], requestedKeys=["b", "c", "d"], returnedKeys=["b"], pendingKeys=["d", "c"],
                   availableKeys=["e", "b", "a"], context={"cursor": 5, "list": [1]}, expectedContext={"list": [1], "cursor": 5},
                   attemptedKeys=["b", "d"], deferredKeys=["c"])
    yield MANIFEST, dict(action="recover", value=recover), {}, envelope(
        dict(retainedPending=[c, d], retainedAcknowledged=[], coveredKeys=["a", "b", "e"], pendingKeys=["c", "d"],
             hasProgress=True))
    retained = dict(recover, availableKeys=["e", "b"], unavailableAcknowledgedKeys=["a"], acknowledged=[ack(a)])
    yield MANIFEST, dict(action="recover", value=retained), {}, envelope(
        dict(retainedPending=[c, d], retainedAcknowledged=[a], coveredKeys=["b", "e"], pendingKeys=["c", "d"],
             hasProgress=True))
    for bad in (dict(recover, context={"cursor": 6}), dict(recover, pendingKeys=["b", "c", "d"]),
                dict(recover, availableKeys=["b", "e"]), dict(retained, acknowledged=[dict(ack(a), version="stale")]),
                {key: val for key, val in recover.items() if key != "attemptedKeys"}):
        yield MANIFEST, dict(action="recover", value=bad), {}, "identity"

    first, second, third = '"é\\\n', "012345", False
    size = len(json.dumps([first, third], separators=(",", ":"), ensure_ascii=False).encode())
    admit = dict(entries=[a, b, c, d, e], available=[body(a, first), body(b, second), body(c, third)],
                 acknowledged=[ack(e)], examinedKeys=["a", "b", "c", "d"], maximumBytes=size)
    def admission(rows, records, deferred, oversized=(), unavailable=("d",)):
        return envelope(dict(admitted=rows, records=records, deferred=deferred, handled=[e],
                             unavailableKeys=list(unavailable), oversizedKeys=list(oversized)))
    yield MANIFEST, dict(action="admit", value=admit), {}, admission([a, c], [first, third], [b, d])
    yield MANIFEST, dict(action="admit", value=dict(admit, maximumBytes=size - 1)), {}, admission([a], [first], [b, c, d])
    yield MANIFEST, dict(action="admit", value=dict(admit, maximumBytes=7)), {}, admission([c], [third], [a, b, d], ["a", "b"])
    yield MANIFEST, dict(action="admit", value=dict(admit, priority=[entry("b", "stale")])), {}, admission([a, c], [first, third], [b, d])
    yield MANIFEST, dict(action="admit", value=dict(admit, priority=[b])), {}, admission([b, c], [second, third], [a, d])
    for cases in ([body(a, 1), body(a, 2)], [body(entry("a", version="different"), first)], [body(entry("z"), "x")]):
        yield MANIFEST, dict(action="admit", value=dict(admit, available=cases)), {}, "identity"


def utterance_vectors():
    text = "ＨＥＹ リエラ、 エアコンを消して！"
    phrases = ["hey", "Ｈｅｙ りえら", "heyリエラ"]
    intents = [{"id": "first", "patterns": ["エアコン(を)?(消|け)して"]},
               {"id": "second", "patterns": ["消して"]}, {"id": "other", "patterns": ["電気"]}]
    cfg = dict(text=text, wakePhrases=phrases, intents=intents)
    yield UTTERANCE, {"options": cfg, "context": None}, {}, utterance(
        text, "heyりえらえあこんを消して", "エアコンを消して", "えあこんを消して", phrases[1],
        ["first", "second"], ["first", "second", "other"], context=None)
    text = "Turn on on!"
    patterns = [{"id": "behind", "patterns": ["(?<=TURN)ON"]},
                {"id": "backref", "patterns": [r"^turn(on)\1$"]},
                {"id": "before", "patterns": [r"^turn(?=on)[a-z]{4}$"]},
                {"id": "different", "patterns": [r"^turn(off)\1$"]}]
    yield UTTERANCE, {"options": {"text": text, "requireWakePhrase": False, "intents": patterns}}, {}, utterance(
        text, "turnonon", "Turn on on", "turnonon", matches=["behind", "backref", "before"],
        ids=["behind", "backref", "before", "different"])
    for pattern, reason in (("[", "config"), ("x{10000000}", "limit"), (r"(?<=x*)y", "config"), ("a" * 257, "limit")):
        for text in ("wake command", "unaddressed"):
            yield UTTERANCE, {"options": {"text": text, "wakePhrases": ["wake"],
                                        "intents": [{"id": "i", "patterns": ["command", pattern]}]}}, {}, reason

    for text, prefix, normal, command, tail in (
            ("👩\u200d💻: go", "👩", "👩💻go", "go", "💻go"),
            ("\u1100\u1161\u11a8， 이어", "각", "각이어", "이어", "이어"),
            ("\u200bHe\u200by\x01, Keep", "hey", "heykeep", "\x01, Keep", "keep"),
            ("Ｉ ＳＡＹ", "is", "isay", "ＡＹ", "ay"),
            ("㍿, Go", "株", "株式会社go", "Go", "式会社go"),
            ("a" * 256 + " go", "a" * 256, "a" * 256 + "go", "go", "go")):
        yield UTTERANCE, {"options": {"text": text, "wakePhrases": [prefix]}}, {}, utterance(
            text, normal, command, tail, prefix, required=True)
    yield UTTERANCE, {"options": {"text": "a" * 257, "wakePhrases": ["a" * 257]}}, {}, "limit"
    yield UTTERANCE, {"options": {"text": "plain", "wakePhrases": ["wake"]}}, {}, utterance(
        "plain", "plain", "", "", required=True)
    yield UTTERANCE, {"options": {"text": None, "requireWakePhrase": False}}, {}, utterance("", "", "", "")
    for text in ("ﬃ ＴＫ ﷽", "İßＡ", "A\u0302\u0323", "㈱", "각"):
        normal = "".join(c for c in unicodedata.normalize("NFKC", text).lower()
                         if not c.isspace() and not unicodedata.category(c).startswith(("P", "C")))
        yield UTTERANCE, {"options": {"text": text, "requireWakePhrase": False}}, {}, utterance(text, normal, text, normal)


def tracker_vectors():
    mode = "identity-sweep"
    prior = identity()
    ids = dict(known=["a"], tokens={"a": ["t"]})
    cases = [
        (dict(identity="a", token="t", accepted=True, advanced=True), identity(1, **ids, excluded=["a"], eligible=["a"])),
        (dict(idle=True, accepted=True), identity(2, **ids)),
        (dict(identity="a", token="t", accepted=True, advanced=True), identity(3, **ids, excluded=["a"])),
        (dict(proofs=[{"identity": "b", "token": "p"}], accepted=True, published=True),
         identity(4, known=["a", "b"], excluded=["a", "b"], eligible=["b"], tokens={"a": ["t"], "b": ["p"]})),
        (dict(proofs=[{"identity": "b", "token": "p"}], accepted=True, published=True),
         identity(5, known=["a", "b"], excluded=["a", "b"], eligible=["b"], tokens={"a": ["t"], "b": ["p"]}, done=True)),
    ]
    for event, want in cases:
        yield TRACKER, dict(mode=mode, state=prior["payload"]["state"], event=event), {}, want
        prior = want
    yield TRACKER, dict(mode=mode, event={"boundary": True}), {}, identity(1, done=True)
    yield TRACKER, dict(mode=mode, maximumTurns=1, state=identity(1, 1)["payload"]["state"],
                        event={"proofs": [{"identity": "x", "token": None}]}), {}, "shape"
    state = identity(1, **ids, excluded=["a"])["payload"]["state"]
    yield TRACKER, dict(mode=mode, state=dict(state, seen=[{"identity": "other", "tokens": ["t"]}])), {}, "identity"

    mode = "decreasing-counters"
    prior = counter(0, {"x": 3}, False)
    for turn, current, low, eligible in ((1, 2, 2, True), (2, 4, 2, False), (3, 2, 2, False), (4, 1, 1, True)):
        want = counter(turn, {"x": low}, eligible)
        yield TRACKER, dict(mode=mode, state=prior["payload"]["state"],
                            event=dict(counts={"x": current}, accepted=True)), {}, want
        prior = want
    for pending in (False, True):
        cfg = dict(mode=mode, event=dict(counts={"x": 0}, pending=pending, accepted=True, verified=True))
        yield TRACKER, cfg, {}, counter(1, {"x": 0}, pending)
    yield TRACKER, dict(mode=mode, event=dict(counts={"x": 2}, accepted=True, verified=True)), {}, counter(
        1, {"x": 2}, True)
    yield TRACKER, dict(mode=mode, event=dict(counts={"x": 2}, accepted=True)), {}, counter(1, {"x": 2}, False)
    yield TRACKER, dict(mode=mode, maximumTurns=1, state=counter(1, {"x": 2}, True, 1)["payload"]["state"],
                        event=dict(counts={"x": 1}, accepted=True)), {}, counter(1, {"x": 2}, False, 1)
    yield TRACKER, dict(mode=mode, event=dict(counts={"x": 100001})), {}, "config"
    yield TRACKER, dict(mode=mode, state=prior["payload"]["state"], maximumTurns=1), {}, "identity"
    yield TRACKER, dict(mode=mode, baseline={f"x{i}": 1 for i in range(16)}, event=dict(counts={"y": 1})), {}, "limit"
    yield TRACKER, dict(mode=mode, baseline={"x": 3}, event=dict(counts={"x": 2}, accepted=False)), {}, counter(1, {"x": 2}, False)

    mode = "round-robin"
    ids = ["a", "b"]
    items = [{"id": "a", "eligible": False}, {"id": "b", "eligible": True}]
    prior = None
    for n, item, cursor, first in ((1, "a", 1, True), (2, "b", 0, True), (3, "b", 0, False), (4, "a", 1, False)):
        options = items if n != 4 else [{"id": "a", "eligible": True}, {"id": "b", "eligible": False}]
        want = robin(n, ids, cursor, item, first, "selected", 4)
        yield TRACKER, dict(mode=mode, items=options, maximumTurns=4, state=prior), {}, want
        prior = want["payload"]["state"]
    for budget, reason in ((False, "budget"), (True, "limit")):
        yield TRACKER, dict(mode=mode, items=items, maximumTurns=4, state=prior, budgetAvailable=budget), {}, robin(
            4, ids, 1, None, False, reason, 4)
    yield TRACKER, dict(mode=mode, items=items[::-1], maximumTurns=4, state=prior), {}, "identity"
    yield TRACKER, dict(mode=mode, items=items, maximumTurns=4, state=dict(prior, count=1, cursor=0)), {}, "identity"
    no_items = [dict(row, eligible=False) for row in items]
    yield TRACKER, dict(mode=mode, items=no_items, maximumTurns=4, state=dict(prior, count=2, cursor=0)), {}, robin(
        2, ids, 0, None, False, "no-eligible", 4)
    yield TRACKER, dict(mode=mode, items=[]), {}, robin(0, [], 0, None, False, "empty")


def time_vectors():
    ny = "America/New_York"
    for scheduled, zone, local, raw_interval, interval, announce, utc in (
            ("2024-03-10T06:59:00Z", ny, "2024-03-10 01:59", None, 5, False, "2024-03-10T06:59:00.000Z"),
            ("2024-03-10T07:00:00.123Z", ny, "2024-03-10 03:00", None, 5, True, "2024-03-10T07:00:00.123Z"),
            ("2024-03-10T03:00:00.123-04:00", ny, "2024-03-10 03:00", 5.0, 5, True, "2024-03-10T07:00:00.123Z"),
            ("2024-11-03T05:30:00Z", ny, "2024-11-03 01:30", 7, 7, False, "2024-11-03T05:30:00.000Z"),
            ("2024-11-03T06:30:00Z", ny, "2024-11-03 01:30", "1", 1, True, "2024-11-03T06:30:00.000Z"),
            ("2024-03-10T07:01:01Z", ny, "2024-03-10 03:01", "1", 1, False, "2024-03-10T07:01:01.000Z"),
            ("2026-01-01T17:15:00Z", "Asia/Kathmandu", "2026-01-01 23:00", 4294967295, 4294967295, True,
             "2026-01-01T17:15:00.000Z"),
            ("2070-07-01T12:00:00Z", "US/Eastern", "2070-07-01 08:00", None, 5, True, "2070-07-01T12:00:00.000Z"),
            ("1900-01-01T00:00:00Z", "Asia/Kathmandu", "1900-01-01 05:41", None, 5, False, "1900-01-01T00:00:00.000Z")):
        yield TIME, {} if raw_interval is None else {"intervalMinutes": raw_interval}, dict(
            scheduledAt="  " + scheduled + "  ", timezone=zone, unrelated="ignored"), time_signal(
                utc, zone, local, interval, announce)
    for zone in ("invalid/private", "../UTC", "/usr/share/zoneinfo/UTC"):
        yield TIME, {}, dict(SCHEDULED, timezone=zone), "input"
    for scheduled in ("2025-02-29T01:02:03Z", "2024-04-31T01:02:03Z", "2024-11-03T06:30:00", "2024-11-03T06:30:00+25:00"):
        yield TIME, {}, dict(SCHEDULED, scheduledAt=scheduled), "input"
    for interval in (0, -1, 1.2, "1.0", "0", 4294967296, "4294967296", "{{interval}}", True):
        yield TIME, {"intervalMinutes": interval}, dict(SCHEDULED, interval=1), "config"


def vectors():
    yield from BASELINE
    yield from manifest_vectors()
    yield from utterance_vectors()
    yield from tracker_vectors()
    yield from time_vectors()
