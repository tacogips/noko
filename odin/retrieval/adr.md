# ADR: disposable committed-snapshot search view

Status: accepted (design review recorded under `impl-plans/noko-retrieval/`).

## Context

Noko R5 needs search over work and comments. The workboard store is already the
durable authority; a second durable index would need its own recovery, and a
persisted watermark could outlive revoked grants. Hako provides a pinned SQLite
FTS5 engine with Japanese-capable substring matching.

## Decision

1. Rebuild a private in-memory Hako index from a committed `store.snapshot` for
   each published view. Never persist it. Reopen reconstructs.
2. Filter by granted topic, selected topic and per-item read grant before
   indexing, because BM25 uses index-wide statistics: an excluded row must not
   exist in the index at all.
3. Publish with a lossless generation (authority incarnation, u64 version,
   principal, epoch, exact permissions, view) checked under a host guard just
   before the swap and again while preparing the owned result. A mismatch fails
   closed; there is no retry and no serving of a prior view.
4. Literal mode stores a tokenless reversible encoding so Hako's verified
   substring path implements exact containment for all text, including ASCII and
   quoted or `OR` input. Word mode passes raw text to Hako.
5. Keep the pure decisions in `lifecycle.odin` so the proofs, the Quint model and
   the replay exercise the production code, not a copy.

## Consequences

- Search latency after a write requires `refresh`; stale views are errors, not
  silently old results.
- Index memory is bounded by board limits; literal mode costs 7x field bytes.
- The host must provide a guard and an epoch-bearing grant. Without them the
  session cannot open.
- Notes can be added later as another source kind with its own versioned
  projection; nothing here assumes a notes store.
- Rejected: a SQL layer or Rust shim in Noko, persisted indexes, relaxed ranking,
  scoring over unauthorized rows and filtering after ranking.
