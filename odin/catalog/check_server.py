"""Exercise `noko workflow serve --catalog` on the real built CLI.

Run with: python3 odin/catalog/check_server.py /absolute/path/to/noko

Every server is an owned child on 127.0.0.1 with a synthetic random token
passed only through its stdin pipe. Children are bounded by select timeouts,
terminated and reaped, and never outlive their scratch directory. Nothing is
fetched from outside the host and no credential is written to a file or report.
"""
import base64
import json
import os
import re
import select
import secrets
import socket
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import ExitStack
from pathlib import Path

from fixture_fds import fixture_fds, fd_env

ATTEMPT_LIMIT = 62  # the server stops after 64 transport attempts
URL = re.compile(rb'^http://127\.0\.0\.1:([0-9]{1,5})/graphql\n$')


def key(n):
    return f'{n:032x}'


def lit(value):
    """A GraphQL string literal for any text; JSON escapes are valid GraphQL."""
    return json.dumps(value)


def b64(data):
    return base64.b64encode(data).decode()


class Server:
    """One owned catalog server child with a bounded attempt count."""

    def __init__(self, binary, env, fds, cwd, scratch, name, flags, token):
        self.token, self.attempts = token, 0
        self.stderr_path = scratch / (name + '.stderr')
        self.stderr = self.stderr_path.open('wb')
        self.proc = subprocess.Popen([binary, 'workflow', 'serve', '--catalog', *flags], cwd=cwd, env=env,
                                     pass_fds=fds, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr)
        self.port = None
        try:
            self.proc.stdin.write(token.encode() + b'\n')
            self.proc.stdin.close()
            ready = select.select([self.proc.stdout], [], [], 20)[0]
            assert ready, (name, 'no announcement before timeout')
            line = self.proc.stdout.readline()
            match = URL.match(line)
            assert match, (name, 'bad announcement', line)
            self.port = int(match.group(1))
            assert 1 <= self.port <= 65535
        except BaseException:
            self.close()
            raise

    def close(self):
        proc = self.proc
        try:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=15)
        finally:
            for stream in (proc.stdout, proc.stdin, self.stderr):
                if stream is not None:
                    stream.close()
        text = self.stderr_path.read_bytes()
        assert self.token.encode() not in text, 'credential leaked to stderr'

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()

    def request(self, body=b'', *, auth='default', host='default', length=None, extra=(), shutdown=False,
                method='POST', path='/graphql', ctype='application/json', trailer=b''):
        """One raw HTTP exchange; returns (status, body). Status 0 means no reply."""
        self.attempts += 1
        assert self.attempts <= ATTEMPT_LIMIT, 'attempt budget exhausted'
        if auth == 'default':
            auth = ['Bearer ' + self.token]
        if host == 'default':
            host = f'127.0.0.1:{self.port}'
        head = [f'{method} {path} HTTP/1.1']
        if host is not None:
            head.append(f'Host: {host}')
        for value in auth or ():
            head.append('Authorization: ' + value)
        if ctype is not None:
            head.append('Content-Type: ' + ctype)
        if isinstance(length, list):
            head.extend(length)
        else:
            head.append(f'Content-Length: {len(body) if length is None else length}')
        head.extend(extra)
        raw = '\r\n'.join(head).encode() + b'\r\n\r\n' + body + trailer
        with socket.create_connection(('127.0.0.1', self.port), timeout=10) as sock:
            sock.sendall(raw)
            if shutdown:
                sock.shutdown(socket.SHUT_WR)
            data = b''
            while b'\r\n\r\n' not in data:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                data += chunk
            if b'\r\n\r\n' not in data:
                return 0, b''
            head_text, _, rest = data.partition(b'\r\n\r\n')
            lines = head_text.decode('latin-1').split('\r\n')
            status = int(lines[0].split(' ')[1])
            want = None
            for line in lines[1:]:
                name, _, value = line.partition(':')
                if name.lower() == 'content-length':
                    want = int(value.strip())
            while want is not None and len(rest) < want:
                chunk = sock.recv(65536)
                if not chunk:
                    break
                rest += chunk
            return status, rest

    def gql(self, query, **kwargs):
        return self.request(json.dumps({'query': query}).encode(), **kwargs)


def result_bytes(response, field):
    """The one `bytes` string of a successful single-field response."""
    status, body = response
    assert status == 200, (field, status, body[:300])
    document = json.loads(body)
    assert not document.get('errors'), (field, document)
    data = document['data']
    assert list(data) == [field] and list(data[field]) == ['bytes'], (field, data)
    assert isinstance(data[field]['bytes'], str)
    return data[field]['bytes']


def denied(response, field=None):
    """The response carries no data for the field and is typed as a failure."""
    status, body = response
    assert len(body) <= 65536 + 1024, len(body)
    if status == 200:
        document = json.loads(body)
        assert document.get('errors'), (status, body[:300])
        data = document.get('data')
        assert not isinstance(data, dict) or not any(data.values()), (status, body[:300])
    else:
        assert status in (0, 400, 401, 403, 404, 405, 413, 415, 500), status


def database_state(store):
    path = store / 'catalog.sqlite'
    with sqlite3.connect(path.as_uri() + '?mode=ro', uri=True) as db:
        tables = db.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
        return [(name, sorted(db.execute('SELECT * FROM "' + name.replace('"', '""') + '"').fetchall(), key=repr))
                for (name,) in tables]


def receipt_rows(store):
    path = store / 'catalog.sqlite'
    with sqlite3.connect(path.as_uri() + '?mode=ro', uri=True) as db:
        return db.execute('SELECT principal, request, reason, commit_id FROM receipts ORDER BY commit_id').fetchall()


def run(binary):
    binary = str(Path(binary).resolve(strict=True))
    with tempfile.TemporaryDirectory(prefix='catalog-server-', dir=os.environ['TMPDIR']) as directory, ExitStack() as stack:
        job = Path(directory).resolve()
        os.chmod(job, 0o700)
        for name in ('config', 'store', 'project', 'cwd', 'home', 'logs'):
            (job / name).mkdir(mode=0o700)
        fds = stack.enter_context(fixture_fds(job))
        env = {k: os.environ[k] for k in ('PATH', 'TMPDIR') if k in os.environ}
        env.update(HOME=str(job / 'home'), XDG_CONFIG_HOME=str(job / 'home' / '.config'))
        fd_env(env, fds)
        check(binary, job, env, fds)
    print('catalog server check passed')


def check(binary, job, env, fds):
    project, store, cwd, logs = job / 'project', job / 'store', job / 'cwd', job / 'logs'
    token = secrets.token_hex(32)

    def workflow(ident, text):
        return json.dumps({'format': 'noko-local-v1', 'id': ident, 'entryStepId': 's',
                           'nodes': [{'id': 'n', 'kind': 'literal', 'text': text}],
                           'steps': [{'id': 's', 'nodeId': 'n'}], 'transitions': []},
                          separators=(',', ':')).encode()

    first, second = workflow('demo', 'a'), workflow('demo', 'changed')
    third = workflow('demo', 'third')
    # A literal is bounded to 4096 bytes, so the large workflow chains sixteen of them;
    # its base64 form exceeds the 64 KiB response bound.
    big = json.dumps({'format': 'noko-local-v1', 'id': 'big', 'entryStepId': 's0',
                      'nodes': [{'id': f'n{i}', 'kind': 'literal', 'text': 'x' * 3900} for i in range(16)],
                      'steps': [{'id': f's{i}', 'nodeId': f'n{i}'} for i in range(16)],
                      'transitions': [{'fromStepId': f's{i}', 'target': {'kind': 'local', 'toStepId': f's{i + 1}'}}
                                      for i in range(15)]},
                     separators=(',', ':')).encode()
    assert len(big) * 4 // 3 > 65536
    served, pipe_one, pipe_two = workflow('srv', 'from server'), workflow('pipe', 'one'), workflow('pipe2', 'two')
    for name, data in (('first', first), ('big', big)):
        (project / (name + '.json')).write_bytes(data)
        (project / (name + '.json')).chmod(0o600)

    def cli_raw(*args, success=True):
        result = subprocess.run([binary, 'workflow', 'catalog', *args], cwd=cwd, env=env, pass_fds=fds,
                                capture_output=True, timeout=30)
        assert (result.returncode == 0) == success, (args[:1], result.returncode, result.stdout[:300], result.stderr[:300])
        return result.stdout

    def cli(*args):
        return json.loads(cli_raw(*args))

    def server(name, *flags):
        return Server(binary, env, fds, cwd, logs, name, flags, token)

    # Unusable launch forms never start a listener or read the token.
    for flags in ((), ('--source',), ('--once',), ('--read', '--read'), ('--read', 'file.json')):
        result = subprocess.run([binary, 'workflow', 'serve', '--catalog', *flags], cwd=cwd, env=env, pass_fds=fds,
                                input=(token + '\n').encode(), capture_output=True, timeout=30)
        assert result.returncode == 2 and result.stdout == b'' and token.encode() not in result.stderr, (flags, result.returncode)
    # A malformed secret is refused before any listener exists.
    for secret in (b'', b'abc\n', token.encode(), token.upper().encode() + b'\n', token.encode() + b'\n\n', (token + 'a').encode() + b'\n'):
        result = subprocess.run([binary, 'workflow', 'serve', '--catalog', '--read'], cwd=cwd, env=env, pass_fds=fds,
                                input=secret, capture_output=True, timeout=30)
        assert result.returncode == 1 and result.stdout == b'' and token.encode() not in result.stderr, (len(secret), result.returncode)

    cli_raw('init')
    s1 = cli('import', 'demo', 'first.json', '--request', key(1), '--reason', 'seed')['snapshots'][0]
    big_snapshot = cli('import', 'big', 'big.json', '--request', key(2), '--reason', 'seed big')['snapshots'][0]
    authority = s1.split('/')[0]

    def snap(ident, n):
        return f'{authority}/{ident}/{n}'

    seeded = database_state(store)

    # ---- Read-only grant -------------------------------------------------
    with server('read', '--read') as srv:
        before = database_state(store)
        # Token first: an anonymous request is refused with its body still unsent.
        denied(srv.gql('{ catalogList { bytes } }', auth=[]))
        status, _ = srv.request(b'', auth=[], length=40)
        assert status == 401, status
        status, _ = srv.request(b'', auth=['Bearer ' + token], length=40, shutdown=True)
        assert status == 400, status
        for bad in ('Bearer ' + token[:-1] + ('0' if token[-1] != '0' else '1'), 'Bearer ' + token[:-1], 'Bearer ' + token + '0',
                    'Bearer', 'Bearer ', 'bearer ' + token, 'Basic ' + token, token, 'Bearer  ' + token, 'Bearer ' + 'f' * 64):
            status, _ = srv.gql('{ catalogList { bytes } }', auth=[bad])
            assert status == 401, (bad[:7], status)
        status, _ = srv.gql('{ catalogList { bytes } }', auth=['Bearer ' + token, 'Bearer ' + token])
        assert status == 401, status
        status, _ = srv.gql('{ catalogList { bytes } }', host='localhost:%d' % srv.port)
        assert status == 401, status
        status, _ = srv.gql('{ catalogList { bytes } }', host=f'127.0.0.1:{srv.port + 1 if srv.port < 65535 else 1}')
        assert status == 401, status
        status, _ = srv.gql('{ catalogList { bytes } }', extra=[f'Host: 127.0.0.1:{srv.port}'])
        assert status == 400, status
        status, _ = srv.gql('{ catalogList { bytes } }', method='GET')
        assert status == 405, status
        # Over-budget requests are refused by size, with and without a credential.
        status, _ = srv.request(b'', length=32769)
        assert status == 413, status
        status, _ = srv.request(b'', auth=[], length=99999999999)
        assert status == 413, status
        # Truncated and duplicated framing.
        status, _ = srv.request(b'{"query":"{ catalogList', length=500, shutdown=True)
        assert status == 400, status
        status, _ = srv.gql('{ catalogList { bytes } }', length=['Content-Length: 5', 'Content-Length: 5'])
        assert status == 400, status
        status, _ = srv.request(b'{"query":"{ catalogList { bytes } }"}', ctype='text/plain')
        assert status == 415, status
        assert database_state(store) == before

        # Real reads equal the CLI observations.
        entries = json.loads(result_bytes(srv.gql('{ catalogList { bytes } }'), 'catalogList'))
        assert entries == cli('list')
        assert sorted(e['id'] for e in entries['entries']) == ['big', 'demo']
        one = json.loads(result_bytes(srv.gql('{ catalogList(limit: 1) { bytes } }'), 'catalogList'))
        assert len(one['entries']) == 1 and one == cli('list', '--limit', '1')
        assert json.loads(result_bytes(srv.gql(f'{{ catalogVersions(id: "demo") {{ bytes }} }}'), 'catalogVersions')) == cli('versions', 'demo')
        shown = json.loads(result_bytes(srv.gql('{ catalogShow(id: "demo") { bytes } }'), 'catalogShow'))
        assert shown == cli('show', 'demo') and shown['snapshot'] == s1 and shown['id'] == 'demo'
        by_snapshot = result_bytes(srv.gql(f'{{ catalogShow(id: "demo", snapshot: {lit(s1)}) {{ bytes }} }}'), 'catalogShow')
        assert json.loads(by_snapshot) == shown
        assert json.loads(result_bytes(srv.gql(f'{{ catalogReceipt(request: {lit(key(1))}) {{ bytes }} }}'), 'catalogReceipt')) == cli('receipt', key(1))
        # Receipt of an absent request and a stale cursor are failures, not data.
        denied(srv.gql(f'{{ catalogReceipt(request: {lit(key(77))}) {{ bytes }} }}'))
        denied(srv.gql(f'{{ catalogShow(id: "demo", snapshot: {lit(snap("other", 1))}) {{ bytes }} }}'))
        denied(srv.gql(f'{{ catalogVersions(id: "demo", beforeSnapshot: {lit(snap("big", 1))}) {{ bytes }} }}'))

        # Read does not imply source or authority: those fields do not exist.
        for query in (f'{{ catalogExport(id: "demo") {{ bytes }} }}',
                      f'{{ catalogInspect(id: "demo") {{ bytes }} }}',
                      f'{{ catalogValidate(id: "demo") {{ bytes }} }}',
                      f'{{ catalogCompare(id: "demo", left: {lit(s1)}, right: {lit(s1)}) {{ bytes }} }}',
                      f'mutation {{ catalogImport(items: [{{id: "x", bytes: {lit(b64(first))}}}], request: {lit(key(50))}, reason: "r") {{ bytes }} }}',
                      f'mutation {{ catalogDelete(id: "demo", expected: {lit(s1)}, request: {lit(key(51))}, reason: "r") {{ bytes }} }}'):
            denied(srv.gql(query))
        # Shapes that must not multiply or smuggle fields.
        for query in ('{ a: catalogList { bytes } }', '{ catalogList { bytes } catalogList { bytes } }',
                      '{ a: catalogList { bytes } b: catalogList { bytes } }', '{ catalogList { bytes } catalogShow(id: "demo") { bytes } }',
                      '{ catalogList(limit: 1, limit: 2) { bytes } }', '{ catalogList(limit: 0) { bytes } }',
                      '{ catalogList(limit: 101) { bytes } }', '{ catalogList(principal: "root") { bytes } }',
                      '{ catalogList { bytes principal } }', '{ catalogShow(id: "../demo") { bytes } }',
                      '{ catalogShow(id: "/etc/passwd") { bytes } }', '{ catalogShow(id: "demo", snapshot: "/etc/passwd") { bytes } }',
                      '{ catalogShow(id: "demo", snapshot: "project/first.json") { bytes } }', '{ catalogShow { bytes } }'):
            denied(srv.gql(query))
        # Forged principal or capability data in the request envelope is not identity.
        for envelope in ({'query': '{ catalogList { bytes } }', 'variables': {'principal': 'root', 'author': True}},
                         {'query': '{ catalogList { bytes } }', 'principal': 'root'}):
            response = srv.request(json.dumps(envelope).encode())
            if response[0] == 200 and not json.loads(response[1]).get('errors'):
                assert json.loads(result_bytes(response, 'catalogList')) == entries
            else:
                denied(response)
        assert database_state(store) == before == seeded

    # ---- Read and source grants -------------------------------------------
    with server('source', '--read', '--source') as srv:
        before = database_state(store)
        exported = result_bytes(srv.gql('{ catalogExport(id: "demo") { bytes } }'), 'catalogExport')
        assert base64.b64decode(exported, validate=True) == cli_raw('export', 'demo') == first
        exact = result_bytes(srv.gql(f'{{ catalogExport(id: "demo", snapshot: {lit(s1)}) {{ bytes }} }}'), 'catalogExport')
        assert exact == exported
        assert result_bytes(srv.gql('{ catalogValidate(id: "demo") { bytes } }'), 'catalogValidate') == 'valid' == cli_raw('validate', 'demo').decode().strip()
        inspected = result_bytes(srv.gql(f'{{ catalogInspect(id: "demo", snapshot: {lit(s1)}) {{ bytes }} }}'), 'catalogInspect')
        assert inspected == cli_raw('inspect', 'demo').decode().strip() and inspected.startswith('nodes=1 '), inspected
        # Exact source bytes round trip with no over-budget source projection.
        assert base64.b64decode(cli_raw('export', 'big'), validate=False) != b'' and cli_raw('export', 'big') == big
        denied(srv.gql('{ catalogExport(id: "big") { bytes } }'))
        denied(srv.gql(f'{{ catalogExport(id: "big", snapshot: {lit(big_snapshot)}) {{ bytes }} }}'))
        # Path or an unrelated token in place of a snapshot or source never reads a file.
        for query in ('{ catalogExport(id: "demo", snapshot: "/etc/passwd") { bytes } }',
                      '{ catalogExport(id: "../../etc/passwd") { bytes } }',
                      '{ catalogExport(id: "demo", path: "project/first.json") { bytes } }',
                      '{ catalogExport(id: "demo", snapshot: "") { bytes } }',
                      '{ catalogInspect(id: "demo", bytes: "AAAA") { bytes } }',
                      f'{{ catalogCompare(id: "demo", left: {lit(s1)}) {{ bytes }} }}',
                      f'{{ catalogCompare(id: "big", left: {lit(s1)}, right: {lit(s1)}) {{ bytes }} }}',
                      '{ a: catalogExport(id: "demo") { bytes } }', '{ catalogExport(id: "demo") { bytes } catalogValidate(id: "demo") { bytes } }'):
            denied(srv.gql(query))
        # Source authority alone grants no mutation field.
        denied(srv.gql(f'mutation {{ catalogUpdate(id: "demo", expected: {lit(s1)}, bytes: {lit(b64(second))}, request: {lit(key(52))}, reason: "r") {{ bytes }} }}'))
        denied(srv.gql(f'mutation {{ catalogDelete(id: "demo", expected: {lit(s1)}, request: {lit(key(53))}, reason: "r") {{ bytes }} }}'))
        assert database_state(store) == before == seeded

    # ---- Author without delete --------------------------------------------
    def mutate(srv, verb, args, *, request, reason='server change'):
        return srv.gql(f'mutation {{ catalog{verb}({args}, request: {lit(request)}, reason: {lit(reason)}) {{ bytes }} }}')

    with server('author', '--read', '--source', '--author') as srv:
        item = f'items: [{{id: "srv", bytes: {lit(b64(served))}}}]'
        imported = result_bytes(mutate(srv, 'Import', item, request=key(10), reason='srv import'), 'catalogImport')
        receipt = json.loads(imported)
        assert re.fullmatch(r'[1-9][0-9]*', receipt['commit']) and receipt['snapshots'] == [snap('srv', 1)], receipt
        assert receipt == cli('receipt', key(10)) and cli_raw('export', 'srv') == served
        assert [r for r in receipt_rows(store) if r[1] == bytes.fromhex(key(10))] == [('local', bytes.fromhex(key(10)), 'srv import', int(receipt['commit']))]
        after_import = database_state(store)
        # Identical replay returns the same receipt and commits nothing.
        assert result_bytes(mutate(srv, 'Import', item, request=key(10), reason='srv import'), 'catalogImport') == imported
        assert database_state(store) == after_import
        # The same request with a changed reason or changed bytes is a conflict.
        denied(mutate(srv, 'Import', item, request=key(10), reason='changed'))
        denied(mutate(srv, 'Import', f'items: [{{id: "srv", bytes: {lit(b64(workflow("srv", "other")))}}}]', request=key(10), reason='srv import'))
        denied(mutate(srv, 'Import', f'items: [{{id: "srv2", bytes: {lit(b64(workflow("srv2", "z")))}}}]', request=key(10), reason='srv import'))
        assert database_state(store) == after_import
        assert result_bytes(srv.gql(f'{{ catalogReceipt(request: {lit(key(10))}) {{ bytes }} }}'), 'catalogReceipt') == imported
        # A committed id cannot be created again under a fresh key.
        denied(mutate(srv, 'Import', item, request=key(11), reason='again'))
        assert database_state(store) == after_import

        # Update commits exactly the head named by expected.
        update = f'id: "demo", expected: {lit(s1)}, bytes: {lit(b64(second))}'
        updated = result_bytes(mutate(srv, 'Update', update, request=key(12), reason='server update'), 'catalogUpdate')
        s2 = json.loads(updated)['snapshots'][0]
        assert s2 == snap('demo', 2) and json.loads(updated) == cli('receipt', key(12))
        assert cli('show', 'demo')['snapshot'] == s2 and cli_raw('export', 'demo') == second
        after_update = database_state(store)
        assert result_bytes(mutate(srv, 'Update', update, request=key(12), reason='server update'), 'catalogUpdate') == updated
        denied(mutate(srv, 'Update', update, request=key(12), reason='server update changed'))
        # A stale head cannot commit even with a fresh request key.
        denied(mutate(srv, 'Update', f'id: "demo", expected: {lit(s1)}, bytes: {lit(b64(third))}', request=key(13)))
        assert database_state(store) == after_update

        # Invalid input, extra fields and absent grants never commit.
        good = f'id: "demo", expected: {lit(s2)}, bytes: {lit(b64(third))}'
        rejected = [
            mutate(srv, 'Update', good + ', principal: "root"', request=key(20)),
            mutate(srv, 'Update', good + ', author: true', request=key(21)),
            mutate(srv, 'Update', good + ', path: "project/first.json"', request=key(22)),
            mutate(srv, 'Update', f'id: "demo", expected: {lit(s2)}, bytes: "project/first.json"', request=key(23)),
            mutate(srv, 'Update', f'id: "demo", expected: {lit(s2)}, bytes: "/etc/hosts"', request=key(24)),
            mutate(srv, 'Update', f'id: "demo", expected: {lit(s2)}, bytes: "AB=="', request=key(25)),
            mutate(srv, 'Update', f'id: "demo", expected: {lit(s2)}, bytes: {lit(b64(third)[:-1])}', request=key(26)),
            mutate(srv, 'Update', f'id: "demo", expected: {lit(s2)}, bytes: {lit(b64(b"{}"))}', request=key(27)),
            mutate(srv, 'Update', f'id: "demo", expected: {lit(snap("srv", 1))}, bytes: {lit(b64(third))}', request=key(28)),
            mutate(srv, 'Update', f'id: "ghost", expected: {lit(snap("ghost", 1))}, bytes: {lit(b64(third))}', request=key(29)),
            mutate(srv, 'Update', f'id: "demo", expected: "/etc/passwd", bytes: {lit(b64(third))}', request=key(30)),
            mutate(srv, 'Update', f'id: "../demo", expected: {lit(s2)}, bytes: {lit(b64(third))}', request=key(31)),
            mutate(srv, 'Update', good, request='0' * 32),
            mutate(srv, 'Update', good, request='abc'),
            mutate(srv, 'Update', good, request=key(32), reason=''),
            mutate(srv, 'Update', good, request=key(33), reason='   '),
            mutate(srv, 'Update', good, request=key(34), reason='bell\u0007'),
            mutate(srv, 'Update', good, request=key(35), reason='r' * 257),
            srv.gql(f'mutation {{ catalogUpdate({good}, request: {lit(key(36))}) {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogUpdate({good}, reason: "no key") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogUpdate({good}, request: {lit(key(37))}, request: {lit(key(37))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ a: catalogUpdate({good}, request: {lit(key(38))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogUpdate({good}, request: {lit(key(39))}, reason: "r") {{ bytes }} '
                    f'catalogUpdate({good}, request: {lit(key(40))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogUpdate({good}, request: {lit(key(41))}, reason: "r") {{ bytes }} catalogList {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogUpdate({good}, request: {lit(key(42))}, reason: "r") {{ bytes unknown }} }}'),
            srv.gql(f'mutation {{ catalogImport(items: [], request: {lit(key(43))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogImport(items: [{{id: "a1", bytes: {lit(b64(workflow("a1", "z")))}, extra: "x"}}], request: {lit(key(44))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogImport(items: [{{id: "a1"}}], request: {lit(key(45))}, reason: "r") {{ bytes }} }}'),
            srv.gql('mutation { catalogImport(items: [' + ', '.join(
                f'{{id: "m{i}", bytes: {lit(b64(workflow(f"m{i}", "z")))}}}' for i in range(9)) + f'], request: {lit(key(46))}, reason: "r") {{ bytes }} }}'),
            srv.gql('mutation { catalogImport(items: [' + ', '.join(
                f'{{id: "dup", bytes: {lit(b64(workflow("dup", "z")))}}}' for _ in range(2)) + f'], request: {lit(key(47))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogImport(items: [{{id: "good1", bytes: {lit(b64(workflow("good1", "z")))}}}, '
                    f'{{id: "bad1", bytes: "not source"}}], request: {lit(key(48))}, reason: "r") {{ bytes }} }}'),
            srv.gql(f'mutation {{ catalogImport(items: [{{id: "x", bytes: {lit(b64(first))}}}], request: {lit(key(49))}, reason: "r") {{ bytes }} }}', auth=[]),
            mutate(srv, 'Delete', f'id: "srv", expected: {lit(snap("srv", 1))}', request=key(50)),
            mutate(srv, 'Restore', f'id: "demo", expected: {lit(s2)}, target: {lit(s1)}, extra: "x"', request=key(51)),
            srv.request(f'mutation {{ catalogUpdate({good}, request: {lit(key(53))}, reason: "r") {{ bytes }} }}'.encode(),
                        ctype='application/graphql'),
        ]
        for response in rejected:
            denied(response)
        assert database_state(store) == after_update
        # Truncated or duplicated transport framing around a valid change.
        full = json.dumps({'query': f'mutation {{ catalogUpdate({good}, request: {lit(key(54))}, reason: "r") {{ bytes }} }}'}).encode()
        status, _ = srv.request(full[:-9], length=len(full), shutdown=True)
        assert status == 400, status
        status, _ = srv.request(full, length=['Content-Length: %d' % len(full)] * 2)
        assert status == 400, status
        status, _ = srv.request(full, auth=['Bearer ' + token, 'Bearer ' + token])
        assert status == 401, status
        status, _ = srv.request(full, auth=['Bearer ' + token[:-1] + ('0' if token[-1] != '0' else '1')])
        assert status == 401, status
        assert database_state(store) == after_update
        # A request principal supplied in the body or headers cannot change the committed caller.
        forged_item = f'items: [{{id: "forged", bytes: {lit(b64(workflow("forged", "f")))}}}]'
        forged = srv.request(json.dumps({'query': f'mutation {{ catalogImport({forged_item}, request: {lit(key(55))}, reason: "forged") {{ bytes }} }}',
                                         'principal': 'root', 'variables': {'principal': 'root'}}).encode(), extra=['X-Principal: root'])
        if forged[0] == 200 and not json.loads(forged[1]).get('errors'):
            assert json.loads(result_bytes(forged, 'catalogImport')) == cli('receipt', key(55))
            assert [row[0] for row in receipt_rows(store) if row[1] == bytes.fromhex(key(55))] == ['local']
        else:
            denied(forged)
        assert {row[0] for row in receipt_rows(store)} == {'local'}
        committed = database_state(store)
        # Pipelined requests execute only the first.
        def body(ident, text, n):
            payload = workflow(ident, text)
            return json.dumps({'query': f'mutation {{ catalogImport(items: [{{id: {lit(ident)}, bytes: {lit(b64(payload))}}}], request: {lit(key(n))}, reason: "pipe") {{ bytes }} }}'}).encode()
        one, two = body('pipe', 'one', 60), body('pipe2', 'two', 61)
        pipelined = srv.request(one, trailer=srv_request_bytes(srv, two))
        result_bytes(pipelined, 'catalogImport')
        assert cli_raw('export', 'pipe') == pipe_one
        cli_raw('export', 'pipe2', success=False)
        assert [r for r in receipt_rows(store) if r[2] == 'pipe'][0][0] == 'local' and len([r for r in receipt_rows(store) if r[2] == 'pipe']) == 1
        assert database_state(store) != committed
        # Deletion is its own grant.
        denied(mutate(srv, 'Delete', f'id: "srv", expected: {lit(snap("srv", 1))}', request=key(62)))
        cli('show', 'srv')

    # ---- Delete and restore, then restart ---------------------------------
    heads = {'demo': cli('show', 'demo')['snapshot'], 'srv': snap('srv', 1)}
    with server('delete', '--read', '--source', '--author', '--delete') as srv:
        deleted_raw = result_bytes(mutate(srv, 'Delete', f'id: "srv", expected: {lit(heads["srv"])}', request=key(70), reason='server delete'), 'catalogDelete')
        deleted = json.loads(deleted_raw)['snapshots'][0]
        assert deleted == snap('srv', 2) and json.loads(deleted_raw) == cli('receipt', key(70))
        cli_raw('export', 'srv', success=False)
        state = database_state(store)
        assert result_bytes(mutate(srv, 'Delete', f'id: "srv", expected: {lit(heads["srv"])}', request=key(70), reason='server delete'), 'catalogDelete') == deleted_raw
        denied(mutate(srv, 'Delete', f'id: "srv", expected: {lit(heads["srv"])}', request=key(71)))
        denied(mutate(srv, 'Delete', f'id: "srv", expected: {lit(deleted)}', request=key(72)))
        denied(mutate(srv, 'Delete', f'id: "demo", expected: {lit(snap("demo", 1))}', request=key(73)))
        denied(mutate(srv, 'Delete', f'id: "srv", expected: {lit(deleted)}, extra: 1', request=key(74)))
        assert database_state(store) == state
        restored_raw = result_bytes(mutate(srv, 'Restore', f'id: "srv", expected: {lit(deleted)}, target: {lit(snap("srv", 1))}', request=key(75), reason='server restore'), 'catalogRestore')
        restored = json.loads(restored_raw)
        assert restored['snapshots'] == [snap('srv', 3)] and restored == cli('receipt', key(75))
        assert cli_raw('export', 'srv') == served
        state = database_state(store)
        assert result_bytes(mutate(srv, 'Restore', f'id: "srv", expected: {lit(deleted)}, target: {lit(snap("srv", 1))}', request=key(75), reason='server restore'), 'catalogRestore') == restored_raw
        denied(mutate(srv, 'Restore', f'id: "srv", expected: {lit(deleted)}, target: {lit(snap("srv", 1))}', request=key(76)))
        assert database_state(store) == state
    assert {row[0] for row in receipt_rows(store)} == {'local'}

    # ---- Fresh process: compare with the CLI ------------------------------
    final = database_state(store)
    with server('restart', '--read', '--source') as srv:
        assert json.loads(result_bytes(srv.gql('{ catalogList { bytes } }'), 'catalogList')) == cli('list')
        for ident in ('demo', 'srv'):
            expected_bytes = cli_raw('export', ident)
            assert base64.b64decode(result_bytes(srv.gql(f'{{ catalogExport(id: {lit(ident)}) {{ bytes }} }}'), 'catalogExport'), validate=True) == expected_bytes
            assert json.loads(result_bytes(srv.gql(f'{{ catalogShow(id: {lit(ident)}) {{ bytes }} }}'), 'catalogShow')) == cli('show', ident)
            assert json.loads(result_bytes(srv.gql(f'{{ catalogVersions(id: {lit(ident)}) {{ bytes }} }}'), 'catalogVersions')) == cli('versions', ident)
            assert result_bytes(srv.gql(f'{{ catalogValidate(id: {lit(ident)}) {{ bytes }} }}'), 'catalogValidate') == cli_raw('validate', ident).decode().strip()
            assert result_bytes(srv.gql(f'{{ catalogInspect(id: {lit(ident)}) {{ bytes }} }}'), 'catalogInspect') == cli_raw('inspect', ident).decode().strip()
        assert base64.b64decode(result_bytes(srv.gql('{ catalogExport(id: "demo") { bytes } }'), 'catalogExport')) == second
        assert cli_raw('export', 'demo') == second
        assert json.loads(result_bytes(srv.gql(f'{{ catalogCompare(id: "demo", left: {lit(s1)}, right: {lit(s2)}) {{ bytes }} }}'), 'catalogCompare')) == cli('compare', 'demo', s1, s2)
        for n in (1, 10, 12, 70, 75):
            assert json.loads(result_bytes(srv.gql(f'{{ catalogReceipt(request: {lit(key(n))}) {{ bytes }} }}'), 'catalogReceipt')) == cli('receipt', key(n))
        denied(srv.gql('{ catalogExport(id: "big") { bytes } }'))
        assert database_state(store) == final


def srv_request_bytes(srv, body):
    """A complete second POST to append to a first one on the same connection."""
    head = (f'POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:{srv.port}\r\nAuthorization: Bearer {srv.token}\r\n'
            f'Content-Type: application/json\r\nContent-Length: {len(body)}\r\n\r\n')
    return head.encode() + body


if __name__ == '__main__':
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    run(sys.argv[1])
