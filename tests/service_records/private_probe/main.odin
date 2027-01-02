package main

// A negative control. It must fail to compile, because the owner keeps its
// SQLite C API and its lock private. The gate builds it and requires a compile
// error that names the private symbol. Never run.

import owner "../../../odin/records/owner"

main :: proc() {
	db: rawptr
	_ = owner.sqlite3_open_v2("x", &db, 0, nil)
	_ = owner.c_flock(0, 0)
}
