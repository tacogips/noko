// Package searchindex is the explicit persistent search index of `noko
// search-index`: immutable generations of two Hako SQLite files (encoded
// literal fields and word fields) under one durable head. The caller owns the
// private directory descriptor and every projection row. This package never
// opens a store, grants access or ranks across sources. The pure publication
// and visibility decisions live in searchindex/policy and the generation store
// in searchindex/engine. This package adds odin/retrieval's literal encoder.
package searchindex

import engine "engine"

SCOPE :: engine.SCOPE
FORMAT :: engine.FORMAT
ANALYZER :: engine.ANALYZER
MAX_DOCS :: engine.MAX_DOCS
MAX_KEY_BYTES :: engine.MAX_KEY_BYTES
MAX_IDENTITY_BYTES :: engine.MAX_IDENTITY_BYTES
MAX_MANIFEST_BYTES :: engine.MAX_MANIFEST_BYTES
MAX_FILE_BYTES :: engine.MAX_FILE_BYTES
MAX_GENERATION_PROBES :: engine.MAX_GENERATION_PROBES

Mode :: engine.Mode
Doc :: engine.Doc
Target :: engine.Target
Dir :: engine.Dir
Failure :: engine.Failure
Phase :: engine.Phase
Hooks :: engine.Hooks
Report :: engine.Report
Info :: engine.Info

failure_text :: engine.failure_text
engine_failure :: engine.engine_failure
