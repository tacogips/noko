"""Negative controls on copies of evidence captured by the native journey."""
from dataclasses import replace

import race_oracle
from race_harness_io import RaceError, SAFE4_DRIVER, require
from race_oracle_events import HEADER, SLOT, decode_events
from race_oracle_files import PREVIEW, RECEIPT, RESOLUTION


def rejected(operation, *, error=race_oracle.AuditError, detail=None):
    try:
        operation()
    except error as failure:
        require(detail is None or detail in str(failure), "native input rejected at the wrong boundary")
        return True
    require(False, "oracle accepted an altered native input")


def mutate(raw, slot, field, value):
    offset = HEADER.size + (slot.index - 1) * SLOT.size
    changed = bytearray(raw)
    fields = list(SLOT.unpack_from(raw, offset))
    require(fields[field] != value, "native mutation left the original event untouched")
    fields[field] = value
    SLOT.pack_into(changed, offset, *fields)
    return bytes(changed)


def binding_variants(binding):
    return (
        ("downgraded-grammar", replace(binding, lock_grammar=1)),
        ("missing-grammar", replace(binding, lock_grammar=None)),
        ("noninteger-grammar", replace(binding, lock_grammar=2.0)),
        ("historical-producer", replace(binding, binary_sha256=bytes.fromhex(SAFE4_DRIVER))),
        ("wrong-role", replace(binding, role=3 - binding.role)),
        ("wrong-invocation", replace(binding, invocation=flipped(binding.invocation))),
        ("wrong-nonce", replace(binding, nonce=flipped(binding.nonce))),
        ("wrong-directory-pin", replace(binding, inode=binding.inode + 1)),
    )


def flipped(value):
    return bytes((value[0] ^ 1,)) + value[1:]


def header_mutations(run, *, binding, raw, audit):
    header = HEADER.unpack_from(raw)
    for label, field, value, detail in (
        ("wrong-magic", 0, b"NXRAUD02", "event ABI"),
        ("wrong-version", 1, 2, "event ABI"),
        ("wrong-header-digest", 5, flipped(binding.binary_sha256), "foreign event binding"),
        ("wrong-header-root", 6, binding.device ^ 1, "foreign event binding"),
    ):
        fields = list(header)
        fields[field] = value
        changed = HEADER.pack(*fields) + raw[HEADER.size:]
        run(label, lambda: rejected(lambda: audit(changed), detail=detail))


def singleton_mutations(run, *, binding, raw, audit):
    for label, changed in binding_variants(binding):
        run(label, lambda: rejected(lambda: audit(changed, raw), error=RaceError,
                                    detail="parent-issued journey binding"))
    header_mutations(run, binding=binding, raw=raw, audit=lambda changed: audit(binding, changed))


def pair_mutations(run, *, audit, event_files, bindings, fixture, peer, prediction, held_post_ack=None):
    winner = prediction.winner - 1
    observer = 1 - winner
    streams = tuple(decode_events(raw, binding) for raw, binding in zip(event_files, bindings, strict=True))
    sender, reader = streams[winner], streams[observer]

    def predict(*, files=event_files, inputs=fixture, provider=peer, actors=bindings):
        return audit(event_files=files, bindings=actors, fixture=inputs, peer=provider)

    def change(label, actor, slot, field, value):
        altered = list(event_files)
        altered[actor] = mutate(altered[actor], slot, field, value)
        run(label, lambda: rejected(lambda: predict(files=tuple(altered))))

    run("swapped-roles", lambda: rejected(lambda: predict(files=event_files[::-1])))
    run("swapped-bindings", lambda: rejected(
        lambda: predict(files=event_files[::-1], actors=bindings[::-1]),
        error=RaceError, detail="parent-issued journey binding"))
    for label, changed in binding_variants(bindings[observer]):
        actors = tuple(changed if index == observer else original for index, original in enumerate(bindings))
        run(label, lambda: rejected(lambda: predict(actors=actors), error=RaceError,
                                    detail="parent-issued journey binding"))
    run("joint-downgrade", lambda: rejected(
        lambda: predict(actors=tuple(replace(binding, lock_grammar=1) for binding in bindings)),
        error=RaceError, detail="parent-issued journey binding"))
    run("missing-binding", lambda: rejected(lambda: predict(actors=bindings[:1]),
                                            error=RaceError, detail="missing journey bindings"))
    fds = list(fixture.directory_fd)
    fds[observer] = 3 if fds[observer] != 3 else 4
    run("wrong-directory-fd", lambda: rejected(lambda: predict(
        inputs=replace(fixture, directory_fd=tuple(fds))),
        detail="different directory descriptor than its inherited pin"))
    header_mutations(run, binding=bindings[observer], raw=event_files[observer],
                     audit=lambda raw: predict(files=tuple(
                         raw if index == observer else original for index, original in enumerate(event_files))))
    change("missing-event", winner, sender.slots[0], 0, 0)
    inspected = next(event for event in sender.all(9) if event.result == 0)
    change("wrong-inode", winner, inspected.end, 10, 0)
    created = next(event for event in sender.all(2) if event.args[0] == RECEIPT)
    change("uncertain-publication", winner, created.end, 7, 0)
    (shown,) = reader.all(33)
    change("wrong-phase", observer, shown.begin, 9, 1 - shown.args[0])
    (writer_show,) = sender.all(33)
    change("no-complete-winner", winner, writer_show.begin, 7, 7)

    (apply,) = sender.all(40)
    (coordinates,) = sender.all(38)
    change("wrong-apply-scope", winner, coordinates.begin, 3, 0)
    change("wrong-approval-coordinate", winner, coordinates.begin, 9, coordinates.args[0] + 1)
    authorization = next(event for event in sender.all(25) if event.begin.scope == apply.begin.op)
    change("wrong-authorization-operation", winner, authorization.begin, 13, 21)
    live = next(event for event in sender.all(27) if event.args == (2,))
    change("inactive-liveness", winner, live.end, 7, 0)
    (lease,) = sender.all(45)
    change("rejected-account-lease", winner, lease.end, 7, 10)
    fields = next(event for event in sender.all(37) if event.begin.scope == created.begin.op)
    change("wrong-receipt-phase", winner, fields.begin, 10, 0)
    for domain in (13, 14):
        value = next(event for event in sender.all(21) if event.args == (domain,))
        changed = bytes((value.begin.commitment[0] ^ 1,)) + value.begin.commitment[1:]
        change(f"wrong-domain-{domain}", winner, value.begin, 15, changed)
    freshness = sender.all(28)
    locked, next_check = freshness[:2]
    change("reversed-freshness-ticks", winner, next_check.end, 10, locked.data[1] - 1)

    receipt = fixture.records[RECEIPT]
    preview = fixture.records[PREVIEW]
    unrelated = (*receipt.commitments[:2], preview.commitments[2], *receipt.commitments[3:])
    for name, changed in (
        ("unrelated-tag", replace(receipt, commitments=unrelated)),
        ("wrong-parent", replace(receipt, parent_as_tag=preview.commitments[2])),
    ):
        inputs = replace(fixture, records={**fixture.records, RECEIPT: changed})
        run(name, lambda: rejected(lambda: predict(inputs=inputs)))

    (request,) = peer.requests
    ((connection, accept),) = peer.accepts
    for label, changed in (
        ("impossible-peer-order", replace(peer, accepts=((connection, request.reply_ticket),),
                                         requests=(replace(request, reply_ticket=accept),))),
        ("second-sender", replace(peer, requests=(request, replace(request, connection=connection + 1)))),
        ("altered-wire", replace(peer, requests=(replace(request, body=b'{"text":"Different"}'),))),
    ):
        run(label, lambda: rejected(lambda: predict(provider=changed)))

    cause = prediction.roles[observer].cause
    if cause == "busy":
        (flock,) = reader.all(13)
        change("io-as-busy", observer, flock.end, 8, 5)
        change("eintr-as-busy", observer, flock.end, 8, 4)
    if cause.startswith("short-"):
        (failed,) = (event for event in reader.all(1) if event.result == 1)
        change("missing-for-invalid", observer, failed.end, 7, 0)
    if cause == "outstanding":
        (resolution,) = (event for event in reader.all(1) if event.args[0] == RESOLUTION)
        change("missing-resolution-read", observer, resolution.begin, 9, RECEIPT)
    if cause == "wrong-confirmation":
        (clock,) = reader.all(24)
        (opened,) = reader.within(clock, code=8, recursive=True)
        change("io-as-denial", observer, opened.end, 7, -1)
    if held_post_ack is not None:
        # Give the early reply an existing ticket and move the acknowledgement
        # to the old reply ticket. The altered input still accounts for every ticket.
        altered = replace(peer, requests=(replace(request, reply_ticket=held_post_ack),))
        inputs = replace(fixture, barrier_tickets=tuple(
            request.reply_ticket if ticket == held_post_ack else ticket for ticket in fixture.barrier_tickets))

        def early_reply():
            result = predict(inputs=inputs, provider=altered)
            race_oracle.verify_control(prediction=result, expected_observer="outstanding",
                                       winner=prediction.winner, issued_overlap=True)

        run("early-reply", lambda: rejected(early_reply))


def terminal_mutations(run, *, prediction, terminals, forbidden):
    winner = prediction.winner - 1
    observer = 1 - winner
    row = prediction.roles[observer]
    actual = terminals[observer]
    completed = b'0 Complete 1 true\n{"category":"Complete","phase":1,"confirmed":1,"acknowledged":0,"durable":true}\n'
    unknown = b'1 Unknown 0 false\n{"category":"Unknown","phase":1,"confirmed":0,"acknowledged":0,"durable":false}\n'
    if row.header == race_oracle.C:
        altered = (("unknown-after-settlement", unknown),
                   ("fabricated-selection", completed + b'{"id":"81"}\n'))
    elif row.header == race_oracle.U:
        altered = (("complete-before-receipt", completed),)
    else:
        altered = ()
    # Attribute a sensitivity result only to a raw terminal the oracle accepted.
    race_oracle.verify_terminal(row=row, terminal=actual, forbidden=forbidden)
    race_oracle.verify_terminal(row=prediction.roles[winner], terminal=terminals[winner], forbidden=forbidden)
    for name, output in altered:
        run(name, lambda: rejected(lambda: race_oracle.verify_terminal(
            row=row, terminal=replace(actual, stdout=output), forbidden=forbidden)))
