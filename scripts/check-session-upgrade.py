"""Interoperability check against an older CLI. Only uses disposable fixtures."""
import json
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile


def roundtrip(old, new):
    with tempfile.TemporaryDirectory() as work:
        root = Path(work)
        group = secrets.token_hex(16)
        local = {name: [name, str(root/name), secrets.token_hex(32)] for name in ('alice','bob')}

        def run(binary, command, name, *args):
            return subprocess.check_output(
                [binary, command, *local[name], *args], text=True, cwd=root
            ).strip()

        for name in local:
            run(old, 'create', name)
        run(old, 'create-group', 'alice', group)
        run(old, 'keypackage', 'bob', 'package')
        invite = json.loads(run(old, 'add-member', 'alice', group, 'package'))
        (root/'welcome').write_bytes(bytes.fromhex(invite['welcome_hex']))
        run(old, 'join', 'bob', group, 'welcome')

        def send(src, sender, dst, receiver):
            body = ('Тест ' + secrets.token_hex(8)).encode()
            (root/'plain').write_bytes(body)
            run(src, 'encrypt', sender, group, 'plain', 'message')
            received = json.loads(run(dst, 'process', receiver, group, 'message'))
            if received.get('plaintext_hex') != body.hex():
                raise RuntimeError('Unexpected message after upgrade')

        send(old, 'alice', old, 'bob')
        send(old, 'bob', new, 'alice')
        send(new, 'alice', old, 'bob')
        send(new, 'bob', new, 'alice')
        send(new, 'alice', new, 'bob')
        print('PASS: existing session, mixed versions in both directions, both upgraded')


if __name__ == '__main__':
    roundtrip(*(str(Path(path).resolve()) for path in sys.argv[1:]))
