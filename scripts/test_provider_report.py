"""Run report checks on synthetic metadata only."""
from pathlib import Path
import runpy
import unittest


reporter = runpy.run_path(str(Path(__file__).with_name('provider-report.py')))


class ProviderReportTests(unittest.TestCase):
    def setUp(self):
        self.direct = dict(provider='deepseek', model='deepseek-flash', reportedModel='deepseek-flash',
                           firstInPair=False, scenario='draft', inputSHA256='abc', round=1, grade='pass')
        self.fireworks = dict(self.direct, provider='fireworks-ai', firstInPair=True,
                              model='accounts/fireworks/models/deepseek-v4p1-flash-1214',
                              reportedModel='deepseek-v4p1-flash-1214')

    def validate(self, samples, pairs=1):
        return reporter['validate']({'pairs': pairs, 'samples': samples}, None)

    def test_both_pinned_routes(self):
        for model in reporter['FIREWORKS']:
            for response in (model, model.split('/')[-1]):
                row = dict(self.fireworks, model=model, reportedModel=response)
                self.assertEqual(len(self.validate([row, self.direct])), 1)

    def test_refuse_incomplete_or_mismatched_samples(self):
        for change in ({'model': 'auto'}, {'reportedModel': 'another-version'}, {'inputSHA256': 'xyz'},
                       {'round': 2}, {'firstInPair': False}, {'scenario': 'different'}):
            with self.subTest(change=change), self.assertRaises(ValueError):
                self.validate([dict(self.fireworks, **change), self.direct])
        for samples in ([self.direct], [self.direct, self.direct], [self.fireworks, self.direct, self.fireworks]):
            with self.assertRaises(ValueError):
                self.validate(samples)

    def test_refuse_mixed_tiers(self):
        ultra = 'accounts/fireworks/routers/deepseek-v4p1-flash-1214-ultrafast'
        with self.assertRaisesRegex(ValueError, 'inconsistent model'):
            self.validate([self.direct, self.fireworks, dict(self.direct, round=2),
                           dict(self.fireworks, round=2, model=ultra, reportedModel=ultra)], pairs=2)


if __name__ == '__main__':
    unittest.main()
