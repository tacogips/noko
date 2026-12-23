package main

// Store locking and head reads are package private. odin check must fail on lock_dir.
import host "../../../odin/connectors/host"

main :: proc() {
	_ = host.lock_dir
}
