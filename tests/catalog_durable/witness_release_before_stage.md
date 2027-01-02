# Witness: stage and commit after a released catalog

Found by `quint run --invariant=safe` on odin/runhost/catalog_durable.qnt with
the Rust backend and seed 0x4443. Original trace:

    init, update, release(no_catalog), select, update(busy),
    publish(order), release(fail), stage(ok), publish(ok)

It ended `committed` with `relBad = true`, no writer and no pin: the journal
was written after the writer and shared pin were released. `doStage`,
`doPublish` and `doLose` checked only the phase, and a failed release leaves
the phase at `selected` or `staged`.

Minimized trace (inputs from the model defaults, steps counted from init = 0):

    1 select
    2 release outcome=fail   -> refused release_failed, relBad, nothing held
    3 stage                  -> must refuse no_catalog (was accepted, writes 4)
    4 publish                -> must refuse order      (was accepted after 3)

Second branch, a clean release between stage and publish:

    1 select, 2 stage, 3 release, 4 publish -> must refuse no_catalog

Rule: stage, publish and lose_reply require the writer, pin and open handle
together (`owns`). Regression witnesses: `release_before_stage_run` and
`release_after_stage_run` in the model, replayed by tests/catalog_durable/replay.
Mutant `stage_after_release` re-introduces the stage defect and must fail
`release_before_stage_run` at step 3. The new safe predicates require an
accepted stage, publish or lose_reply to follow an owned catalog and
`relBad` to imply nothing is held.

Still needing a production shared helper: the consumer transcribes the
select, stage, publish and release ordering itself, because catalog_select,
catalog_release and catalog_status_code in runhost/catalog_host.odin are
private and need a real Session and roots. The model's `owns` rule has no
production predicate to call until runhost exports one.
