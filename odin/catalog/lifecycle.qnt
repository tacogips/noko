// Joint storage lifecycle of odin/catalog/layout.odin with refusal paths.
module lifecycle {
  type Extensions = { marker: bool, facts: bool, definitions: bool }

  var store: Extensions
  var writes: int
  var refused: bool
  var previous: Extensions
  // The input of the last step. Replay reads it from the post-state.
  var inp: str

  val joint: Extensions = { marker: true, facts: true, definitions: true }

  pure def supported(e: Extensions): bool =
    if (e.facts) e.marker == e.definitions else not(and { e.marker, e.definitions })

  action init = all {
    store' = { marker: false, facts: false, definitions: false },
    previous' = { marker: false, facts: false, definitions: false },
    writes' = 0,
    refused' = false,
    inp' = "init",
  }

  action publish(target: Extensions, writeName: str): bool = all {
    writes < 4,
    previous' = store,
    store' = target,
    writes' = writes + 1,
    refused' = false,
    inp' = writeName,
  }

  action publishOrdinary = publish(store, "ordinary")

  action toggleLaunch = publish(
    if (store.marker) store
    else if (or { store.facts, store.definitions }) joint
    else { marker: true, facts: false, definitions: false },
    "toggle")

  action consolidateSources = publish(
    if (store.facts) store
    else if (or { store.marker, store.definitions }) joint
    else { marker: false, facts: true, definitions: false },
    "consolidation")

  action editPrompt = publish(
    if (store.definitions) store
    else if (or { store.marker, store.facts }) joint
    else { marker: false, facts: false, definitions: true },
    "edit")

  action refuseWrite = all {
    previous' = store,
    store' = store,
    writes' = writes,
    refused' = true,
    inp' = "refuse",
  }

  action step = any { publishOrdinary, toggleLaunch, consolidateSources, editPrompt, refuseWrite }

  val safe = and {
    supported(store),
    previous.marker implies store.marker,
    previous.facts implies store.facts,
    previous.definitions implies store.definitions,
    refused implies (store == previous),
  }

  run toggle_then_consolidate_run =
    init.then(toggleLaunch).then(consolidateSources).then(all { assert(store == joint), refuseWrite })
      .then(editPrompt).expect(and { safe, store == joint })

  run consolidate_then_edit_run =
    init.then(consolidateSources).then(publishOrdinary).then(refuseWrite).then(editPrompt)
      .expect(and { safe, store == joint })

  run edit_then_toggle_run =
    init.then(editPrompt).then(toggleLaunch).expect(and { safe, store == joint })
}
