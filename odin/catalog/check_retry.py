"""Exercise retained retry traces and a negative replay control."""
import json
from pathlib import Path
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402


def run(root, scratch):
    binary = scratch / 'catalog-replay'
    subprocess.run(['odin', 'build', 'odin/catalog/replay', *check_modes.plain(), '-out:' + str(binary)],
                   cwd=root, check=True)
    fixtures = root / 'odin/catalog/tests'
    authority = fixtures / 'foreign-authority-retry.itf.json'
    restore = fixtures / 'same-restore-retry.itf.json'

    def replay(path):
        return subprocess.run([binary, path], cwd=root, text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    def pass_trace(path):
        result = replay(path)
        if result.returncode != 0:
            raise RuntimeError(f'{path.name} failed ({result.returncode}):\n{result.stdout}{result.stderr}')

    pass_trace(authority)
    pass_trace(restore)
    trace = json.loads(authority.read_text())
    if len(trace['states']) != 3 or trace['states'][-1]['accepted'] is not False:
        raise RuntimeError('unexpected foreign authority fixture')
    trace['states'][-1]['accepted'] = True
    mutant = scratch / 'foreign-authority-mutant.itf.json'
    mutant.write_text(json.dumps(trace))
    result = replay(mutant)
    output = result.stdout + result.stderr
    if result.returncode != 1 or not all(s in output for s in (
            'step 2', 'STATE_MISMATCH', 'field accepted: expected true actual false')):
        raise RuntimeError(f'negative replay control failed ({result.returncode}):\n{output}')
    pass_trace(authority)
