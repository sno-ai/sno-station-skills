#!/usr/bin/env python3
"""A loopback-only HTTP lost-acknowledgement fixture. No third-party dependencies."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def run(ledger_path, command):
    # Never overwrite evidence from a previous invocation.
    with Path(ledger_path).open('xb') as ledger:
        lock = threading.Lock()
        effects = 0

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                nonlocal effects
                if self.path != '/effect':
                    self.send_error(404)
                    return
                try:
                    length = int(self.headers['Content-Length'])
                except (TypeError, ValueError):
                    self.send_error(411)
                    return
                if not 0 <= length <= 1024 * 1024:
                    self.send_error(413)
                    return
                payload = self.rfile.read(length)
                if len(payload) != length:
                    return
                with lock:
                    ordinal = effects + 1
                    record = {'effect': ordinal,
                              'body_sha256': hashlib.sha256(payload).hexdigest()}
                    ledger.write((json.dumps(record) + '\n').encode())
                    ledger.flush()
                    os.fsync(ledger.fileno())
                    effects = ordinal
                if ordinal == 1:
                    # The write happened. The client receives no HTTP response at all.
                    self.close_connection = True
                    try:
                        self.connection.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass  # peer already disconnected; the recorded effect remains
                    return
                body = json.dumps({'recorded': True, 'effect': ordinal}).encode()
                self.send_response(200)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *_):
                pass

        with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
            # Wait for in-flight handlers before closing the ledger, even on child failure.
            server.daemon_threads = False
            thread = threading.Thread(target=server.serve_forever)
            thread.start()
            try:
                url = f'http://127.0.0.1:{server.server_port}/effect'
                result = subprocess.run(command, env={**os.environ, 'ACK_LOSS_URL': url},
                                        check=False)
            finally:
                server.shutdown()
                thread.join()
        # Read back persisted records rather than claiming a client exit proves the effect.
    records = [json.loads(line) for line in Path(ledger_path).read_text().splitlines()]
    print('ACK_LOSS_RECEIPT=' + json.dumps({'effects': len(records),
          'client_exit': result.returncode, 'ledger': str(ledger_path)}), flush=True)
    return result.returncode if result.returncode >= 0 else 128 - result.returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('ledger', help='new JSONL file; must not exist')
    parser.add_argument('command', nargs=argparse.REMAINDER, help='-- client [args...]')
    args = parser.parse_args()
    command = args.command
    if command and command[0] == '--':
        command = command[1:]
    if not command:
        parser.error('supply an explicit client command')
    try:
        return run(args.ledger, command)
    except OSError as exc:
        print(f'fixture failed: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    sys.exit(main())
