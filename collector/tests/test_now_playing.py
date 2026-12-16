"""Now Playing transport and MPRIS tests use temporary homes and synthetic players."""
import contextlib
import io
import json
import os
import shlex
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch

from test_shared_sources import agent, publication

TARGET = '375b4396-9b68-411a-a51a-66cbd18a2f9e'
REQUEST = '943531f7-4436-4cf0-999e-2031b7c87991'
HUB = "local-mac"
MUSIC_NAME = 'org.mpris.MediaPlayer2.example'
PLAYER = MUSIC_NAME.rsplit('.', 1)[0] + '.Player'
CONTROL_PATH = '/org/mpris/MediaPlayer2'


def write_private(path, value):
    path.write_text(json.dumps(value))
    path.chmod(0o600)


def typed(signature, data):
    return {'type': signature, 'data': data}


class NowPlayingTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name)
        self.now = datetime.now(timezone.utc).replace(microsecond=0)
        platform_patch = patch.object(agent.platform, 'system', return_value='Linux')
        self.addCleanup(platform_patch.stop)
        self.platform = platform_patch.start()
        self.sources = self.home / '.local/state/fleetbridge/sources'
        self.sources.mkdir(parents=True, mode=0o700)

    def set_settings(self, enabled=True, allow_controls=False):
        write_private(self.sources / 'music-settings.json', {'enabled': enabled, 'allowControls': allow_controls})

    def publish_music(self, **changes):
        value = publication()
        value.pop('calendar')
        value['generatedAt'] = value['music']['updatedAt'] = agent.stamp(self.now)
        value['music'].update(changes)
        value['musicStartup'] = 'atLogin'
        write_private(self.sources / 'music.json', value)
        return value

    def invoke(self, *args):
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            code = agent.main(['--home', str(self.home), *args])
        return code, json.loads(stdout.getvalue())

    def test_linux_music_requires_explicit_opt_in(self):
        self.publish_music()
        self.assertIsNone(agent.read_shared_sources(self.home, self.now))

    def test_linux_observation_without_controls_cannot_publish_target(self):
        self.set_settings()
        self.publish_music(controlID=TARGET)
        snapshot = agent.read_shared_sources(self.home, self.now)
        self.assertEqual(snapshot['music']['title'], 'Fictional Song')
        self.assertNotIn('controlID', snapshot['music'])
        self.assertEqual(snapshot['musicStartup'], 'atLogin')

    def test_linux_both_opt_ins_expose_valid_current_control_target(self):
        self.set_settings(allow_controls=True)
        self.publish_music(controlID=TARGET)
        self.assertEqual(agent.read_shared_sources(self.home, self.now)['music']['controlID'], TARGET)

    def test_stale_publication_cannot_publish_control_target(self):
        self.set_settings(allow_controls=True)
        self.publish_music(controlID=TARGET, updatedAt=agent.stamp(self.now - timedelta(seconds=91)))
        result = agent.read_shared_sources(self.home, self.now)['music']
        self.assertFalse(result['isPlaying'])
        self.assertNotIn('controlID', result)

    def test_malformed_mac_owner_file_stops_legacy_music_without_hiding_calendar(self):
        self.platform.return_value = 'Darwin'
        self.sources = self.home / 'Library/Application Support/FleetBridge/Sources'
        self.sources.mkdir(parents=True, mode=0o700)
        legacy = self.home / 'Library/Application Support/Wokintosh/shared-sources.json'
        legacy.parent.mkdir()
        value = publication()
        value['generatedAt'] = agent.stamp(self.now - timedelta(seconds=300))
        write_private(legacy, value)
        (self.sources / 'music-settings.json').write_text('{')
        result = agent.read_shared_sources(self.home, self.now)
        self.assertNotIn('music', result)
        self.assertEqual(result['generatedAt'], value['generatedAt'])
        self.assertEqual(result['calendar']['updatedAt'], value['calendar']['updatedAt'])

    def test_enabled_helper_with_no_publication_reports_unavailable(self):
        for with_legacy in (False, True):
            with self.subTest(with_legacy=with_legacy):
                if with_legacy:
                    self.platform.return_value = 'Darwin'
                    self.sources = self.home / 'Library/Application Support/FleetBridge/Sources'
                    self.sources.mkdir(parents=True, mode=0o700)
                    legacy = self.home / 'Library/Application Support/Wokintosh/shared-sources.json'
                    legacy.parent.mkdir()
                    write_private(legacy, publication())
                self.set_settings(allow_controls=True)
                snapshot = agent.read_shared_sources(self.home, self.now)
                self.assertIsNotNone(snapshot)
                self.assertFalse(snapshot['music']['available'])
                self.assertEqual(snapshot['music']['status'], 'Now Playing helper is not reporting')
                self.assertNotIn('controlID', snapshot['music'])
                self.assertEqual('calendar' in snapshot, with_legacy)
                self.assertNotIn('musicStartup', snapshot)

    def test_merge_retains_stale_legacy_calendar_publication_timestamp(self):
        self.platform.return_value = 'Darwin'
        self.sources = self.home / 'Library/Application Support/FleetBridge/Sources'
        self.sources.mkdir(parents=True, mode=0o700)
        legacy = self.home / 'Library/Application Support/Wokintosh/shared-sources.json'
        legacy.parent.mkdir()
        value = publication()
        value['generatedAt'] = agent.stamp(self.now - timedelta(seconds=300))
        value['calendar']['updatedAt'] = agent.stamp(self.now)
        write_private(legacy, value)
        self.set_settings()
        fresh = self.publish_music(title='New Music')
        result = agent.read_shared_sources(self.home, self.now)
        self.assertEqual(result['calendarGeneratedAt'], value['generatedAt'])
        self.assertEqual(result['calendar']['updatedAt'], value['calendar']['updatedAt'])
        self.assertEqual(result['generatedAt'], fresh['generatedAt'])
        self.assertEqual(result['music']['title'], 'New Music')
        self.assertTrue(result['music']['isPlaying'])

    def test_local_sources_wake_without_granting_remote_access(self):
        self.platform.return_value = 'Darwin'
        self.sources = self.home / 'Library/Application Support/FleetBridge/Sources'
        self.sources.mkdir(parents=True, mode=0o700)
        write_private(self.sources / 'music-settings.json',
                      {'enabled': True, 'shareMusic': False, 'allowControls': False})
        self.publish_music(controlID=TARGET)
        write_private(self.sources / 'calendar-settings.json',
                      {'enabled': True, 'shareCalendar': False, 'calendarIDs': []})
        calendar = publication()
        calendar.pop('music')
        event = calendar['calendar']['events'][0]
        event['startDate'] = agent.stamp(self.now + timedelta(minutes=30))
        event['endDate'] = agent.stamp(self.now + timedelta(hours=1))
        calendar['generatedAt'] = calendar['calendar']['updatedAt'] = agent.stamp(self.now)
        calendar['calendarStartup'] = 'atLogin'
        write_private(self.sources / 'calendar-local.json', calendar)
        self.assertIsNone(agent.read_shared_sources(self.home, self.now))
        local = agent.read_shared_sources(self.home, self.now, local_sources=True)
        self.assertEqual(local['music']['controlID'], TARGET)
        self.assertEqual(local['calendar']['events'][0]['id'], 'event-1')
        self.assertEqual(local['calendarStartup'], 'atLogin')

    def test_live_calendar_helper_respects_current_remote_selection_and_retains_music(self):
        self.platform.return_value = 'Darwin'
        self.sources = self.home / 'Library/Application Support/FleetBridge/Sources'
        self.sources.mkdir(parents=True, mode=0o700)
        self.set_settings()
        current_music = self.publish_music()
        calendar = publication()
        calendar.pop('music')
        event = calendar['calendar']['events'][0]
        event['startDate'] = agent.stamp(self.now + timedelta(minutes=30))
        event['endDate'] = agent.stamp(self.now + timedelta(hours=1))
        calendar['generatedAt'] = agent.stamp(self.now - timedelta(seconds=30))
        calendar['calendar']['updatedAt'] = calendar['generatedAt']
        calendar['calendarStartup'] = 'atLogin'
        write_private(self.sources / 'calendar.json', calendar)
        settings = self.sources / 'calendar-settings.json'
        write_private(settings, {'enabled': True, 'shareCalendar': True, 'calendarIDs': ['selected']})
        shared = agent.read_shared_sources(self.home, self.now)
        self.assertEqual(shared['calendarGeneratedAt'], calendar['generatedAt'])
        self.assertEqual(shared['generatedAt'], current_music['generatedAt'])
        self.assertEqual(shared['calendar']['events'][0]['id'], 'event-1')
        self.assertEqual(shared['calendarStartup'], 'atLogin')
        write_private(settings, {'enabled': True, 'shareCalendar': True, 'calendarIDs': []})
        shared = agent.read_shared_sources(self.home, self.now)
        self.assertEqual(shared['calendar']['events'], [])
        self.assertEqual(shared['calendar']['calendars'], [])
        write_private(settings, {'enabled': True, 'shareCalendar': False, 'calendarIDs': []})
        shared = agent.read_shared_sources(self.home, self.now)
        self.assertNotIn('calendar', shared)
        self.assertEqual(shared['music']['title'], 'Fictional Song')

    def test_control_rejects_disabled_consent_without_creating_request(self):
        self.set_settings()
        self.publish_music(controlID=TARGET)
        code, result = self.invoke('now-playing-control', 'pause', TARGET)
        self.assertEqual((code, result), (1, {'status': 'denied'}))
        self.assertEqual(list(self.sources.glob('*.request')), [])

    def test_control_exchanges_private_atomic_request_on_mac(self):
        self.platform.return_value = 'Darwin'
        self.sources = self.home / 'Library/Application Support/FleetBridge/Sources'
        self.sources.mkdir(parents=True, mode=0o700)
        self.set_settings(allow_controls=True)
        self.publish_music(controlID=TARGET)
        seen = []

        def receiver():
            end = time.monotonic() + 2
            while time.monotonic() < end:
                for request_path in self.sources.glob('*.request'):
                    path = request_path.with_suffix('.processing')
                    request_path.rename(path)
                    seen.append((json.loads(path.read_text()), path.stat().st_mode & 0o777))
                    path.unlink()
                    response = self.sources / '.pending'
                    write_private(response, {'version': 1, 'id': path.stem, 'status': 'ok'})
                    response.rename(path.with_suffix('.response'))
                    return
                time.sleep(.01)

        thread = threading.Thread(target=receiver)
        thread.start()
        try:
            code, result = self.invoke('now-playing-control', 'pause', TARGET)
        finally:
            thread.join(2)
        self.assertEqual((code, result), (0, {'status': 'ok'}))
        request, mode = seen[0]
        self.assertEqual(mode, 0o600)
        self.assertEqual(request['version'], 1)
        self.assertEqual(request['target'], TARGET)
        self.assertEqual(request['action'], 'pause')
        self.assertLessEqual(request['expiresAt'], time.time() + 4)
        self.assertEqual(list(self.sources.glob('*.response')), [])

    def test_control_returns_the_reading_from_the_command_response(self):
        self.set_settings(allow_controls=True)
        self.publish_music(controlID=TARGET, isPlaying=True, position=12)
        paused = dict(json.loads((self.sources / 'music.json').read_text())['music'],
                      isPlaying=False, position=14.25)

        def answer(_interval):
            request = next(self.sources.glob('*.request'))
            write_private(request.with_suffix('.response'), {
                'version': 1, 'id': request.stem, 'status': 'ok', 'music': paused,
            })

        with patch.object(agent.time, 'sleep', side_effect=answer):
            code, result = self.invoke('now-playing-control', 'pause', TARGET)
        self.assertEqual(code, 0)
        self.assertEqual(result['status'], 'ok')
        reading = json.loads(result.get('music', '{}'))
        self.assertIs(reading.get('isPlaying'), False)
        self.assertEqual(reading.get('position'), 14.25)

    def test_mpris_scopes_controls_to_current_unique_player(self):
        self.check_mpris_targets('unix:path=/fictional/bus,guid=012345678901234567890123456789ab')

    def test_mpris_rotates_control_target_when_a_bus_reuses_the_player_name(self):
        self.check_mpris_targets('unix:path=/fictional/bus', bus_restarted=True)

    def test_mpris_rotates_control_target_when_the_track_changes(self):
        self.check_mpris_targets('unix:path=/fictional/bus', track_changed=True)

    def check_mpris_targets(self, address, bus_restarted=False, track_changed=False):
        self.set_settings(allow_controls=True)
        client = agent.LinuxNowPlayingSource(self.home)
        owner = ':1.7'
        track_id = '/fixture/first'
        bus_id = '635c0d84dadf4475aba349de3743ff1f'
        calls = []

        def run(command, deadline):
            self.assertIn('--address=' + address, command)
            arguments = command[command.index('call') + 1:]
            method = arguments[3]
            data = None
            if method == 'GetId':
                data = typed('s', [bus_id])
            elif method == 'ListNames':
                data = typed('as', [[MUSIC_NAME, 'org.example.Other']])
            elif method == 'GetNameOwner':
                self.assertEqual(arguments[5], MUSIC_NAME)
                data = typed('s', [owner])
            elif method == 'GetAll':
                self.assertEqual(arguments[:3], [owner, CONTROL_PATH, 'org.freedesktop.DBus.Properties'])
                self.assertEqual(arguments[5], PLAYER)
                properties = {
                    'PlaybackStatus': typed('s', 'Playing'),
                    'CanControl': typed('b', True),
                    'CanGoNext': typed('b', True),
                    'Position': typed('x', 12_500_000),
                    'Metadata': typed('a{sv}', {
                        'xesam:title': typed('s', 'Test Song'),
                        'mpris:trackid': typed('o', track_id),
                        'xesam:artist': typed('as', ['Test Artist', 'Guest']),
                        'mpris:length': typed('x', 180_000_000),
                        'mpris:artUrl': typed('s', 'https://art.invalid/private')}),
                }
                data = typed('a{sv}', [properties])
            else:
                calls.append(arguments)
            return json.dumps(data).encode() if data is not None else b''

        def request(target, expires_at):
            write_private(self.sources / (REQUEST + '.request'), {
                'version': 1, 'id': REQUEST, 'target': target, 'action': 'next', 'expiresAt': expires_at})
            client.poll()
            response = json.loads((self.sources / (REQUEST + '.response')).read_text())
            self.assertFalse((self.sources / (REQUEST + '.processing')).exists())
            return response['status']

        with patch.dict(os.environ, {'DBUS_SESSION_BUS_ADDRESS': address}), \
                patch.object(agent, 'bounded_process_output', side_effect=run):
            client.poll()
            snapshot = agent.read_shared_sources(self.home, self.now)
            music = snapshot['music']
            self.assertEqual((music['title'], music['artist'], music['position'], music['duration']),
                             ('Test Song', 'Test Artist, Guest', 12.5, 180))
            self.assertNotIn('artworkBase64', music)
            self.assertNotIn('artUrl', music)
            target = music['controlID']
            self.assertEqual(request(target, time.time() - 1), 'denied')
            self.assertEqual(request(target, time.time() + 2), 'ok')
            self.assertEqual(calls, [[':1.7', CONTROL_PATH, PLAYER, 'Next']])
            if bus_restarted:
                bus_id = '325c0d84dadf4475aba349de3743ff1f'
            elif track_changed:
                track_id = '/fixture/replacement'
            else:
                owner = ':1.8'
            self.assertEqual(request(target, time.time() + 2), 'denied')
            self.assertEqual(len(calls), 1)
            self.assertNotEqual(agent.read_shared_sources(self.home, self.now)['music']['controlID'], target)

    def test_mpris_consumes_track_capability_after_first_queued_skip(self):
        self.set_settings(allow_controls=True)
        client = agent.LinuxNowPlayingSource(self.home)
        address = 'unix:path=/fictional/bus'
        daemon_id = '635c0d84dadf4475aba349de3743ff1f'
        owner = ':1.7'
        player = (address, daemon_id, MUSIC_NAME, owner)
        properties = {'CanControl': typed('b', True), 'CanGoNext': typed('b', True)}
        metadata = {'xesam:title': typed('s', 'Test Song'), 'mpris:trackid': typed('o', '/fictional/first')}
        with patch.object(agent, 'mpris_players', return_value=(address, [(player, properties, 'Playing', metadata)])), \
                patch.object(agent, 'mpris_owner', return_value=owner), \
                patch.object(agent, 'mpris_daemon_id', return_value=daemon_id), \
                patch.object(agent, 'mpris_call', return_value=b'') as calls:
            client.poll()
            target = agent.read_shared_sources(self.home, self.now)['music']['controlID']
            ids = [str(uuid.uuid4()), str(uuid.uuid4())]
            for rid in ids:
                write_private(self.sources / (rid + '.request'), {
                    'version': 1, 'id': rid, 'target': target, 'action': 'next', 'expiresAt': time.time() + 2})
            client.poll()
            self.assertEqual(calls.call_count, 1)
            replies = [json.loads((self.sources / (rid + '.response')).read_text())['status'] for rid in ids]
            self.assertCountEqual(replies, ['ok', 'unavailable'])

    def test_linux_pause_reports_the_position_read_after_the_command(self):
        self.set_settings(allow_controls=True)
        client = agent.LinuxNowPlayingSource(self.home)
        address = 'unix:path=/fictional/bus'
        daemon_id = '635c0d84dadf4475aba349de3743ff1f'
        owner = ':1.7'
        player = (address, daemon_id, MUSIC_NAME, owner)
        metadata = {
            'xesam:title': typed('s', 'Test Song'), 'mpris:trackid': typed('o', '/fixture/first'),
            'mpris:length': typed('x', 120_000_000),
        }
        paused = False

        def sample(_deadline):
            playback = 'Paused' if paused else 'Playing'
            properties = {'CanControl': typed('b', True), 'CanPause': typed('b', True),
                          'Position': typed('x', 19_250_000 if paused else 12_000_000)}
            return address, [(player, properties, playback, metadata)]

        def pause(*_args):
            nonlocal paused
            paused = True
            return b''

        with patch.object(agent, 'mpris_players', side_effect=sample), \
                patch.object(agent, 'mpris_owner', return_value=owner), \
                patch.object(agent, 'mpris_daemon_id', return_value=daemon_id), \
                patch.object(agent, 'mpris_call', side_effect=pause) as calls:
            client.poll()
            music = agent.read_shared_sources(self.home, self.now)['music']
            write_private(self.sources / (REQUEST + '.request'), {
                'version': 1, 'id': REQUEST, 'target': music['controlID'],
                'action': 'pause', 'expiresAt': time.time() + 2, 'includeObservation': True,
            })
            client.poll()

        self.assertEqual(calls.call_count, 1)
        response = json.loads((self.sources / (REQUEST + '.response')).read_text())
        self.assertEqual(response['status'], 'ok')
        self.assertIs(response['music']['isPlaying'], False)
        self.assertEqual(response['music']['position'], 19.25)
        self.assertEqual(agent.read_shared_sources(self.home, self.now)['music'], response['music'])

    def test_mpris_session_bus_failure_publishes_unavailable(self):
        self.set_settings(allow_controls=True)
        with patch.object(agent, 'bounded_process_output', return_value=None):
            agent.LinuxNowPlayingSource(self.home).poll()
        result = agent.read_shared_sources(self.home, self.now)
        self.assertEqual(result['musicStartup'], 'atLogin')
        self.assertFalse(result['music']['available'])
        self.assertNotIn('controlID', result['music'])

    def test_remote_client_passes_host_and_action_while_propagating_failure(self):
        host_id = "quoted id 'quoted'; $HOME"
        invocations = []

        def run(command, **kwargs):
            invocations.append(command)
            return subprocess.CompletedProcess(command, 4, b'{"status":"unavailable"}\n', b'')

        with patch.object(agent.subprocess, 'run', side_effect=run):
            code, result = self.invoke('now-playing', '--hub', HUB, '--host-id', host_id, '--action', 'pause')
        self.assertEqual((code, result), (4, {'status': 'unavailable'}))
        self.assertIn(HUB, invocations[0])
        shell, flag, remote = shlex.split(invocations[0][-1])
        self.assertEqual((shell, flag), ('/bin/sh', '-c'))
        self.assertIn('/usr/libexec/PlistBuddy', remote)
        self.assertEqual(shlex.split(remote[remote.index('now-playing'):]),
                         ['now-playing', '--host-id', host_id, '--action', 'pause'])

    def test_remote_client_lists_the_hub_sources_with_no_action_arguments(self):
        def run(command, **kwargs):
            _, _, remote = shlex.split(command[-1])
            self.assertEqual(shlex.split(remote[remote.index('now-playing'):]), ['now-playing'])
            return subprocess.CompletedProcess(command, 0, b'{"sources":[{"hostID":"example"}]}\n', b'')

        with patch.object(agent.subprocess, 'run', side_effect=run):
            code, result = self.invoke('now-playing', '--hub', HUB)
        self.assertEqual((code, result), (0, {'sources': [{'hostID': 'example'}]}))

    def test_enable_disable_updates_consent_and_systemd_user_unit(self):
        commands = []

        def run(command, **kwargs):
            commands.append(command)
            if command[-1] == 'daemon-reload':
                return subprocess.CompletedProcess(command, 0)
            if 'systemctl' in command[0]:
                return subprocess.CompletedProcess(command, 0)
            raise AssertionError(command)

        with patch.object(agent.shutil, 'which', side_effect=lambda executable: '/usr/bin/' + executable):
            with patch.object(agent.subprocess, 'run', side_effect=run):
                code, result = self.invoke('now-playing-source', 'enable', '--allow-controls')
                self.assertEqual((code, result), (0, {'enabled': True, 'allowControls': True, 'startup': 'atLogin'}))
                settings = self.sources / 'music-settings.json'
                self.assertEqual(settings.stat().st_mode & 0o777, 0o600)
                self.assertEqual(json.loads(settings.read_text()), {'enabled': True, 'allowControls': True})
                unit = self.home / '.config/systemd/user/fleetbridge-now-playing.service'
                self.assertIn('now-playing-source run', unit.read_text())
                self.assertTrue(any('--user' in command and 'enable' in command for command in commands))
                self.assertTrue(any('--user' in command and 'restart' in command for command in commands))
                self.publish_music()
                code, result = self.invoke('now-playing-source', 'disable')
                self.assertEqual((code, result), (0, {'enabled': False, 'allowControls': False, 'startup': 'manual'}))
                self.assertEqual(json.loads(settings.read_text()), {'enabled': False, 'allowControls': False})
                self.assertFalse((self.sources / 'music.json').exists())
                self.assertTrue(any('--user' in command and 'disable' in command for command in commands))

    def test_restart_can_recover_the_user_service_after_a_failed_first_enable(self):
        commands = []
        fail_start = True

        def run(command, **kwargs):
            commands.append(command[2:])
            failed = fail_start and command[2] == 'restart'
            return subprocess.CompletedProcess(command, 1 if failed else 0)

        with patch.object(agent.shutil, 'which', return_value='/usr/bin/busctl'), \
                patch.object(agent.subprocess, 'run', side_effect=run):
            with self.assertRaisesRegex(ValueError, 'Could not start'):
                agent.manage_now_playing(self.home, 'enable', allow_controls=True)
            self.assertFalse(json.loads((self.sources / 'music-settings.json').read_text())['enabled'])
            self.assertIn(['disable', '--now', 'fleetbridge-now-playing.service'], commands)
            fail_start = False
            agent.manage_now_playing(self.home, 'enable')
            state = agent.manage_now_playing(self.home, 'restart')
            self.assertEqual(state, {'enabled': True, 'shareMusic': True, 'allowControls': False, 'startup': 'atLogin'})


if __name__ == '__main__':
    unittest.main()
