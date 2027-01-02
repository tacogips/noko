# HTTP model turns checks

`mise run verify:http-models`. Design: `docs/migration/noko-http-models.md`.

- `Gate.qnt`: two turns, the launch gate of `odin/publicturns` and the one trust
  slot. Its seven `_run` witnesses replay through `gate_try`, `gate_release` and,
  for a turn stopped while it waits, `gate_wait` on a free and a held gate.
- `check.py model`: witnesses, five defect switches, replay.
- `check.py mutants`: one exact edit per control, including `main` without
  `publicturns.enter`.
- `check.py e2e`: the real `noko` against a TLS server on 127.0.0.1. Only name
  lookup, connect target, peer lookup and trust anchor are replaced, in a private
  copy (`harness_models.odin.in` and the anchor template of the loopback TLS check).
  The ordinary binary only gets commands that end before a dial.

Keys are synthetic. No provider or public network is contacted.
