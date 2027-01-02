// Independent finite model of the durable knowledge commands: two keys, add,
// protected seed, update, delete and search publication. It never reads the
// implementation. tests/knowledge_operations/replay drives the production
// domain decision, projection and generation engine from the inputs alone and
// compares status, version, revisions, content identities, published keys, the
// dirty state and publication counts after every step. Content 0 means absent.
module knowledge_operations {
  type Note = { live:bool, tomb:bool, locked:bool, rev:int, content:int }
  type Head = { exists:bool, gen:int, ver:int, c1:int, c2:int }
  type World = { ver:int, first:Note, second:Note, published:Head, upserted:int, removed:int }
  type Input = { op:str, key:int, rev:int, content:int }

  pure val blankNote: Note = { live:false, tomb:false, locked:false, rev:0, content:0 }
  pure val blank: World = { ver:0, first:blankNote, second:blankNote,
    published:{ exists:false, gen:0, ver:0, c1:0, c2:0 }, upserted:0, removed:0 }

  var world: World
  var inp: Input
  var status: str

  pure def mk(op: str, key: int, rev: int, content: int): Input = { op:op, key:key, rev:rev, content:content }
  pure def noteAt(w: World, key: int): Note = if (key == 1) w.first else w.second
  pure def withNote(w: World, key: int, t: Note): World =
    if (key == 1) { ...w, first:t } else { ...w, second:t }
  pure def used(t: Note): bool = t.live or t.tomb
  pure def nextKey(w: World): int = if (used(w.second)) 3 else if (used(w.first)) 2 else 1
  pure def quiet(w: World): World = { ...w, upserted:0, removed:0 }

  action finish(w: World, i: Input, s: str): bool = all { world' = w, inp' = i, status' = s }

  action init = finish(blank, mk("init", 0, 0, 0), "Ok")

  action create(op: str, content: int, locked: bool): bool = {
    val key = nextKey(world)
    val fresh = { live:true, tomb:false, locked:locked, rev:1, content:content }
    all {
      key <= 2,
      finish(withNote({ ...quiet(world), ver:world.ver + 1 }, key, fresh), mk(op, key, 0, content), "Ok"),
    }
  }
  action addNote(content: int): bool = create("add", content, false)
  action seedLocked(content: int): bool = create("seed", content, true)

  pure def refusal(w: World, key: int, rev: int): str = {
    val t = noteAt(w, key)
    if (not(t.live)) "Missing"
    else if (t.locked) "Protected"
    else if (rev != t.rev) "Stale_Revision"
    else "Ok"
  }

  action updateNote(key: int, rev: int, content: int): bool = {
    val why = refusal(world, key, rev)
    val t = noteAt(world, key)
    val outcome = if (why == "Ok")
      withNote({ ...quiet(world), ver:world.ver + 1 }, key, { ...t, rev:t.rev + 1, content:content })
      else quiet(world)
    finish(outcome, mk("update", key, rev, content), why)
  }

  action deleteNote(key: int, rev: int): bool = {
    val why = refusal(world, key, rev)
    val t = noteAt(world, key)
    val outcome = if (why == "Ok")
      withNote({ ...quiet(world), ver:world.ver + 1 }, key, { ...t, live:false, tomb:true, rev:t.rev + 1, content:0 })
      else quiet(world)
    finish(outcome, mk("delete", key, rev, 0), why)
  }

  pure def upsertCount(before: int, after: int): int = if (after != 0 and after != before) 1 else 0
  pure def removeCount(before: int, after: int): int = if (after == 0 and before != 0) 1 else 0

  action searchSync = {
    val h = world.published
    val a = world.first.content
    val b = world.second.content
    if (h.exists and h.ver == world.ver)
      finish(quiet(world), mk("sync", 0, 0, 0), "Unchanged")
    else
      finish({ ...world,
        published:{ exists:true, gen:h.gen + 1, ver:world.ver, c1:a, c2:b },
        upserted:upsertCount(h.c1, a) + upsertCount(h.c2, b),
        removed:removeCount(h.c1, a) + removeCount(h.c2, b),
      }, mk("sync", 0, 0, 0), "Published")
  }

  action step = {
    nondet key = 1.to(2).oneOf()
    nondet rev = 1.to(3).oneOf()
    nondet content = 1.to(5).oneOf()
    any {
      addNote(content),
      seedLocked(content),
      updateNote(key, rev, content),
      deleteNote(key, rev),
      searchSync,
    }
  }

  val safe = and {
    world.published.ver <= world.ver,
    world.first.tomb implies world.first.content == 0,
    world.second.tomb implies world.second.content == 0,
    world.first.locked implies world.first.rev == 1,
    world.second.locked implies world.second.rev == 1,
    (status == "Published" or status == "Unchanged") implies and {
      world.published.ver == world.ver,
      world.published.c1 == world.first.content,
      world.published.c2 == world.second.content,
    },
  }

  run lifecycle_run =
    init.then(addNote(1)).then(searchSync).then(addNote(2)).then(searchSync)
      .then(updateNote(1, 1, 3)).then(searchSync).then(searchSync)
      .then(deleteNote(2, 1)).then(searchSync)
      .expect(status == "Published" and world.removed == 1)

  run reject_keeps_document_run =
    init.then(addNote(1)).then(addNote(2)).then(searchSync)
      .then(updateNote(1, 3, 4))
      .expect(status == "Stale_Revision" and world.first.content == 1)
      .then(searchSync)
      .expect(status == "Unchanged")

  run protected_reject_run =
    init.then(seedLocked(5)).then(searchSync)
      .then(updateNote(1, 1, 4))
      .expect(status == "Protected")
      .then(deleteNote(1, 1))
      .expect(status == "Protected")
      .then(searchSync)

  run missing_reject_run =
    init.then(updateNote(1, 1, 2)).expect(status == "Missing").then(searchSync)
}
