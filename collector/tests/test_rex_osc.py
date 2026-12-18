import importlib.util
import json
import os
import socket
import tempfile
import threading
import time
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('agent_rex', Path(__file__).parents[1] / 'wokintosh_agent.py')
agent = importlib.util.module_from_spec(spec)
spec.loader.exec_module(agent)

NOW = datetime(2026, 12, 1, 20, tzinfo=timezone.utc)
CLAUDE = '12345678-1234-4234-8234-123456789001'
CODEX = '12345678-1234-4234-8234-123456789002'
AGY = '12345678-1234-4234-8234-123456789003'
OTHER = '12345678-1234-4234-8234-123456789004'
SID = 'session:12345678-1234-4234-8234-123456789005'
BLOCK = 'block:12345678-1234-4234-8234-123456789006'
DOMAIN = 'linux:test-domain'
PID = 2020


def at(delta=0):
    return agent.stamp(NOW + timedelta(seconds=delta))


def status(state, *, app='claude-code', identity=None, pid=PID, delta=-1, **extra):
    value = {'app': app, 'state': state, 'updated_at': at(delta),
             'owner': {'pid': pid}, 'msg': 'NEVER EXPORT THIS', **extra}
    if identity is not None:
        value['id'] = identity
    return value


class RexTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.state = self.home / 'state'
        self.state.mkdir(mode=0o700)
        self.enable = self.state / 'rex-osc-7501'
        self.enable.write_text('enabled\n')
        self.enable.chmod(0o600)
        self.records = []
        self.foreground = PID
        self.available = True
        self.proc = ('100', DOMAIN)
        self.block = BLOCK
        self.window = 'window:12345678-1234-4234-8234-123456789007'
        self.other_pane = None
        self.addCleanup(patch.stopall)

    def start_fixture(self):
        patch.object(agent, 'rex_json', create=True, side_effect=self.rex_json).start()
        patch.object(agent, 'claude_process_identity', side_effect=lambda *args: self.proc).start()
        patch.object(agent, 'linux_process_started_at', create=True, return_value=NOW-timedelta(hours=3)).start()
        patch.object(agent.platform, 'system', return_value='Linux').start()
        patch.object(agent, 'rex_pi_channel_directory', return_value=None).start()

    def rex_json(self, command, deadline):
        if not self.available:
            return None
        if command == ['ls', '--json']:
            return {'sessions': [{'session_id': SID}]}
        if command == ['block', 'ls', '-s', SID, '--json']:
            panes = [{'block_id': self.block, 'window_id': self.window, 'creator_name': 'com.superlogical.terminal'}]
            if self.other_pane:
                panes.append(self.other_pane)
            return {'blocks': panes}
        if command == ['block', 'call', '-b', BLOCK, 'program_status']:
            return {'records': self.records}
        if self.other_pane and command == ['block', 'call', '-b', self.other_pane['block_id'], 'program_status']:
            return {'records': []}
        if command == ['block', 'call', '-b', BLOCK, 'process']:
            return {'foreground': {'pid': self.foreground, 'user_id': os.getuid()}, 'ancestors': []}
        self.fail(f'unexpected Rex call: {command}')

    def hook(self, provider, identity, event='Stop', seconds=-10, **fields):
        agent.ingest_hook(provider, {'session_id': identity, 'hook_event_name': event,
                                     'cwd': '/fixture/same-project', **fields},
                          self.home, self.state, NOW + timedelta(seconds=seconds))

    def claude_registry(self, identity):
        path = self.home / '.claude' / 'sessions' / f'{PID}.json'
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({'sessionId': identity, 'pid': PID, 'kind': 'interactive',
                                    'procStart': '100', 'pidDomain': DOMAIN}))

    def snapshot(self, second=0):
        result = agent.make_snapshot(self.home, self.state, NOW + timedelta(seconds=second))
        self.assertEqual(result['schemaVersion'], 1)
        self.assertNotIn('NEVER EXPORT THIS', json.dumps(result))
        self.assertNotIn(BLOCK, json.dumps(result))
        return {row['id']: row for row in result['sessions']}

    def test_explicit_launch_lookup_is_scoped_to_a_live_exact_match(self):
        self.hook('claude', CLAUDE)
        self.hook('claude', OTHER)
        self.claude_registry(CLAUDE)
        self.records = [status('working')]
        self.start_fixture()
        self.assertEqual(agent.make_snapshot(self.home, self.state, NOW, rex_lookup=('claude', CLAUDE)),
                         {'sessionID': SID, 'blockID': BLOCK, 'foregroundPID': PID})
        self.assertIsNone(agent.make_snapshot(self.home, self.state, NOW, rex_lookup=('claude', OTHER)))
        self.foreground = PID + 1
        self.assertIsNone(agent.make_snapshot(self.home, self.state, NOW, rex_lookup=('claude', CLAUDE)))

    def pi_panes(self):
        self.start_fixture()
        second = 'block:12345678-1234-4234-8234-123456789008'
        self.pi_selected = {BLOCK: (OTHER, -10), second: (AGY, -10)}
        self.pi_records = {BLOCK: [status('idle', app='pi', owner={'pid': PID, 'name': 'node'})],
                           second: [status('working', app='pi', owner={'pid': PID + 1, 'name': 'node'})]}
        self.other_pane = {'block_id': second, 'window_id': self.window,
                           'creator_name': 'com.superlogical.terminal'}
        self.pi_foreground = {'pid': PID, 'user_id': os.getuid(), 'argv0': 'pi', 'name': 'node'}

        def call(command, deadline):
            if command[:3] != ['block', 'call', '-b'] or command[3] not in self.pi_selected:
                return self.rex_json(command, deadline)
            block, method = command[3:]
            pid = PID if block == BLOCK else PID + 1
            if method == 'process':
                return {'foreground': dict(self.pi_foreground, pid=pid)}
            if method == 'program_status':
                return {'records': self.pi_records[block]}
            if method == 'program_resume_records':
                identity, delta = self.pi_selected[block]
                return {'records': [{'program': 'pi', 'owner': {'pid': pid, 'name': 'node'},
                                     'reported_at': at(delta), 'cwd': '/fixture/same-project',
                                     'command': ['pi', '--session', identity, '-e', 'NEVER EXPORT THIS']}]}
            self.fail(f'unexpected Pi Rex call: {command}')

        agent.rex_json.side_effect = call
        return second

    def test_pi_uses_live_selected_session_for_distinct_panes_and_status(self):
        second = self.pi_panes()
        self.assertEqual({key: row['state'] for key, row in self.snapshot().items()},
                         {OTHER: 'idle', AGY: 'working'})
        self.assertEqual(agent.make_snapshot(self.home, self.state, NOW, rex_lookup=('pi', AGY))['blockID'],
                         second)

        owner = {'pid': PID, 'name': 'node'}
        self.pi_records[BLOCK] = [status('blocked', app='pi', owner=owner, kind='permission', delta=1)]
        waiting = self.snapshot(2)[OTHER]
        self.assertEqual((waiting['state'], waiting['activity']), ('needsAttention', 'Needs permission'))
        self.pi_records[BLOCK] = [status('done', app='pi', owner=owner, delta=3)]
        self.assertEqual(self.snapshot(4)[OTHER]['state'], 'finished')

        # A resumed session in the same process must not inherit its prior completion.
        self.pi_selected[BLOCK] = (CODEX, 3)
        self.pi_records[BLOCK] = [status('done', app='pi', owner=owner, delta=3.1)]
        rows = self.snapshot(5)
        self.assertNotIn(OTHER, rows)
        self.assertEqual(rows[CODEX]['state'], 'unknown')
        self.pi_records[BLOCK] = [status('idle', app='pi', owner=owner, delta=5)]
        self.assertEqual(self.snapshot(6)[CODEX]['state'], 'idle')

        self.pi_selected[BLOCK] = (AGY, 5)
        self.assertNotIn(AGY, self.snapshot(7))

    def test_pi_rejects_old_bindings_and_rechecks_selection_before_opening(self):
        self.pi_panes()
        self.pi_selected[BLOCK] = (OTHER, -4 * 3600)
        self.assertNotIn(OTHER, self.snapshot())
        self.pi_selected[BLOCK] = (OTHER, -10)
        self.pi_records[BLOCK][0]['owner']['name'] = 'stale-process'
        self.assertNotIn(OTHER, self.snapshot())
        self.pi_records[BLOCK][0]['owner']['name'] = 'node'
        host = '12345678-1234-4234-8234-123456789010'
        (self.state / 'host-id').write_text(host)
        args = (self.home, self.state, NOW, 'pi', OTHER, host)
        self.assertEqual(agent.verified_rex_pane(*args), (self.window, BLOCK))
        snapshot = agent.make_snapshot

        def switch(*args, **kwargs):
            result = snapshot(*args, **kwargs)
            self.pi_selected[BLOCK] = (CODEX, -1)
            return result

        with patch.object(agent, 'make_snapshot', side_effect=switch):
            self.assertIsNone(agent.verified_rex_pane(*args))

    def test_pi_channel_checks_both_sides_of_status_and_drops_previous_generation(self):
        second = self.pi_panes()
        agent.rex_pi_channel_directory.return_value = self.home
        active = {BLOCK: (OTHER, 11, -1), second: (AGY, 12, -2)}
        hello = []
        quiet = False

        def read_channel(directory, session_id, block_id, pid, process, deadline):
            hello.append(block_id)
            identity, inode, seconds = active[block_id]
            return identity, 'fixture-boot', (1, inode, int((NOW.timestamp() + seconds) * 1e9)), quiet

        owner = {'pid': PID, 'name': 'node'}
        self.pi_records[BLOCK] = [status('idle', app='pi', owner=owner, delta=-1.015)]
        with patch.object(agent, 'rex_pi_hello', side_effect=read_channel):
            rows = self.snapshot()
            self.assertEqual(rows[OTHER]['state'], 'idle')
            self.assertEqual(hello, [BLOCK, BLOCK, second, second])
            active[BLOCK] = (CODEX, 13, -0.99)
            self.assertEqual(self.snapshot(1)[CODEX]['state'], 'unknown')
            self.assertEqual(self.snapshot(2)[CODEX]['state'], 'unknown')
            quiet = True
            self.assertEqual(self.snapshot(2)[CODEX]['state'], 'idle')
            self.pi_records[BLOCK] = [status('working', app='pi', owner=owner, delta=1)]
            self.assertEqual(self.snapshot(2)[CODEX]['state'], 'working')

            rex_call = agent.rex_json.side_effect

            def switch_during_status(command, deadline):
                if command == ['block', 'call', '-b', BLOCK, 'program_status'] and hello and hello[-1] == BLOCK:
                    active[BLOCK] = (OTHER, 14, 2)
                return rex_call(command, deadline)

            hello.clear()
            agent.rex_json.side_effect = switch_during_status
            self.assertEqual(set(self.snapshot(3)), {AGY})

    @unittest.skipUnless(hasattr(socket, 'SO_PEERCRED'), 'Linux peer credentials required')
    def test_pi_hello_uses_private_local_process_channel(self):
        uid, pid = os.getuid(), os.getpid()
        start, domain = agent.claude_process_identity(pid, 0.1)
        directory = self.home / 'pi'
        directory.mkdir(mode=0o700)
        path = directory / f'p{pid}-{start}.sock'
        binding = {'session': SID, 'block': BLOCK, 'pid': pid, 'start': start,
                   'native_session': OTHER, 'channel_pid': pid, 'channel_start': start,
                   'session_file': 'NEVER EXPORT THIS'}
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
            server.bind(str(path))
            path.chmod(0o600)
            server.listen(1)
            received = []

            def reply(body):
                server.settimeout(2)
                with server.accept()[0] as client:
                    received.append(json.loads(client.recv(1024)))
                    client.sendall(json.dumps(body).encode() + b'\n')

            def hello_for(body):
                thread = threading.Thread(target=reply, args=(body,))
                thread.start()
                result = agent.rex_pi_hello(directory, SID, BLOCK, pid, (start, domain), time.monotonic() + 1)
                thread.join(3)
                self.assertEqual(received[-1], {'version': 1, 'op': 'hello'})
                return result

            success = {'binding': binding, 'working': False, 'blocked': False, 'sender_kinds': ['agent', 'account']}
            hello = hello_for(success)
            self.assertEqual(hello[0], OTHER)
            self.assertEqual(hello[2][1], path.stat().st_ino)
            self.assertTrue(hello[3])
            self.assertIsNone(hello_for(dict(success, working=0)))
            self.assertIsNone(hello_for(dict(success, blocked=None)))
            self.assertIsNone(hello_for(dict(success, status='refused', error='Pi not ready')))
            path.chmod(0o644)
            self.assertIsNone(agent.rex_pi_hello(directory, SID, BLOCK, pid, (start, domain), time.monotonic() + 1))

    def test_mobile_tab_requires_the_published_host_and_one_pane(self):
        self.hook('claude', CLAUDE)
        self.claude_registry(CLAUDE)
        self.records = [status('working')]
        self.start_fixture()
        (self.state / 'host-id').write_text(OTHER)
        args = (self.home, self.state, NOW, 'claude', CLAUDE)
        self.assertIsNone(agent.mobile_rex_tab(*args, CODEX))
        self.assertEqual(agent.mobile_rex_tab(*args, OTHER), self.window)
        self.other_pane = {'block_id': 'block:12345678-1234-4234-8234-123456789008',
                           'window_id': self.window, 'creator_name': 'com.superlogical.terminal'}
        self.assertIsNone(agent.mobile_rex_tab(*args, OTHER))

    def test_unread_targets_only_the_verified_mac_client_and_exact_pane(self):
        self.hook('claude', CLAUDE)
        self.claude_registry(CLAUDE)
        self.records = [status('working')]
        self.start_fixture()
        (self.state / 'host-id').write_text(OTHER)
        self.other_pane = {'block_id': 'block:12345678-1234-4234-8234-123456789008',
                           'window_id': self.window, 'creator_name': 'com.superlogical.terminal'}
        client_id = 'client:12345678-1234-4234-8234-123456789009'
        mac = {'client_id': client_id, 'info': {'kind': 'app', 'platform': 'macos', 'label': 'Fleet Mac'}}
        ios = {'client_id': client_id.replace('009', '010'), 'info': dict(mac['info'], platform='ios')}
        clients = [mac, ios]
        original = agent.rex_json.side_effect
        agent.rex_json.side_effect = lambda command, deadline: (
            {'clients': clients} if command == ['client', 'ls', '--json'] else original(command, deadline))
        args = (self.home, self.state, NOW, 'claude', CLAUDE)
        with patch.object(agent, 'rex_output', return_value=b'') as send:
            for unread in (True, False):
                self.assertTrue(agent.set_rex_unread(*args, OTHER, 'Fleet Mac', unread))
                send.assert_called_once()
                self.assertEqual(send.call_args.args[0], ['-C', client_id, 'do', 'client.tab.unread',
                    'window_id=' + self.window, 'block_id=' + BLOCK, 'unread=' + str(unread).lower()])
                send.reset_mock()
            self.assertFalse(agent.set_rex_unread(*args, CODEX, 'Fleet Mac', True))
            self.foreground = PID + 1
            self.assertFalse(agent.set_rex_unread(*args, OTHER, 'Fleet Mac', True))
            self.foreground = PID
            clients.append(dict(mac, client_id=client_id.replace('009', '011')))
            self.assertFalse(agent.set_rex_unread(*args, OTHER, 'Fleet Mac', True))
            send.assert_not_called()

    def test_terminal_work_from_the_just_finished_turn_cannot_hide_monitoring(self):
        self.hook('claude', CLAUDE, seconds=-5,
                  background_tasks=[{'id': 'watch', 'type': 'monitor', 'status': 'running'}])
        self.claude_registry(CLAUDE)
        self.records = [status('working', delta=-4.94)]
        self.start_fixture()
        monitoring = self.snapshot()[CLAUDE]
        self.assertEqual(monitoring['background']['foregroundState'], 'finished')
        self.assertEqual(monitoring['state'], 'idle')
        self.records = [status('working', delta=-1)]
        self.assertEqual(self.snapshot()[CLAUDE]['state'], 'working')

    def test_default_discovery_accepts_running_rex_on_linux(self):
        self.hook('claude', CLAUDE)
        self.claude_registry(CLAUDE)
        self.records = [status('working')]
        self.start_fixture()
        self.enable.unlink()
        with patch.object(agent.Path, 'home', return_value=self.home):
            self.assertEqual(self.snapshot()[CLAUDE]['state'], 'working')

    def test_mac_claude_uses_process_start_and_keeps_provenance_diagnostic_only(self):
        self.hook('claude', CLAUDE)
        self.claude_registry(CLAUDE)
        registry = self.home / '.claude' / 'sessions' / f'{PID}.json'
        record = json.loads(registry.read_text())
        token = 'Tue Dec  1 18:00:00 2026'
        record.update(procStart=token, pidDomain='darwin')
        registry.write_text(json.dumps(record))
        self.records = [status('working')]
        self.start_fixture()
        self.proc = (token, 'darwin')
        with patch.object(agent.platform, 'system', return_value='Darwin'):
            self.assertEqual(self.snapshot()[CLAUDE]['state'], 'working')
            report = agent.make_snapshot(self.home, self.state, NOW, diagnostics=True)
        self.assertEqual(report['diagnostics']['sessions'][0]['statusSource'], 'osc7501ViaRex')
        self.assertEqual(report['diagnostics']['sessions'][0]['rexMatch'], 'claudeRegistry')
        self.assertNotIn('statusSource', report['sessions'][0])
        self.assertNotIn('diagnostics', agent.make_snapshot(self.home, self.state, NOW))

    def test_codex_rollout_selects_only_an_exact_open_session_and_rejects_two(self):
        self.hook('codex', CODEX, 'SessionStart', seconds=-20)
        self.hook('codex', OTHER, 'SessionStart', seconds=-20)
        self.records = [status('working', app='codex')]
        self.start_fixture()
        paths = []
        for identity in (CODEX, OTHER):
            path = self.home / '.codex' / 'sessions' / f'rollout-2026-12-01T11-00-00-{identity}.jsonl'
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps({'type':'session_meta','timestamp':at(-100),
                            'payload':{'id':identity,'cwd':'/fixture/same-project'}})+'\n')
            os.utime(path, ((NOW-timedelta(seconds=1)).timestamp(),)*2)
            paths.append(str(path))
        # A retained duplicate of the same thread must not hide the open path.
        older = Path(paths[0]).with_name(f'rollout-2026-11-30T11-00-00-{CODEX}.jsonl')
        older.write_bytes(Path(paths[0]).read_bytes())
        os.utime(older, ((NOW-timedelta(seconds=60)).timestamp(),)*2)
        with patch.object(agent, 'rex_codex_rollouts', return_value={paths[0]}):
            first = agent.make_snapshot(self.home, self.state, NOW, diagnostics=True)
            evidence = next(x for x in first['diagnostics']['sessions'] if x['id'] == CODEX)
            self.assertEqual(evidence['rexMatch'], 'codexOpenRollout')
            self.assertEqual(evidence['rexUseReason'], 'awaitingFreshStatus')
            self.assertNotEqual(next(x for x in first['sessions'] if x['id'] == CODEX)['state'], 'working')
            self.records = [status('working', app='codex', delta=1)]
            rows = self.snapshot(2)
        self.assertEqual(rows[CODEX]['state'], 'working')
        self.assertNotEqual(rows[OTHER]['state'], 'working')
        with patch.object(agent, 'rex_codex_rollouts', return_value=set(paths)):
            self.assertNotEqual(self.snapshot(3)[CODEX]['state'], 'working')

    def test_hook_can_bind_through_codex_child_without_terminal_environment(self):
        self.start_fixture()
        with patch.dict(agent.os.environ, {}, clear=True), \
                patch.object(agent, 'rex_executable', return_value='/fixture/rex'), \
                patch.object(agent.os, 'getppid', return_value=2122), \
                patch.object(agent, 'rex_process_graph', return_value={
                    2122: (2121, 'sh'), 2121: (PID, 'codex'), PID: (1999, 'codex'), 1999: (1, 'bash')}):
            self.hook('codex', CODEX, 'SessionStart', seconds=-20)
        self.records = [status('working', app='codex')]
        self.assertEqual(self.snapshot()[CODEX]['state'], 'working')

    def test_codex_permission_hook_uses_working_until_exact_terminal_confirmation(self):
        self.start_fixture()
        with patch.object(agent, 'rex_hook_binding', return_value={
                'block': BLOCK, 'pid': PID, 'start': '100', 'domain': DOMAIN}):
            self.hook('codex', CODEX, 'SessionStart', -20)
            self.hook('codex', CODEX, 'PermissionRequest', -5)
        self.hook('codex', OTHER, 'PermissionRequest', -5)

        # The terminal can stay Working throughout automatic review.
        self.records = [status('working', app='codex', delta=-6)]
        self.assertEqual(self.snapshot()[CODEX]['state'], 'working')

        # A record from before the current tool request cannot revive an old prompt.
        self.records = [status('blocked', app='codex', kind='permission', delta=-6)]
        self.assertEqual(self.snapshot()[CODEX]['state'], 'working')

        self.records = [status('blocked', app='codex', kind='permission', delta=1)]
        for second in (2, 3):
            rows = self.snapshot(second)
            self.assertEqual((rows[CODEX]['state'], rows[CODEX]['activity'], rows[CODEX]['updatedAt']),
                             ('needsAttention', 'Approval needed', at(1)))
            self.assertEqual(rows[OTHER]['state'], 'working')

        self.records = [status('working', app='codex', delta=4)]
        self.assertEqual(self.snapshot(5)[CODEX]['state'], 'working')
        self.hook('codex', CODEX, 'Stop', 6)
        self.assertEqual(self.snapshot(7)[CODEX]['state'], 'finished')

    def test_rex_matches_claude_by_live_identity_and_respects_fallback(self):
        self.hook('claude', CLAUDE)
        self.hook('claude', OTHER)
        self.claude_registry(CLAUDE)
        self.records = [status('blocked', kind='permission')]
        self.start_fixture()
        rows = self.snapshot()
        self.assertEqual(rows[CLAUDE]['state'], 'needsAttention')
        self.assertEqual(rows[CLAUDE]['activity'], 'Needs permission')
        self.assertEqual(rows[CLAUDE]['updatedAt'], at(-1))
        self.assertEqual(rows[OTHER]['state'], 'finished')
        self.proc = ('101', DOMAIN)  # PID was reused.
        self.assertEqual(self.snapshot()[CLAUDE]['state'], 'finished')
        self.proc = ('100', DOMAIN)
        self.available = False
        self.assertEqual(self.snapshot()[CLAUDE]['state'], 'finished')

    def test_named_records_stay_on_parent_and_use_provider_helper_classification(self):
        self.hook('claude', CLAUDE, seconds=-40)
        self.hook('claude', OTHER, seconds=-30)
        self.hook('claude', CLAUDE, 'SubagentStart', -8, agent_id='fixture-helper')
        self.claude_registry(CLAUDE)
        self.records = [status('done'), status('blocked', identity='fixture-helper', kind='question'),
                        status('working', identity='build/chunk', title='NEVER EXPORT THIS'),
                        status('working', identity='elsewhere', pid=999)]
        self.start_fixture()
        rows = self.snapshot()
        parent = rows[CLAUDE]
        self.assertEqual(parent['state'], 'needsAttention')
        self.assertFalse(rows[OTHER]['isHelper'])
        tasks = {task['id']: task for task in parent['background']['tasks']}
        self.assertEqual(tasks['fixture-helper']['kind'], 'subagent')
        self.assertEqual(tasks['fixture-helper']['status'], 'needsAttention')
        self.assertEqual(len(tasks), 2)
        self.assertEqual({task['kind'] for task in tasks.values()}, {'subagent', 'other'})
        self.assertTrue(all('elsewhere' not in task['label'] for task in tasks.values()))
        self.records = [status('done')]
        self.assertFalse(any(task['kind'] == 'other' for task in
                             self.snapshot()[CLAUDE].get('background', {}).get('tasks', [])))

    def test_old_or_unowned_record_cannot_override_hooks(self):
        self.hook('claude', CLAUDE, 'PermissionRequest')
        self.claude_registry(CLAUDE)
        self.start_fixture()
        for record, foreground in [
                (status('working', delta=-30), PID),
                (status('done', delta=60), PID),
                (status('done'), 345),
                (status('done', app='not-the-provider'), PID)]:
            self.records, self.foreground = [record], foreground
            self.assertEqual(self.snapshot()[CLAUDE]['state'], 'needsAttention')

    def test_no_implicit_polls_when_pilot_disabled(self):
        self.hook('claude', CLAUDE)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        with patch.object(agent, 'rex_json', create=True, side_effect=AssertionError('Rex should be off')):
            self.enable.write_text('disabled\n')
            self.assertEqual(self.snapshot()[CLAUDE]['state'], 'finished')

    def test_codex_uses_exact_hook_process_binding_and_rejects_conflict(self):
        self.start_fixture()
        self.records = [status('working', app='codex')]
        with patch.object(agent, 'rex_hook_binding', create=True, return_value={'block': BLOCK, 'pid': PID,
                              'start': '100', 'domain': DOMAIN}):
            self.hook('codex', CODEX, 'SessionStart', seconds=-20)
        self.assertEqual(self.snapshot()[CODEX]['state'], 'working')
        with patch.object(agent, 'rex_hook_binding', create=True, return_value={'block': BLOCK, 'pid': PID,
                              'start': '100', 'domain': DOMAIN}):
            self.hook('codex', OTHER, 'SessionStart', seconds=-15)
        rows = self.snapshot()
        self.assertNotEqual(rows[CODEX]['state'], 'working')
        self.assertNotEqual(rows[OTHER]['state'], 'working')

    def test_codex_thread_switch_cannot_reuse_previous_thread_status(self):
        self.start_fixture()
        self.hook('codex', OTHER, 'SessionStart', seconds=-40)
        binding = {'block': BLOCK, 'pid': PID, 'start': '100', 'domain': DOMAIN}
        with patch.object(agent, 'rex_hook_binding', return_value=binding):
            self.hook('codex', CODEX, 'SessionStart', seconds=-20)
            self.hook('codex', CODEX, 'SessionEnd', seconds=-6)
            self.hook('codex', OTHER, 'SessionStart', seconds=-5)
        self.records = [status('blocked', app='codex', delta=-10)]
        self.assertNotEqual(self.snapshot()[OTHER]['state'], 'needsAttention')
        self.records = [status('blocked', app='codex', delta=-3)]
        self.assertEqual(self.snapshot(1)[OTHER]['state'], 'needsAttention')

    def test_working_done_cycle_can_complete_again_without_new_hook(self):
        self.hook('claude', CLAUDE, seconds=-40)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        self.records = [status('done', delta=-10)]
        self.assertEqual(self.snapshot()[CLAUDE]['updatedAt'], at(-40))
        self.records = [status('working', delta=1)]
        self.assertEqual(self.snapshot(2)[CLAUDE]['state'], 'working')
        self.records = [status('done', delta=3)]
        self.assertEqual(self.snapshot(4)[CLAUDE]['updatedAt'], at(3))
        self.assertEqual(self.snapshot(5)[CLAUDE]['updatedAt'], at(3))

    def test_observed_child_completes_without_losing_run_identity(self):
        self.hook('claude', CLAUDE, seconds=-40)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        self.records = [status('done'), status('working', identity='build/chunk')]
        first = self.snapshot()[CLAUDE]
        self.assertEqual(first['state'], 'working')
        self.records[1] = status('blocked', identity='build/chunk', delta=1)
        blocked = self.snapshot(2)[CLAUDE]
        self.assertEqual(blocked['state'], 'needsAttention')
        self.assertEqual(first['background']['tasks'][0]['startedAt'],
                         blocked['background']['tasks'][0]['startedAt'])
        self.records[1] = status('done', identity='build/chunk', delta=3)
        done = self.snapshot(4)[CLAUDE]
        self.assertEqual(done['background']['tasks'][0]['status'], 'completed')
        self.assertEqual(done['state'], 'finished')
        self.assertEqual(done['updatedAt'], at(3))

    def test_rebinding_claude_requires_a_new_terminal_report(self):
        self.hook('claude', CLAUDE, seconds=-50)
        self.hook('claude', OTHER, seconds=-40)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        self.records = [status('blocked')]
        self.assertEqual(self.snapshot()[CLAUDE]['state'], 'needsAttention')
        self.claude_registry(OTHER)
        self.assertEqual(self.snapshot(2)[OTHER]['state'], 'finished')
        self.records = [status('working', delta=3)]
        self.assertEqual(self.snapshot(4)[OTHER]['state'], 'working')

    def test_idle_reports_do_not_clear_unread_completion(self):
        self.hook('claude', CLAUDE, seconds=-40)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        self.records = [status('idle')]
        first = self.snapshot()[CLAUDE]
        self.assertEqual((first['state'], first['updatedAt']), ('finished', at(-40)))
        self.records = [status('working', delta=1)]
        self.snapshot(2)
        self.records = [status('done', delta=3)]
        self.snapshot(4)
        self.records = [status('idle', delta=5)]
        for second in (6, 7):
            row = self.snapshot(second)[CLAUDE]
            self.assertEqual((row['state'], row['updatedAt']), ('finished', at(3)))

    def test_live_work_can_refresh_older_same_state_observation(self):
        self.hook('claude', CLAUDE, 'UserPromptSubmit', seconds=-2100)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        self.records = [status('working', delta=-2200)]
        row = self.snapshot()[CLAUDE]
        self.assertEqual((row['state'], row['updatedAt']), ('working', at(-2100)))

    def test_failed_history_write_preserves_the_provider_snapshot(self):
        self.hook('claude', CLAUDE)
        self.claude_registry(CLAUDE)
        self.start_fixture()
        self.records = [status('working')]
        with patch.object(agent, 'provider_atomic_json', side_effect=OSError('disk full')):
            row = self.snapshot()[CLAUDE]
        self.assertEqual((row['state'], row['updatedAt']), ('finished', at(-10)))

    def test_antigravity_discovery_mtime_does_not_override_live_osc(self):
        path = self.home / '.gemini' / 'antigravity-cli' / 'brain' / AGY / '.system_generated/logs/transcript.jsonl'
        path.parent.mkdir(parents=True)
        path.touch()
        os.utime(path, (NOW.timestamp(), NOW.timestamp()))
        self.records = [status('blocked', app='antigravity', kind='auth')]
        self.start_fixture()
        with patch.object(agent, 'rex_antigravity_sessions', create=True, return_value={AGY}):
            row = self.snapshot()[AGY]
        self.assertEqual(row['state'], 'needsAttention')
        self.assertEqual(row['activity'], 'Sign-in needed')

    def test_done_from_two_sources_keeps_the_existing_completion_time(self):
        self.hook('claude', CLAUDE, seconds=-30)
        self.claude_registry(CLAUDE)
        self.records = [status('done')]
        self.start_fixture()
        row = self.snapshot()[CLAUDE]
        self.assertEqual(row['state'], 'finished')
        self.assertEqual(row['updatedAt'], at(-30))

    def test_live_foreground_time_is_kept_separate_from_lifecycle_time(self):
        self.hook('claude', CLAUDE, seconds=-3600)
        self.claude_registry(CLAUDE)
        self.records = [status('working', delta=-2400),
                        status('working', identity='build/chunk', delta=-2500)]
        self.start_fixture()
        row = self.snapshot()[CLAUDE]
        self.assertEqual(row['state'], 'working')
        self.assertEqual(row['updatedAt'], at(-2400))
        self.assertEqual(row['background']['foregroundObservedAt'], at())
        self.assertEqual(row['background']['tasks'][0]['observedAt'], at())

    def test_root_work_is_live_without_a_heartbeat(self):
        self.hook('claude', CLAUDE, seconds=-3600)
        self.claude_registry(CLAUDE)
        self.records = [status('working', delta=-2400)]
        self.start_fixture()
        rows = self.snapshot()
        self.assertEqual(rows[CLAUDE]['state'], 'working')
        self.assertEqual(rows[CLAUDE]['updatedAt'], at(-2400))


if __name__ == '__main__':
    unittest.main()
