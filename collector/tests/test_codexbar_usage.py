import importlib.util
import json
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('usage_collector', Path(__file__).parents[1] / 'wokintosh_agent.py')
agent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agent)


class CodexBarUsageTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.state = self.home / 'state'
        self.now = datetime(2026, 12, 14, 12, tzinfo=timezone.utc)

    def test_requires_explicit_sharing(self):
        with patch.object(agent, 'bounded_process_output') as run:
            self.assertEqual(agent.codexbar_usage(self.home, self.state, self.now)['status'], 'disabled')
            run.assert_not_called()

    def test_active_dashboard_reading_keeps_all_windows_and_strips_account_data(self):
        agent.atomic_json(self.state / 'codexbar-usage.json', {'enabled': True})
        source = {'schemaVersion': 1, 'providers': [{'enabled': True, 'id': 'claude', 'name': 'Claude',
            'updatedAt': self.now.isoformat(), 'identity': {'email': 'private@example.test'},
            'accounts': [{'label': 'DO NOT SHARE'}], 'cost': {'todayUSD': 10}, 'windows': [
                {'kind': 'session', 'label': 'Session', 'usedPercent': 10},
                {'kind': 'weekly', 'label': 'Weekly', 'remainingPercent': 0},
                {'kind': 'claude-weekly-fable', 'label': 'Fable only', 'remainingPercent': 42,
                 'resetAt': (self.now + timedelta(hours=8)).isoformat(), 'windowMinutes': 10080},
                {'kind': 'reset-only', 'label': 'Reset only', 'usedPercent': 0, 'usageKnown': False,
                 'resetAt': (self.now + timedelta(hours=3)).isoformat()},
            ]}]}
        with patch.object(agent, 'codexbar_executable', return_value='/fixture/CodexBarCLI'), \
                patch.object(agent, 'bounded_process_output', return_value=json.dumps(source).encode()):
            result = agent.codexbar_usage(self.home, self.state, self.now)
        provider, = result['providers']
        self.assertEqual([w['label'] for w in provider['windows']], ['5-hour', 'Weekly', 'Fable only', 'Reset only'])
        self.assertEqual([w['remaining'] for w in provider['windows']], [90, 0, 42, None])
        self.assertEqual(provider['windows'][2]['windowMinutes'], 10080)
        self.assertEqual(provider['observedAt'], self.now.timestamp())
        for forbidden in ['private@example.test', 'DO NOT SHARE', 'todayUSD']:
            self.assertNotIn(forbidden, json.dumps(result))

    def test_gui_cache_supplies_claude_only_if_private_and_current(self):
        agent.atomic_json(self.state / 'codexbar-usage.json', {'enabled': True})
        directory = self.home / 'Library/Application Support/CodexBar/CLIUsageCache'
        directory.mkdir(parents=True, mode=0o700)
        path = directory / 'usage.json'
        usage = {'updatedAt': (self.now - timedelta(minutes=5)).isoformat(),
            'primary': {'usedPercent': 0, 'isSyntheticPlaceholder': True},
            'secondary': {'usedPercent': 60, 'windowMinutes': 10080},
            'extraRateWindows': [{'id': 'opus-only', 'title': 'Opus only', 'window': {'usedPercent': 41}}]}
        agent.atomic_json(path, {'entries': [{'provider': 'claude', 'usage': usage}]})
        source = {'schemaVersion': 1, 'providers': [{'enabled': True, 'id': 'claude', 'name': 'Claude', 'error': 'PRIVATE'}]}
        with patch.object(agent.platform, 'system', return_value='Darwin'), \
                patch.object(agent, 'codexbar_executable', return_value='/fixture/CodexBarCLI'), \
                patch.object(agent, 'bounded_process_output', return_value=json.dumps(source).encode()):
            provider, = agent.codexbar_usage(self.home, self.state, self.now)['providers']
            self.assertFalse(provider['unavailable'])
            self.assertEqual([w['label'] for w in provider['windows']], ['Weekly', 'Opus only'])
            self.assertTrue(agent.codexbar_usage(self.home, self.state, self.now + timedelta(hours=1))['providers'][0]['unavailable'])
            path.chmod(0o644)
            self.assertTrue(agent.codexbar_usage(self.home, self.state, self.now)['providers'][0]['unavailable'])

    def test_antigravity_offline_activity_never_passes_as_quota(self):
        agent.atomic_json(self.state / 'codexbar-usage.json', {'enabled': True})
        directory = self.home / 'Library/Application Support/CodexBar/CLIUsageCache'
        directory.mkdir(parents=True, mode=0o700)
        cache = directory / 'usage.json'
        observed = self.now - timedelta(minutes=5)
        source = {'schemaVersion': 1, 'providers': [{'enabled': True, 'id': 'antigravity',
            'name': 'Antigravity', 'updatedAt': self.now.isoformat(), 'windows': [
                {'kind': 'antigravity-offline-conversations', 'label': 'Offline conversations', 'usedPercent': 0},
            ]}]}
        usage = {'updatedAt': observed.isoformat(), 'primary': {'usedPercent': 5}, 'extraRateWindows': []}
        for family, title, used in [('gemini', 'Gemini', 5), ('3p', 'Claude/GPT', 0)]:
            for suffix, interval, minutes in [('5h', '5-hour', 300), ('weekly', 'weekly', 10080)]:
                usage['extraRateWindows'].append({
                    'id': f'antigravity-quota-summary-{family}-{suffix}',
                    'title': f'{title} {interval}',
                    'window': {'usedPercent': used, 'windowMinutes': minutes},
                })
        with patch.object(agent.platform, 'system', return_value='Darwin'), \
                patch.object(agent, 'codexbar_executable', return_value='/fixture/CodexBarCLI'), \
                patch.object(agent, 'bounded_process_output', side_effect=lambda *_: json.dumps(source).encode()):
            provider, = agent.codexbar_usage(self.home, self.state, self.now)['providers']
            self.assertTrue(provider['unavailable'])
            self.assertEqual(provider['windows'], [])

            agent.atomic_json(cache, {'entries': [{'provider': 'antigravity', 'usage': usage}]})
            provider, = agent.codexbar_usage(self.home, self.state, self.now)['providers']
            self.assertFalse(provider['unavailable'])
            self.assertEqual(provider['observedAt'], observed.timestamp())
            self.assertEqual([w['label'] for w in provider['windows']], ['Gemini 5-hour', 'Gemini weekly'])

            for extra in usage['extraRateWindows']:
                extra['window']['usedPercent'] = 0
            agent.atomic_json(cache, {'entries': [{'provider': 'antigravity', 'usage': usage}]})
            provider, = agent.codexbar_usage(self.home, self.state, self.now)['providers']
            self.assertEqual(len(provider['windows']), 4)

            source['providers'][0]['windows'].append({
                'kind': 'antigravity-quota-summary-gemini-5h', 'label': 'Gemini 5-hour', 'remainingPercent': 62,
            })
            provider, = agent.codexbar_usage(self.home, self.state, self.now)['providers']
            self.assertEqual(provider['observedAt'], self.now.timestamp())
            window, = provider['windows']
            self.assertEqual(window['remaining'], 62)
