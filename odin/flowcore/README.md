# flowcore

The pure part of the local workflow runner: plan compilation, node kind rules,
the single-writer scheduler, dynamic items, call input, the durable question,
the review gate and its wire form, the window kernel, view and operand set, and
the join encoder.

- Owns no file, stream, clock, environment, process, thread or network effect.
- `odin/runstate` and `odin/runstore` import it instead of `odin/flowrun`.
- `odin/flowrun` drives it and re-exports its public names in `core.odin`.
- The design, Lean proofs and Quint models stay in `odin/flowrun`.
