"""Lean, Quint and production replay gates of the public registry roots.

usage: proof_check.py            (inside `raven builds run`, RAVEN_RUN_DIR set)

Runs the Lean proof with the Raven axiom audit, the Quint witnesses, the
production replay in checked and optimized builds and mutants that must
diverge. Nothing is written under the checkout outside RAVEN_RUN_DIR.
"""
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / 'tests' / 'graphql_catalog_roots' / 'model.qnt'
LEAN = ROOT / 'odin' / 'catalog' / 'proofs' / 'RegistryRoots.lean'
REPLAY = 'tests/graphql_catalog_roots/replay'
RAVEN = ROOT / '.raven' / 'raven'
SEED = '12345'
WANT = {'lifecycle_run', 'grant_run', 'refusal_run'}
# Mutant name to the directed trace that it must break.
MUTANTS = {'skip_revision': 'lifecycle_run', 'ignore_author': 'grant_run', 'skip_fence': 'refusal_run'}
THEOREMS = ('publish_iff', 'publish_needs_authority', 'publish_needs_fresh_state', 'delete_needs_delete_grant',
            'stale_never_publishes', 'refusal_preserves_state', 'publication_is_one_transition',
            'positive_update', 'negative_stale_update')


def run(args, env=None):
    done = subprocess.run([str(a) for a in args], cwd=ROOT, env=dict(os.environ, **(env or {})),
                          capture_output=True, text=True, timeout=1800)
    return done.returncode, done.stdout + done.stderr


def require(ok, label, text=''):
    if not ok:
        print(text[-4000:])
        raise SystemExit(f'FAIL: {label}')
    print(f'ok: {label}', flush=True)


def main():
    faults = fault_controls.wanted("verify:graphql-catalog-roots", fault_controls.defines(
        "REGISTRY_MUTANT", MUTANTS, "tests/graphql_catalog_roots/replay"))
    work = Path(tempfile.mkdtemp(prefix='graphql-catalog-roots.', dir=os.environ['RAVEN_RUN_DIR']))
    traces = work / 'itf'
    traces.mkdir()
    print(f'seed={SEED} work={work}', flush=True)

    code = re.sub(r'--[^\n]*', '', LEAN.read_text())
    require(re.search(r'\b(sorry|admit|axiom|native_decide|unsafe|opaque|implemented_by|extern)\b', code) is None,
            'lean has no placeholder, axiom or native evaluation')
    missing = [t for t in THEOREMS if re.search(rf'\btheorem {t}\b', code) is None]
    require(not missing, f'lean theorem inventory {missing}')
    status, text = run([RAVEN, 'lean', 'prove', LEAN], {'RAVEN_LEAN_SRC': str(ROOT)})
    require(status == 0 and 'axiom audit ok' in text.lower(), 'lean proof and axiom audit', text)

    status, text = run([RAVEN, 'quint', 'check', MODEL])
    require(status == 0, 'quint model checks', text)
    status, text = run(['quint', 'test', MODEL, '--match', '_run$', '--backend', 'rust', f'--seed={SEED}',
                        '--out-itf', f'{traces}/{{test}}.itf.json'])
    require(status == 0, 'quint directed witnesses', text)
    found = {p.name[:-len('.itf.json')]: p for p in traces.glob('*_run.itf.json')}
    require(set(found) == WANT and all(p.stat().st_size for p in found.values()), f'directed traces are {sorted(WANT)}')

    def build(name, *flags):
        binary = work / name
        status, text = run(['odin', 'build', REPLAY, '-vet', '-vet-packages:main', *flags, f'-out:{binary}'])
        require(status == 0 and binary.exists(), f'{name} builds', text)
        return binary

    for mode in check_modes.select(('none', 'speed')):
        binary = build(f'replay-{mode}', f'-o:{mode}')
        for name in sorted(WANT):
            status, text = run([binary, found[name]])
            require(status == 0 and 'leaks=0 bad_frees=0' in text, f'replay {mode} {name}', text)
    status, text = run([RAVEN, 'quint', 'test', MODEL, 'safe', '1000', '40', SEED], {'RAVEN_RUNNER': REPLAY})
    require(status == 0, f'seeded random replay of safe, seed {SEED}', text)

    if faults:
        for mutant, target in MUTANTS.items():
            binary = build(f'mutant-{mutant}', '-o:none', f'-define:REGISTRY_MUTANT={mutant}')
            status, text = run([binary, found[target]])
            require(status == 1 and 'STATE_MISMATCH' in text, f'mutant {mutant} diverges on {target}', text)
    shutil.rmtree(work)


if __name__ == '__main__':
    main()
