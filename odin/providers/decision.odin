package providers

Decision_Family :: enum u8 { Other, Perplexity, TypeSafeJev }
Decision_Service :: struct {
 enabled: bool,
 id: string,
 driver: Driver,
 model, base: string,
 family: Decision_Family,
 revision: u64,
}

// The caller builds the records from its configured catalog snapshot.
select_decision :: proc(services: []Decision_Service, provider, model: string) -> (Decision_Service, bool) {
 if len(services) > 128 || len(provider) > MAX_ID || !valid_model(model) { return {}, false }
 found: Decision_Service
 enabled := 0
 for record, i in services {
  if !record.enabled { continue }
  if !valid_id(record.id) || !valid_model(record.model) || len(record.base) > 64 ||
     record.revision == 0 || record.family > .TypeSafeJev ||
     (record.driver != .OpenRouter && record.driver != .TypeSafe) { return {}, false }
  for previous in services[:i] {
   if previous.enabled && previous.id == record.id { return {}, false }
  }
  enabled += 1
  if (provider == "" || provider == driver_id(record.driver)) && model == record.model {
   if found.enabled { return {}, false }
   found = record
  }
 }
 if !found.enabled || (provider == "" && enabled != 1) { return {}, false }
 return found, true
}
