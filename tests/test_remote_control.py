"""Compile the app's NIO server and drive its real HTTP and on-device control interfaces."""
import argparse
import base64
from contextlib import closing
import hashlib
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import select
import shutil
import socket
import subprocess
import tempfile
from test_source_updates import declaration

ROOT = Path(__file__).resolve().parents[1]
CHECKOUTS = Path(tempfile.gettempdir()) / 'ryuksign-packaging-build/SourcePackages/checkouts'
SERVER = ROOT / 'RyukSign/Backend/Server'


def exercise(binary, local_ip):
    with tempfile.TemporaryDirectory() as files, subprocess.Popen(
            [binary, files], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as proc:
        def reply():
            assert select.select([proc.stdout], [], [], 10)[0], 'fixture control timed out'
            return json.loads(proc.stdout.readline())

        def ui(command):
            proc.stdin.write(command + '\n')
            proc.stdin.flush()
            return reply()

        try:
            assert reply() == {'active': False}
            port = ui('start')['port']
            assert ui('port-policy') == {'configured': True, 'active': True}
            # A wildcard binding would exclude this independent listening socket.
            with socket.socket() as lan:
                lan.bind((local_ip, port))
                lan.listen()

            def http(method, route, status, token=None, body=None, spoof=False, extra=None):
                headers = {'Host': f'127.0.0.1:{port}', 'X-Forwarded-For': '127.0.0.1'}
                if token:
                    headers['Authorization'] = 'Bearer ' + token
                if isinstance(body, bytes):
                    headers['Content-Type'] = 'application/octet-stream'
                elif body is not None:
                    body = json.dumps(body)
                    headers['Content-Type'] = 'application/json'
                headers.update(extra or {})
                c = HTTPConnection('127.0.0.1', port, timeout=8,
                                   source_address=(local_ip, 0) if spoof else None)
                try:
                    c.request(method, '/api/v1/' + route, body=body, headers=headers)
                    r = c.getresponse()
                    assert r.status == status, f'{method} {route} expected {status}, got {r.status}'
                    assert r.getheader('Cache-Control') == 'no-store'
                    return json.loads(r.read())
                finally:
                    c.close()

            http('GET', 'status', 403, spoof=True)
            body = {'clientName': 'Browser', 'scope': 'read'}
            for host in ['127.0.0.1', 'localhost', '[::1]']:
                http('GET', 'status', 401, extra={'Host': f'{host.upper()}:{port}'})
                http('POST', 'pair/request', 403, body=body, extra={'Host': host})
            for host in [f'localhost:{port-1}', f'localhost:0{port}', f'user@localhost:{port}',
                         f'localhost.example:{port}', f'localhost:{port}, localhost:{port}']:
                http('POST', 'pair/request', 403, body=body, extra={'Host': host})
            for hosts in [[], [f'localhost:{port}'] * 2]:
                with socket.create_connection(('127.0.0.1', port), timeout=8) as conn:
                    msg = 'POST /api/v1/pair/request HTTP/1.1\r\n' + ''.join(f'Host: {h}\r\n' for h in hosts)
                    conn.sendall((msg + 'Content-Type: application/json\r\nContent-Length: 0\r\n\r\n').encode())
                    assert conn.makefile('rb').readline().split()[1] == b'403'
            assert not list(Path(files).iterdir())
            http('POST', 'pair/request', 403, body=body, extra={'Host': 'evil.example'})
            http('POST', 'pair/request', 403, body=body, extra={'Origin': 'https://evil.example'})
            http('POST', 'pair/request', 415, body=body, extra={'Content-Type': 'text/plain'})
            http('POST', 'pair/request', 415)
            assert ui('prompt') == {}

            def pair(name, scope, status=200):
                return http('POST', 'pair/request', status, body={'clientName': name, 'scope': scope})

            def redeem(p, status=200, secret=None):
                return http('POST', 'pair/redeem', status, body={
                    'pairingId': p['pairingId'], 'redemptionSecret': secret or p['redemptionSecret']})

            a = pair('Reader\n', 'read')
            b = pair('Signer', 'sign')
            assert ui('prompt') == {'pairingId': a['pairingId'], 'approvalCode': a['approvalCode'],
                                    'clientName': 'Reader', 'scope': 'read'}
            for field in ('id', 'name', 'scope', 'code', 'hash'):
                ui('alter ' + field)
                redeem(a, 403)
            ui('approve')
            redeem(b, 403)
            redeem(a, 403, 'wrong')
            read = redeem(a)['token']
            redeem(a, 403)
            ui('approve')
            sign = redeem(b)['token']
            admin_req = pair('Admin', 'admin')
            ui('approve')
            admin = redeem(admin_req)['token']
            assert len({read, sign, admin}) == 3
            payload = base64.b64decode(ui('store')['bytes'])
            rows = json.loads(payload)
            for row, token in zip(rows, [read, sign, admin]):
                assert set(row) == {'id', 'clientName', 'scope', 'createdAt', 'digest'}
                assert len(bytes.fromhex(token)) == 32 and token.encode() not in payload
                assert base64.b64decode(row['digest']) == hashlib.sha256(token.encode()).digest()

            modified = '00000000-0000-0000-0000-000000000003'
            signed_app = '00000000-0000-0000-0000-000000000004'
            app = '00000000-0000-0000-0000-000000000001'
            cert = '00000000-0000-0000-0000-000000000002'
            signing = f'apps/{app}/sign'
            http('GET', 'status', 401, 'x' + read)
            assert http('GET', 'status', 200, read)['scope'] == 'read'
            assert http('GET', 'apps', 200, read) == {'apps': [
                {'uuid': app, 'name': 'Example', 'bundleId': 'org.example.app', 'version': '1', 'signed': False},
                {'uuid': signed_app, 'name': 'Example', 'bundleId': 'org.example.app', 'version': '1', 'signed': True}]}
            assert http('GET', 'certificates', 200, read) == {'certificates': [
                {'uuid': cert, 'nickname': 'Fixture', 'revoked': False, 'expiration': '2033-05-18T03:33:20Z'}]}
            source = http('GET', 'sources', 200, read)['sources'][0]
            assert source == {'uuid': source['uuid'], 'name': 'Fixture source', 'url': 'https://example.org'}
            for method, path in [('GET', 'logs'), ('POST', 'status'), ('GET', signing), ('DELETE', 'certificates')]:
                http(method, path, 404, admin)
            for path in (signing, 'apps/import'):
                http('POST', path, 403, read, {})
            for token in (read, sign):
                for method, path in [('POST', 'sources'), ('DELETE', 'sources/' + source['uuid']),
                                     ('DELETE', 'apps/' + app), ('POST', f'apps/{app}/install')]:
                    http(method, path, 403, token)
            assert ui('effects')['operations'] == []
            assert ui('writes') == {'writes': 3, 'used': ['Reader']}

            def job(response, status):
                jid = response['jobId']
                value = http('GET', 'jobs/' + jid, 200, read)
                assert set(value) == {'jobId', 'status', 'result'} and value['status'] == status
                return value['result']

            job(http('POST', signing, 202, sign, {'certificateUuid': cert}), 'failed')
            assert job(http('POST', signing, 202, sign, {'signingOption': 'onlyModify'}), 'succeeded') == modified
            ui('capacity unknown')
            before = ui('collected')['bytes']
            assert before > 0
            fd = os.open(files, os.O_RDONLY)
            try:
                with closing(select.kqueue()) as queue:
                    queue.control([select.kevent(fd, filter=select.KQ_FILTER_VNODE, flags=select.KQ_EV_ADD,
                                                 fflags=select.KQ_NOTE_WRITE)], 0)
                    with socket.create_connection(('127.0.0.1', port), timeout=8) as conn:
                        conn.sendall((f'POST /api/v1/apps/import HTTP/1.1\r\nHost: localhost:{port}\r\n'
                                      f'Authorization: Bearer {sign}\r\nContent-Type: application/octet-stream\r\n'
                                      'Content-Length: 7\r\n\r\nunknown').encode())
                        assert conn.makefile('rb').readline().split()[1] == b'503'
                    assert not queue.control([], 1, 0), 'rejected upload touched the staging directory'
            finally:
                os.close(fd)
            assert ui('collected')['bytes'] == before, 'upload copied bytes before capacity admission'
            assert not list(Path(files).iterdir())
            ui('capacity 268435456')
            http('POST', 'apps/import', 507, sign, b'full')
            ui('capacity 9223372036854775807')
            job(http('POST', 'apps/import', 202, sign, b'a' * 40000), 'succeeded')
            assert ui('effects')['operations'] == ['gate:default:' + cert, 'gate:onlyModify:-', 'import:40000']
            for url in ['file:///private/file', 'https:///empty', 'ftp://example.org/x', 'https://example.org/x?token=secret']:
                http('POST', 'sources', 400, admin, {'url': url})
            url = 'https://example.org:443/secret-feed-token/repo.json'
            job(http('POST', 'sources', 202, admin, {'url': url}), 'succeeded')
            public = http('GET', 'sources', 200, read)['sources'][0]
            assert public['url'] == 'https://example.org'
            ui('hold-job')
            pending_job = http('POST', signing, 202, sign, {})
            def check_execution_busy():
                for action in ('install', 'deleteApp', 'deleteSource', 'submit'):
                    assert ui(f'execute {action} {signed_app}') == {'status': 409}, action
            check_execution_busy()
            http('DELETE', 'apps/' + app, 409, admin)
            http('DELETE', 'sources/' + public['uuid'], 409, admin)
            def partial_upload(token):
                c = HTTPConnection('127.0.0.1', port, timeout=8)
                c.putrequest('POST', '/api/v1/apps/import')
                for name, value in {'Authorization': 'Bearer ' + token, 'Content-Length': '1000000',
                                    'Content-Type': 'application/octet-stream'}.items():
                    c.putheader(name, value)
                c.endheaders()
                return c
            busy = partial_upload(sign)
            try:
                assert busy.getresponse().status == 409, 'busy upload must be rejected before sending body'
            finally:
                busy.close()
            ui('release-job')
            job(pending_job, 'failed')
            ui('revocation-failure on')
            http('DELETE', 'sources/' + public['uuid'], 500, admin)
            assert http('GET', 'sources', 200, read)['sources'] == [public]
            ui('revocation-failure off')
            http('DELETE', 'sources/' + public['uuid'], 200, admin)
            assert http('GET', 'sources', 200, read)['sources'] == []
            http('POST', f'apps/{app}/install', 409, admin)
            http('POST', f'apps/{modified}/install', 409, admin)
            ui('offload on')
            http('POST', f'apps/{signed_app}/install', 409, admin)
            ui('offload off')
            http('POST', f'apps/{signed_app}/install', 202, admin)
            http('POST', f'apps/{signed_app}/install', 409, admin)
            http('DELETE', 'apps/' + signed_app, 200, admin)
            http('POST', f'apps/{signed_app}/install', 404, admin)
            assert ui('effects')['operations'][-3:] == ['source:' + url, 'gate:default:' + cert, 'install:' + signed_app]
            ui('revoke Reader')
            http('GET', 'status', 401, read)
            http('GET', 'status', 200, sign)
            assert ui('writes')['writes'] == 4
            fd = os.open(files, os.O_RDONLY)
            try:
                with closing(select.kqueue()) as queue:
                    event = select.kevent(fd, filter=select.KQ_FILTER_VNODE, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR,
                                          fflags=select.KQ_NOTE_WRITE)
                    queue.control([event], 0)
                    uploading = partial_upload(sign)
                    try:
                        uploading.send(b'first chunk')
                        assert queue.control([], 1, 8), 'no upload staging event'
                        assert list(Path(files).glob('Remote-*.ipa'))
                        check_execution_busy()
                        ui('revoke Signer')
                        try:
                            assert uploading.sock.recv(1) == b'', 'revoked upload socket remained open'
                        except ConnectionResetError:
                            pass
                        assert not list(Path(files).glob('Remote-*.ipa'))
                        http('POST', 'apps/import', 202, admin, b'next')
                    finally:
                        uploading.close()
            finally:
                os.close(fd)
            ui('revoke-all')
            for token in (sign, admin):
                http('GET', 'status', 401, token)

            expired = pair('Late', 'read')
            ui('advance 120')
            ui('approve')
            redeem(expired, 403)
            expired = pair('Late exchange', 'admin')
            ui('approve')
            ui('advance 120')
            redeem(expired, 403)
            denied = pair('Denied', 'admin')
            ui('deny')
            redeem(denied, 403)
            approved = pair('Stopped', 'admin')
            ui('approve')
            pending = pair('Pending', 'read')
            ui('stop')
            assert ui('prompt') == {}
            # Rebind the exact same address+port, not another ephemeral socket.
            assert ui(f'start {port}') == {'port': port}
            redeem(approved, 403)
            redeem(pending, 403)
            for _ in range(5):
                pair('Queue', 'read')
            pair('Overflow', 'read', 429)
            ui('deny')
            pair('Rate', 'read', 429)
            ui('stop')
            with socket.socket() as freed:
                freed.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                freed.bind(('127.0.0.1', port))
                freed.listen()
        finally:
            proc.stdin.close()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise
            assert proc.returncode == 0, f'fixture exited {proc.returncode}'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--checkouts', type=Path, default=CHECKOUTS)
    parser.add_argument('--mutations', action='store_true')
    args = parser.parse_args()
    ips = re.findall(r'\binet ([\d.]+)', subprocess.check_output(['/sbin/ifconfig'], text=True))
    ip = next((i for i in ips if not i.startswith('127.')), None)
    assert ip, 'real non-loopback peer check needs a configured local IPv4 address'
    with tempfile.TemporaryDirectory() as tmp:
        package = Path(tmp)
        src = package / 'Sources/Check'
        src.mkdir(parents=True)
        for path in [*SERVER.glob('RemoteControl*.swift'), ROOT / 'RyukSign/Backend/GitHub/SourceURLPolicy.swift',
                     ROOT / 'tests/remote_control_fixture.swift']:
            shutil.copy(path, src)
        queue = (ROOT / 'RyukSign/Backend/Observable/InstallQueue.swift').read_text()
        (src / 'Queue.swift').write_text('import Foundation\nextension InstallQueue {\n' + declaration(queue, 'func enqueue(') + '\n}')
        nio = json.dumps(str((args.checkouts / 'swift-nio').resolve()))
        (package / 'Package.swift').write_text(f'''// swift-tools-version:5.9
import PackageDescription
let package = Package(name:"RemoteCheck", platforms:[.macOS(.v13)], dependencies:[.package(path:{nio}),.package(path:{json.dumps(str(ROOT/'ZIPFoundation'))})],
 targets:[.executableTarget(name:"Check",dependencies:[
 .product(name:"ZIPFoundation",package:"ZIPFoundation"), .product(name:"NIOCore",package:"swift-nio"), .product(name:"NIOPosix",package:"swift-nio"),
 .product(name:"NIOHTTP1",package:"swift-nio")])])
''')

        def run():
            subprocess.run(['xcrun', '--sdk', 'macosx', 'swift', 'build', '--quiet', '--package-path', tmp],
                           env=dict(os.environ, SWIFTCI_USE_LOCAL_DEPS='1'), check=True)
            exercise(package / '.build/debug/Check', ip)

        run()
        print('Loopback, pairing, persistence, revocation, library effects and ACL passed.', flush=True)
        if args.mutations:
            mutations = [
                ('RemoteControlServer', '["127.0.0.1", "::1", "::ffff:127.0.0.1"].contains(ip)',
                 'head.headers["host"] == ["127.0.0.1:\\(owner?.port ?? 0)"] || ip == "127.0.0.1"', 'GET status expected 403, got 401'),
                ('RemoteControlCoordinator', 'pairs.remove(at: i).prompt', 'pairs[i].prompt',
                 'POST pair/redeem expected 403, got 200'),
                ('RemoteControlServer', 'client.scope == required', 'client.scope == .read || client.scope == required',
                 'POST apps/00000000-0000-0000-0000-000000000001/sign expected 403, got 202'),
                ('RemoteControlServer', 'hosts[0].lowercased() == "\\($0):\\(port)"',
                 'hosts[0].lowercased() == $0 || hosts[0].lowercased() == "\\($0):\\(port)"',
                 'POST pair/request expected 403, got 200')]
            for owner, old, new, failure in mutations:
                path = src / (owner + '.swift')
                original = path.read_text()
                assert original.count(old) == 1
                path.write_text(original.replace(old, new))
                try:
                    run()
                except AssertionError as error:
                    if str(error) != failure:
                        raise
                    print('Mutation caught:', error, flush=True)
                else:
                    raise AssertionError('Mutation survived: ' + owner)
                finally:
                    path.write_text(original)


if __name__ == '__main__':
    main()
