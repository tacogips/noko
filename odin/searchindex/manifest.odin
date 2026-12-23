package searchindex

// Canonical manifest and head codecs, provided by the generation engine.

import engine "engine"

Inv :: engine.Inv
File_Ref :: engine.File_Ref
Manifest :: engine.Manifest
Head_File :: engine.Head_File

MANIFEST_MAGIC :: engine.MANIFEST_MAGIC
HEAD_MAGIC :: engine.HEAD_MAGIC

manifest_release :: engine.manifest_release
manifest_encode :: engine.manifest_encode
manifest_decode :: engine.manifest_decode
head_encode :: engine.head_encode
head_decode :: engine.head_decode
