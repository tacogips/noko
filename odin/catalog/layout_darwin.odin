package catalog

// The one storage classifier and the one upgrade path. Seven layouts exist. Audit
// v5 is retention v4 plus event timestamps and publication event operations.
// Base v1 has the six original tables. Activation v1 adds heads.active and
// activation_format. Definition v1 adds receipts.definition and
// definition_events. Consolidation v2 adds meta version 2 and activation facts.
// Joint v3 has meta version 3 and all three extensions. Retention v4 is joint
// v3 plus the retention records and the retention event operation.
//
// A layout is accepted only when its complete object inventory and every stored
// definition equal those of an empty database built by the same upgrade steps.

@(private)
Layout :: struct { version: i64, marker, facts, definitions, retention, audit: bool }

@(private)
JOINT_LAYOUT :: Layout{version = 3, marker = true, facts = true, definitions = true}

@(private)
RETENTION_VERSION :: 4

@(private)
RETENTION_LAYOUT :: Layout{version = RETENTION_VERSION, marker = true, facts = true, definitions = true, retention = true}

@(private)
AUDIT_VERSION :: 5

@(private)
AUDIT_LAYOUT :: Layout{version = AUDIT_VERSION, marker = true, facts = true, definitions = true, retention = true, audit = true}

// Cheap detection for reads. check_layout proves the answer before any write.
@(private)
layout_of :: proc(db: rawptr) -> (Layout, Error) {
 values: [5]i64
 if sql_row(db, "SELECT (SELECT version FROM meta WHERE singleton=1), (SELECT count(*) FROM sqlite_master WHERE name='activation_format'), (SELECT count(*) FROM sqlite_master WHERE name='activation'), (SELECT count(*) FROM sqlite_master WHERE name='definition_events'), (SELECT count(*) FROM sqlite_master WHERE name='retention_requests')", values[:]) != .None { return {}, .Corrupt }
 if values[0] < 1 || values[0] > AUDIT_VERSION { return {}, .Corrupt }
 for count in values[1:] { if count < 0 || count > 1 { return {}, .Corrupt } }
 return {version = values[0], marker = values[1] == 1, facts = values[2] == 1, definitions = values[3] == 1, retention = values[4] == 1, audit = values[0] == AUDIT_VERSION}, .None
}

@(private)
extensions_of :: proc(layout: Layout) -> Extensions {
 return {marker = layout.marker, facts = layout.facts, definitions = layout.definitions}
}

@(private)
supported_layout :: proc(layout: Layout) -> bool {
 have := extensions_of(layout)
 if layout.audit { return layout.retention && have == JOINT_EXTENSIONS && layout.version == AUDIT_VERSION }
 if layout.retention { return have == JOINT_EXTENSIONS && layout.version == RETENTION_VERSION }
 return supported_extensions(have) && extension_version(have) == layout.version
}

// The layout a write of this kind must leave behind.
@(private)
layout_after :: proc(from: Layout, write: Write_Kind) -> Layout {
 next := extend_layout(extensions_of(from), write)
 version := extension_version(next)
 if from.retention { version = RETENTION_VERSION }
 if from.audit { version = AUDIT_VERSION }
 return {version = version, marker = next.marker, facts = next.facts, definitions = next.definitions, retention = from.retention, audit = from.audit}
}

// Every object of the expected empty database must exist with the same stored
// text, and the stored database may own nothing else.
@(private)
same_inventory :: proc(db, expected: rawptr) -> Error {
 rows, err := sql_prepare(expected, "SELECT type, name, tbl_name, coalesce(sql,'') FROM sqlite_master")
 if err != .None { return .Corrupt }
 defer _ = sql_finish(rows)
 count: i64
 for {
  rc := sqlite3_step(rows)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return .Corrupt }
  match, me := sql_prepare(db, "SELECT count(*) FROM sqlite_master WHERE type=?1 AND name=?2 AND tbl_name=?3 AND coalesce(sql,'')=?4")
  if me != .None { return .Corrupt }
  bound := true
  buffers: [4][2048]u8
  for col in 0..<4 {
   n, te := sql_column_text(rows, i32(col), buffers[col][:])
   if te != .None || sql_bind_text(match, i32(col+1), string(buffers[col][:n])) != .None { bound = false; break }
  }
  found := bound && sqlite3_step(match) == SQLITE_ROW && sqlite3_column_int64(match, 0) == 1
  if sql_finish(match) != .None || !found { return .Corrupt }
  count += 1
 }
 return sql_scalar(db, "SELECT count(*) FROM sqlite_master", count)
}

@(private)
check_schema_text :: proc(db: rawptr, layout: Layout) -> Error {
 expected: rawptr
 if sqlite3_open(":memory:", &expected) != SQLITE_OK {
  if expected != nil { _ = sql_close(expected) }
  return .Write_Failed
 }
 defer _ = sql_close(expected)
 for statement in catalog_schema { if sql_execute(expected, statement) != .None { return .Write_Failed } }
 if upgrade_activation(expected, {}, {version = 1}, layout, false) != .None { return .Write_Failed }
 return same_inventory(db, expected)
}

// The caller holds a transaction. Nothing is modified.
@(private)
check_layout :: proc(db: rawptr, authority: [16]u8) -> Error {
 layout, err := layout_of(db)
 if err != .None || !supported_layout(layout) { return .Corrupt }
 if e := check_schema_text(db, layout); e != .None { return e }
 if layout.marker {
  stmt, se := sql_prepare(db, "SELECT singleton, format, authority FROM activation_format")
  if se != .None { return .Corrupt }
  defer _ = sql_finish(stmt)
  if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
  for col in i32(0)..=i32(1) {
   if sqlite3_column_type(stmt, col) != SQLITE_INTEGER || sqlite3_column_int64(stmt, col) != 1 { return .Corrupt }
  }
  actual: [16]u8
  n, read_error := sql_column_blob(stmt, 2, actual[:])
  if read_error != .None || n != 16 || actual != authority || sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }
  if sql_scalar(db, "SELECT count(*) FROM heads WHERE typeof(active)<>'integer' OR active NOT IN (0,1)", 0) != .None { return .Corrupt }
 }
 if layout.facts {
  if check_activation(db) != .None { return .Corrupt }
 } else if sql_scalar(db, "SELECT count(*) FROM history WHERE kind=5", 0) != .None {
  return .Corrupt
 }
 if layout.definitions {
  if _, state := definition_schema_state(db); state != .None { return .Corrupt }
 }
 if layout.retention {
  if check_retention_records(db) != .None { return .Corrupt }
 }
 return .None
}

// Add the parts of target that from lacks. The caller owns the transaction and
// rolls back on any error. live is false only for the expected empty database,
// which must never reach an interruption cut.
@(private)
upgrade_activation :: proc(db: rawptr, authority: [16]u8, from, target: Layout, live: bool) -> Error {
 if target.definitions && !from.definitions {
  if sql_execute(db, DEFINITION_EVENTS_SQL) != .None { return .Write_Failed }
  if sql_execute(db, "ALTER TABLE receipts ADD COLUMN definition INTEGER CHECK(definition IS NULL OR definition=1)") != .None { return .Write_Failed }
 }
 if target.marker && !from.marker {
  if sql_execute(db, ACTIVATION_ADD_COLUMN) != .None { return .Write_Failed }
  if live { _ = durability_fault("activation-after-column-v1") }
  if sql_execute(db, activation_marker_schema) != .None { return .Write_Failed }
  if live {
   _ = durability_fault("activation-after-marker-table-v1")
   marker, e := sql_prepare(db, "INSERT INTO activation_format VALUES(1,1,?1)")
   if e != .None { return e }
   authority_copy := authority
   e = sql_bind_blob(marker, 1, authority_copy[:])
   if e == .None { e = sql_error(sqlite3_step(marker)) }
   finished := sql_finish(marker)
   if e != .None { return e }
   if finished != .None { return finished }
   _ = durability_fault("activation-after-marker-v1")
  }
  // Version 2 holds the current bit in the facts of each head revision.
  if from.facts && sql_execute(db, "UPDATE heads SET active=(SELECT a.active FROM activation a WHERE a.id=heads.id AND a.seq=heads.seq)") != .None { return .Write_Failed }
 }
 // Earlier layouts recorded no toggle history. Every backfilled revision is
 // ordinary and active.
 if target.facts && !from.facts {
  for statement in activation_facts_schema { if sql_execute(db, statement) != .None { return .Write_Failed } }
 }
 if target.version != from.version {
  create: cstring = META_V2_SCHEMA
  copy_rows: cstring = "INSERT INTO meta_next SELECT singleton, authority, 2, high_water FROM meta"
  if target.version == 3 {
   create = META_V3_SCHEMA
   copy_rows = "INSERT INTO meta_next SELECT singleton, authority, 3, high_water FROM meta"
  }
  if target.version == RETENTION_VERSION {
   create = META_V4_SCHEMA
   copy_rows = "INSERT INTO meta_next SELECT singleton, authority, 4, high_water FROM meta"
  }
  if target.version == AUDIT_VERSION {
   create = META_V5_SCHEMA
   copy_rows = "INSERT INTO meta_next SELECT singleton, authority, 5, high_water FROM meta"
  }
  for statement in ([4]cstring{create, copy_rows, "DROP TABLE meta", "ALTER TABLE meta_next RENAME TO meta"}) {
   if sql_execute(db, statement) != .None { return .Write_Failed }
  }
 }
 if target.retention && !from.retention {
  for statement in retention_schema { if sql_execute(db, statement) != .None { return .Write_Failed } }
 }
 // Existing events keep a null timestamp.
 if target.audit && !from.audit {
  for statement in audit_schema { if sql_execute(db, statement) != .None { return .Write_Failed } }
 }
 return .None
}
