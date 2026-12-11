#!/usr/bin/env python3
"""Exercise deterministic fixture errors and help without external network."""
import json
import os
from pathlib import Path
import subprocess

root = Path(__file__).resolve().parents[1]
paths = sorted(root.glob('plug-youtube/bin/*')) + sorted(root.glob('plug-google-document-ocr/bin/*'))
checks = [
    (['--help'], '', 0, None, 'Usage: plugin'),
    (['unexpected'], '', 2, 'invalid_arguments', 'unexpected command arguments'),
    ([], '{}', 0, None, '"ok": true'),
    ([], '{', 2, 'invalid_arguments', 'expected a JSON object on stdin'),
    *[([], json.dumps({'tier': tier, 'deny': True}), 2, 'permission_denied', tier + ' access denied') for tier in ('read', 'write', 'admin')],
    ([], '{"require_credentials":true}', 2, 'missing_credentials', 'synthetic credentials are required'),
    ([], '{"invalid_output":true}', 0, None, '"unexpected": true'),
]
env = dict(os.environ)
env.pop('PARITY_SYNTHETIC_CREDENTIAL', None)
env.pop('PARITY_MOCK_BASE_URL', None)
for path in paths:
    for args, stdin, expected, error_class, message in checks:
        result = subprocess.run([str(path), *args], input=stdin, text=True, capture_output=True, env=env, timeout=10)
        print(json.dumps({'fixture': str(path.relative_to(root)), 'args': args, 'stdin': stdin, 'exit': result.returncode, 'stdout': result.stdout, 'stderr': result.stderr}, sort_keys=True), flush=True)
        assert result.returncode == expected
        if error_class:
            error = json.loads(result.stderr)
            assert error == {'error_class': error_class, 'message': message}
        else:
            assert message in result.stdout
print(f'PASS: {len(paths) * len(checks)} checks')
