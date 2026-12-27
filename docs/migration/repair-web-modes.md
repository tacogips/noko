# Direct compile mode import for Web mutation controls

## Reproduction

On clean commit `c3e7e17d42035ff365597f2ca0fa3cc9155f5545`, the focused command below finished with runner and task exit 1. The only failures were R5 at `tests/web_fetch/mutants.py:39` and `:49`. The completed report is `.raven/completion/design-red.json` and the full log is `.raven/checks.c4zpgd7r/verify-check-modes.log` relative to this checkout.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/design-red.json verify:check-modes
```

## Cause and invariant

The Web test harness violates the compile mode rule. The product and the scanner are correct. At line 39, `build` selects the driver mode for clean and mutated binaries. At line 49, `script_kept` selects the mode for the mutated package test. Both call `check_modes.tool()`, but line 14 binds the name through `from collection_verify import check_modes`. That works at runtime but creates an `ast.ImportFrom`. R5 requires the file using the helper to import it directly. `scripts/verify_check_modes.py:315–316` looks for an `ast.Import` naming `check_modes`, and lines 351–353 report each attribute access when that import is absent.

Each command must obtain its single mode from the same checkout-local helper, with a direct import visible to R5. By `scripts/check_modes.py:16–21,44–46`, unset or empty selects `-o:none`, release value `1` selects `-o:speed`, and other values exit 2. Preserve this by leaving both calls and all arguments intact. Leave `ODIN_CHECK_RELEASE` unset throughout this slice.

## Change

Besides this design, change only `tests/web_fetch/mutants.py`. Keep the existing imports of `check` and `control_observation` in order. Replace line 14 with a blank line and the following local import idiom.

```python
sys.path.insert(0, str(check.ROOT / "scripts"))
import check_modes  # noqa: E402
```

The script launched by `verify:web-fetch` starts with the Web suite directory on its import path. `check.py:26–31` resolves the repository root from its file and imports `collection_verify`, which already prepends that same scripts directory and imports the top-level module at `collection_verify.py:10–13`. Python reuses the cached module under the same name. The explicit path also works if collection verification later stops importing the helper. A scratch import probe with the suite directory first exited 0, confirmed object identity with `collection_verify.check_modes`, resolved the file to the scratch checkout's `scripts/check_modes.py`, and returned `-o:none`. This probe covered import resolution only.

Keep the scanner, exemptions, helper and tasks unchanged. Preserve both runtime commands, fatal memory checks, timeouts, and every assertion in lines 53–90. The five driver mutants must fail exactly their named cases between clean runs. The script mutant must finish 16 tests and exit nonzero with only `html_fixture` and `html_hidden` failing. All four collection controls must retain their exact clean, faulty and clean observations.

## Verification

Use inherited internal tool and build roots. Resolve the checkout build root with `mise exec -- python -B scripts/odin_paths.py` before isolating HOME. Use a private run directory there for temporary files and private HOME, and clean up that run on exit. Keep reports and logs under `.raven`. Run in the foreground and record final exit statuses and complete log paths.

After the import edit, demonstrate green against the recorded red with the same unchanged scanner. Require exit 0 with both R5 reports gone and all scanner controls passing.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/web-modes-green.json verify:check-modes
```

On the sealed commit, run both gates together once. Require a finished report, zero runner and task exits, and complete logs including the Web proofs, replay, sanitizer and mutation controls. The focused green and sealed verification remain pending implementation. Reserve the full suite for integration.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/web-modes-sealed.json verify:check-modes verify:web-fetch
```
