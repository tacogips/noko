# Riela object-form `extends` equivalence fixtures

`workflows/` holds four derived workflows from the public Riela package registry
and their three parents. Declarations and graph structure are as published.
Prompt files and scripts are synthetic placeholders. Agent node payloads also
carry `agentSandbox` and `output.jsonSchema`, which Riela 0.3.13 requires.

`expected/<id>.json` is the `runtime.workflow` and `runtime.nodePayloads` of
`riela workflow definition show <id>` (Riela 0.3.13, isolated HOME) for these
exact inputs. `$WORKFLOWS` stands for the installed workflows directory.

The comparison and its encoder normalizations are in
`crates/core/noko-registry/tests/riela_extends_equivalence.rs`.
