#+build darwin
package searchindex

// Pinned readers, provided by the generation engine.

import engine "engine"

Reader :: engine.Reader

open_reader :: engine.open_reader
reader_close :: engine.reader_close
reader_info :: engine.reader_info
reader_identity :: engine.reader_identity
reader_lookup :: engine.reader_lookup
reader_verify :: engine.reader_verify
reader_index :: engine.reader_index
reader_subset :: engine.reader_subset
status :: engine.status
