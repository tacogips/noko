"""Lean, Quint and production replay gates for workflow activation.

usage: proof_check.py            (inside `raven builds run`, RAVEN_RUN_DIR set)

Runs the Lean proof with the Raven axiom audit, the Quint model with its
directed witnesses, the external production replay in checked and optimized
builds and targeted mutants that must diverge. Nothing is written under the
checkout. A failing replay keeps its trace and seed in the run directory.
"""
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
MODEL = ROOT / 'odin' / 'catalog' / 'activation.qnt'
LEAN = ROOT / 'odin' / 'catalog' / 'proofs' / 'Activation.lean'
REPLAY = 'tests/workflow_activation/replay'
RAVEN = ROOT / '.raven' / 'raven'
SEED = '12345'
WANT = {'select_first_run', 'toggle_first_run', 'stale_run', 'isolation_run', 'refusal_run'}
# Mutant name to the directed trace that it must break.
MUTANTS = {
    'ignore_active': 'toggle_first_run',
    'skip_revision': 'stale_run',
    'skip_state': 'stale_run',
    'skip_fence': 'select_first_run',
    'bump_revision': 'select_first_run',
    'cross_write': 'isolation_run',
    'reset_bit': 'isolation_run',
}
THEOREMS = ('selection_requires_live_active', 'setter_preserves_identity_and_sets_bit', 'refusal_preserves_state',
            'stale_bit_refused', 'deactivated_refuses_selection', 'positive_deactivation',
            'positive_reactivation_selects', 'pinned_keeps_selection')


def run(args, label, env=None):
    done = subprocess.run([str(a) for a in args], cwd=ROOT, env=dict(os.environ, **(env or {})),
                          capture_output=True, text=True, timeout=1800)
    print(f'[{label}] exit={done.returncode}', flush=True)
    return done.returncode, done.stdout + done.stderr


def require(ok, label, text=''):
    if not ok:
        print(text[-4000:])
        raise SystemExit(f'FAIL: {label}')
    print(f'ok: {label}', flush=True)


def main():
    faults = fault_controls.wanted("verify:workflow-activation", fault_controls.defines(
        "ACTIVATION_MUTANT", MUTANTS, "tests/workflow_activation/replay"))
    work_root = os.environ.get('RAVEN_RUN_DIR')
    if not work_root or not Path(work_root).is_dir():
        raise SystemExit('RAVEN_RUN_DIR is required: run inside `raven builds run`')
    for needed in (RAVEN, MODEL, LEAN, ROOT / REPLAY / 'main.odin'):
        if not needed.exists():
            raise SystemExit(f'missing prerequisite {needed}')
    if shutil.which('quint') is None or shutil.which('odin') is None:
        raise SystemExit('pinned quint and odin are required on PATH')
    work = Path(tempfile.mkdtemp(prefix='workflow-activation.', dir=work_root))
    traces = work / 'itf'
    traces.mkdir()
    print(f'seed={SEED} work={work}', flush=True)

    code = re.sub(r'--[^\n]*', '', LEAN.read_text())
    require(re.search(r'\b(sorry|admit|axiom|native_decide|unsafe|opaque|implemented_by|extern)\b', code) is None,
            'lean has no placeholder, axiom or native evaluation')
    missing = [t for t in THEOREMS if re.search(rf'\btheorem {t}\b', code) is None]
    require(not missing, f'lean theorem inventory {missing}')
    status, text = run([RAVEN, 'lean', 'prove', LEAN], 'lean', {'RAVEN_LEAN_SRC': str(ROOT)})
    require(status == 0 and 'axiom audit ok' in text.lower(), 'lean proof and axiom audit', text)

    status, text = run([RAVEN, 'quint', 'check', MODEL], 'quint-check')
    require(status == 0, 'quint model checks', text)
    status, text = run(['quint', 'test', MODEL, '--match', '_run$', '--backend', 'rust', f'--seed={SEED}',
                        '--out-itf', f'{traces}/{{test}}.itf.json'], 'quint-test')
    require(status == 0, 'quint directed witnesses', text)
    found = {p.name[:-len('.itf.json')]: p for p in traces.glob('*_run.itf.json')}
    require(set(found) == WANT and all(p.stat().st_size for p in found.values()), f'directed traces are {sorted(WANT)}')

    def build(name, *flags):
        binary = work / name
        status, text = run(['odin', 'build', REPLAY, '-vet', '-vet-packages:main', *flags, f'-out:{binary}'], name)
        require(status == 0 and binary.exists(), f'{name} builds', text)
        return binary

    binaries = {mode: build(f'replay-{mode}', f'-o:{mode}') for mode in check_modes.select(('none', 'speed'))}
    for mode, binary in binaries.items():
        for name in sorted(WANT):
            status, text = run([binary, found[name]], f'replay {mode} {name}')
            require(status == 0 and 'leaks=0 bad_frees=0' in text, f'replay {mode} {name}, trace {found[name]}', text)
    status, text = run([RAVEN, 'quint', 'test', MODEL, 'safe', '1000', '60', SEED], 'random-replay',
                       {'RAVEN_RUNNER': REPLAY})
    require(status == 0, f'seeded random replay of safe, seed {SEED}, work {work}', text)

    if faults:
        for mutant, target in MUTANTS.items():
            binary = build(f'mutant-{mutant}', '-o:none', f'-define:ACTIVATION_MUTANT={mutant}')
            status, text = run([binary, found[target]], f'mutant {mutant}')
            require(status == 1 and 'STATE_MISMATCH' in text, f'mutant {mutant} diverges on {target}', text)
    shutil.rmtree(work)


if __name__ == '__main__':
    main()
