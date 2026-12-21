"""Regression checks for saved reports. No app launch, input events or model requests."""
import hashlib
import json
from pathlib import Path
import runpy
import tempfile
import unittest


checker = runpy.run_path(str(Path(__file__).with_name('check-release.py')))


class ReportChecks(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.data = {
            'trial': 'game', 'executableSHA256': 'test', 'cancelled': False,
            'initialBoard': [2, 2] + [0] * 14, 'firstKeyMs': 15, 'lastObservationMs': 200,
            'passed': False, 'keys': 1,
            'turns': [{'model': 'test', 'requested': ['{"combo":"left up"}'],
                       'sent': 'L', 'board': [4, 2] + [0] * 14, 'blocked': True, 'elapsedMs': 200}],
        }

    def audit(self, trials=None):
        (self.folder / 'result.json').write_text(json.dumps(self.data))
        return checker['audit_game'](self.folder, 'test', trials)

    def test_valid_loss_and_copied_trial(self):
        seen = set()
        self.assertEqual(self.audit(seen), (False, 200, 1))
        with self.assertRaisesRegex(ValueError, 'duplicated'):
            self.audit(seen)

    def test_distinct_failures(self):
        for change in ({'cancelled': True}, {'executableSHA256': 'other'}, {'keys': 2},
                       {'passed': True}, {'firstKeyMs': 210}, {'initialBoard': [256] + [0] * 15}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                original = self.data
                self.data = {**original, **change}
                try:
                    self.audit()
                finally:
                    self.data = original

    def test_unrequested_or_wrongly_skipped_arrow(self):
        turn = self.data['turns'][0]
        turn['sent'] = 'R'
        with self.assertRaisesRegex(ValueError, 'match the model'):
            self.audit()
        turn['sent'] = 'L'
        turn['requested'] = ['{"combo":"left down"}']
        with self.assertRaisesRegex(ValueError, 'not blocked'):
            self.audit()

    def test_one_missed_turn(self):
        self.data['turns'].insert(0, {'model': 'test', 'requested': [], 'sent': ''})
        self.assertEqual(self.audit(), (False, 200, 1))
        self.data['turns'][0]['sent'] = 'L'
        with self.assertRaises(ValueError):
            self.audit()

    def test_pre_input_board_cannot_justify_cancellation(self):
        before = [2, 4, 2, 0, 8, 16, 4, 2, 16, 32, 64, 8, 32, 128, 32, 16]
        after = [2, 2, 4, 2, 8, 16, 4, 2, 16, 32, 64, 8, 32, 128, 32, 16]
        self.assertTrue(checker['blocked_on_board'](before, 'D'))
        self.assertFalse(checker['blocked_on_board'](after, 'D'))
        self.assertFalse(checker['blocked_on_board'](before, 'DR'))

    def test_screenshot_and_deadline(self):
        # Synthetic metadata only. The checker validates bounds and file consistency;
        # visual recognition is exercised separately by the Swift tests.
        image = b'\x89PNG\r\n\x1a\nfixture'
        path = self.folder / 'verified.png'
        path.write_bytes(image)
        self.data.update(keys=128, passed=True, verifiedMs=19999, lastObservationMs=19999,
                         verifiedImageSHA256=hashlib.sha256(image).hexdigest())
        self.data['turns'] = [dict(model='test', requested=['{"combo":"left up","repeat":16}'],
                                   sent='LU'*16, blocked=False, board=[64]*n + [2, 2] + [0]*(14-n),
                                   elapsedMs=n*1000) for n in range(1, 5)]
        last = self.data['turns'][-1]
        last.update(board=[256, 2, 2] + [0]*13, elapsedMs=19999)
        self.assertEqual(self.audit(), (True, 19999, 128))
        path.write_bytes(image + b'!')
        with self.assertRaisesRegex(ValueError, 'screenshot'):
            self.audit()
        path.write_bytes(image)
        last['elapsedMs'] = self.data['verifiedMs'] = self.data['lastObservationMs'] = 20000
        with self.assertRaisesRegex(ValueError, 'outcome'):
            self.audit()

    def test_fixture_signals(self):
        check = checker['check_fixture']
        released = 'state:0:0:0:false:true:0:0:released'
        check('interruptDrag', ['down', 'arrow', 'released', released])
        for events in (['down', 'released'], ['down', 'arrow', 'dropped'], ['arrow', 'down', 'released']):
            with self.assertRaises(ValueError):
                check('interruptDrag', events + [released])
        with self.assertRaises(ValueError):
            check('draft', ['state:0:0:0:true:false:0:1:Waiting'])


if __name__ == '__main__':
    unittest.main()
