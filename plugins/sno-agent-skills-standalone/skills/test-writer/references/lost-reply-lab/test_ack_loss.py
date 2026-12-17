#!/usr/bin/env python3
"""Real sockets, subprocesses and files: no mocked client or server."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from http.client import RemoteDisconnected
from urllib.request import Request, ProxyHandler, build_opener

HERE = Path(__file__).resolve().parent
PAYLOAD = b'{"operation":"write-once"}'


def client(mode):
    if mode == 'no-call':
        return 0
    opener = build_opener(ProxyHandler({}))
    for attempt in range(2 if mode == 'retry' else 1):
        try:
            with opener.open(Request(os.environ['ACK_LOSS_URL'], data=PAYLOAD,
                                     method='POST'), timeout=5) as response:
                result = json.load(response)
                print('ACKNOWLEDGED', result['effect'])
                return 0
        except RemoteDisconnected:
            print('OUTCOME_UNKNOWN', flush=True)
            if mode != 'retry':
                return 3
    return 3


class LostAcknowledgement(unittest.TestCase):
    def invoke(self, path, mode):
        return subprocess.run([sys.executable, str(HERE / 'ack_loss.py'), str(path),
                               '--', sys.executable, str(Path(__file__).resolve()),
                               '--client', mode], capture_output=True, text=True, timeout=15)

    def observe(self, mode, expected_count, expected_exit):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'effects.jsonl'
            proc = self.invoke(path, mode)
            self.assertEqual(proc.returncode, expected_exit, proc.stderr)
            records = [json.loads(line) for line in path.read_text().splitlines()]
            self.assertEqual(len(records), expected_count)
            self.assertEqual(records, [{'effect': i + 1,
                'body_sha256': hashlib.sha256(PAYLOAD).hexdigest()}
                for i in range(expected_count)])
            receipt = json.loads(next(line.split('=', 1)[1] for line in proc.stdout.splitlines()
                if line.startswith('ACK_LOSS_RECEIPT=')))
            self.assertEqual(receipt['effects'], expected_count)
            self.assertEqual(receipt['client_exit'], expected_exit)
            print(f'{mode}: {len(records)} persisted effects; client exit {proc.returncode}', flush=True)
            return proc.stdout

    def test_retry_can_report_success_after_two_effects(self):
        self.assertIn('ACKNOWLEDGED 2', self.observe('retry', 2, 0))

    def test_no_replay_preserves_one_effect_and_uncertainty(self):
        output = self.observe('reconcile', 1, 3)
        self.assertIn('OUTCOME_UNKNOWN', output)
        self.assertNotIn('ACKNOWLEDGED', output)

    def test_zero_effects_is_not_a_positive_execution_receipt(self):
        self.observe('no-call', 0, 0)

    def test_existing_ledger_is_not_overwritten(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'effects.jsonl'
            path.write_text('previous evidence\n')
            proc = self.invoke(path, 'retry')
            self.assertEqual(proc.returncode, 2)
            self.assertEqual(path.read_text(), 'previous evidence\n')
            self.assertNotIn('ACK_LOSS_RECEIPT=', proc.stdout)


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--client':
        sys.exit(client(sys.argv[2]))
    unittest.main(verbosity=2)
