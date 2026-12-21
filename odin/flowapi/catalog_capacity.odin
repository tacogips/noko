package flowapi

// Bounds are maximum decoded byte lengths for every field in CatalogResult.
// The producer must establish these bounds for every mutation outcome before
// marking them known. JSON can encode each input byte as six ASCII bytes.
Catalog_Projection_Bounds :: struct {
 known: bool,
 id, snapshot, bytes, request: int,
}

catalog_mutation_capacity :: proc(action: Catalog_Action, bounds: Catalog_Projection_Bounds, budget: int) -> (int, bool) {
 if action != .Import && action != .Update && action != .Restore && action != .Delete { return 0, false }
 if !bounds.known || budget < 0 || budget > 8*1024*1024 { return 0, false }
 // Full data envelope, root name, all four field names, punctuation and quotes.
 root := ""
 for field in CATALOG_FIELDS { if field.action == action { root = field.name; break } }
 total := len(`{"data":{"`) + len(root) + len(`":{"id":"","snapshot":"","bytes":"","request":""}}}`)
 for n in ([4]int{bounds.id, bounds.snapshot, bounds.bytes, bounds.request}) {
  if n < 0 || n > (max(int)-total)/6 { return 0, false }
  total += n*6
 }
 return total, total <= budget
}
