import http.client
"""Real-process tests; explicitly supply a built FLEETBRIDGE_TEST_BINARY."""
import datetime as dt
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
import uuid


def stamp():
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


class ServiceProcessTests(unittest.TestCase):
    def setUp(self):
        self.binary = Path(os.environ["FLEETBRIDGE_TEST_BINARY"])
        self.assertTrue(self.binary.is_file(), "Build the fleetbridge executable first")
        self.temporary = tempfile.TemporaryDirectory(prefix="fleetbridge-process-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.root.chmod(0o700)
        self.profile = self.root / "profile"
        self.profile.mkdir(mode=0o700)
        self.mobile = "A" * 43
        self.token_file = self.profile / "fixture-mobile-token"
        self.write_private(self.token_file, self.mobile)
        view = str(uuid.uuid4())
        configuration = {"revision": str(uuid.uuid4()), "fleetViewID": view, "machines": [],
            "views": [{"id": view, "name": "Fleet", "showFinished": False, "showHelpers": False,
                       "doneCollapseInterval": "untilReviewed", "published": True}],
            "publishing": {"publisherID": str(uuid.uuid4()), "enabled": True,
                "endpoint": "https://fixture.example.ts.net:9443/wokintosh/v1/widgets", "allowAgentControls": True}}
        state = {"version": 1, "configuration": configuration, "feeds": {}, "completions": {},
                 "blockedSessions": {}, "reportedBlockedSessions": {}, "backgroundRoles": {"choices": []}}
        self.write_private(self.profile / "state.json", json.dumps(state))
        self.mode = self.root / "mode.json"
        self.change_state("working")
        self.collector = self.root / "fixture_collector.py"
        self.collector.write_text("""import datetime as d,json,pathlib,sys
root=pathlib.Path(__file__).parent
if sys.argv[1] == 'usage-source':
    usage=root/'usage-source.json'
    count=root/'usage-count'
    count.write_text(str(int(count.read_text())+1 if count.exists() else 1))
    print(usage.read_text() if usage.exists() else '{"status":"disabled","providers":[]}')
    sys.exit(0)
if sys.argv[1] == 'now-playing-control':
    (root/'playback-action.json').write_text(json.dumps(sys.argv[2:]))
    print('{"status":"ok"}')
    sys.exit(0)
now=d.datetime.now(d.timezone.utc)
def iso(value): return value.isoformat(timespec='milliseconds').replace('+00:00','Z')
mode=json.loads((root/'mode.json').read_text())
count=root/'counter'
count.write_text(str((int(count.read_text()) if count.exists() else 0)+1))
shared={'version':1,'generatedAt':iso(now),
 'music':{'available':True,'updatedAt':iso(now),'status':'Paused','title':'Fixture song','artist':'Fixture artist','album':'Fixture album','isPlaying':False,'position':12,'duration':120},
 'calendar':{'available':True,'updatedAt':iso(now),'status':'Upcoming','calendars':[{'id':'fixture-calendar','title':'Fixture calendar','sourceTitle':'Fixture'}],
 'events':[{'id':'fixture-event','title':'Fixture event','startDate':iso(now+d.timedelta(hours=1)),'endDate':iso(now+d.timedelta(hours=2)),'isAllDay':False,'calendarID':'fixture-calendar','calendarTitle':'Fixture calendar'}]}}
if (root/'allow-playback').exists():
    shared['music']['controlID']='2e6e9164-e77c-4dd5-80a6-488d021028bd'
    permission=root/'music-sharing'
    shared['musicSharing']=permission.read_text() if permission.exists() else 'controls'
print(json.dumps({'schemaVersion':1,'host':{'id':'machine','name':'Fixture Mac','platform':'macos'},'generatedAt':iso(now),
 'sessions':[{'id':'fixture','provider':'codex','title':'Fixture task','project':'/fixtures/demo','state':mode['state'],'updatedAt':mode['updatedAt']}],
 'system':{'cpuPercent':42},'sharedSources':shared}))
""")
        self.process = None
        self.registry = None
        self.addCleanup(self.stop)

    def write_private(self, path, content):
        path.write_text(content)
        path.chmod(0o600)

    def change_state(self, state):
        self.mode.write_text(json.dumps({"state": state, "updatedAt": stamp()}))

    def arguments(self, binary=None):
        return [str(binary or self.binary), "serve", "--data-dir", str(self.profile),
                "--collector", str(self.collector), "--mobile-token-file", str(self.token_file),
                "--mobile-port", "0", "--poll-interval", "0.2"]

    def start(self, binary=None, *, mobile=True):
        self.output = (self.root / ("service-" + str(uuid.uuid4()) + ".log")).open("wb")
        self.process = subprocess.Popen(self.arguments(binary), stdout=self.output, stderr=subprocess.STDOUT,
                                        start_new_session=True)
        self.wait(lambda: self.load_registry(require_mobile=mobile), "service registry")
        if mobile:
            self.wait(lambda: self.feed()[1]["widgets"][0]["payload"]["rows"], "initial source snapshot")

    def stop(self):
        if self.process is not None:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)
            self.process = None
        if getattr(self, "output", None):
            self.output.close()

    def load_registry(self, require_mobile=True):
        path = self.profile / "service.json"
        if not path.exists():
            return False
        value = json.loads(path.read_text())
        if value.get("mobilePort") or not require_mobile:
            self.registry = value
            return True
        return False

    def wait(self, predicate, label, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.process is not None and self.process.poll() is not None:
                self.fail("fleetbridge exited while waiting for " + label)
            try:
                value = predicate()
                if value:
                    return value
            except (OSError, KeyError, IndexError, json.JSONDecodeError):
                pass
            time.sleep(0.05)
        self.fail("Timed out waiting for " + label)

    def request(self, port, path, token, body=None):
        data = json.dumps(body).encode() if body is not None else None
        headers = {"Content-Type": "application/json"}
        if token is not None:
            headers["Authorization"] = "Bearer " + token
        request = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, headers=headers)
        try:
            with urllib.request.urlopen(request, timeout=3) as response:
                return response.status, json.load(response)
        except urllib.error.HTTPError as error:
            with error:
                return error.code, json.load(error)

    def feed(self):
        return self.request(self.registry["mobilePort"], "/wokintosh/v1/widgets", self.mobile)

    def test_only_selected_widget_feeds_can_be_read_without_pairing(self):
        state_file = self.profile / "state.json"
        state = json.loads(state_file.read_text())
        state["configuration"]["publishing"]["deviceWidgets"] = {"systemHostIDs": ["machine"]}
        self.write_private(state_file, json.dumps(state))
        access_file = self.profile / "widget-read-access.json"
        self.write_private(access_file, json.dumps({"withoutToken": ["device-widgets"]}))
        self.start()
        mobile_port = self.registry["mobilePort"]
        path = "/wokintosh/v1/device-widgets"
        status, feed = self.request(mobile_port, path, None)
        self.assertEqual(status, 200)
        self.assertEqual(feed["systems"][0]["cpuPercent"], 42)
        paired_status, paired_feed = self.request(mobile_port, path, self.mobile)
        self.assertEqual(paired_status, 200)
        self.assertEqual(paired_feed["systems"][0]["cpuPercent"], feed["systems"][0]["cpuPercent"])
        self.assertEqual(self.request(mobile_port, "/v1/device-widgets", None)[0], 200)
        for protected in ("widgets", "usage", "gitea-issues", "pairing", "state"):
            self.assertEqual(self.request(mobile_port, f"/wokintosh/v1/{protected}", None)[0], 401)
        for action in ("device-widgets", "agent-actions", "music-actions", "notifications", "widget-refresh", "rex-tab"):
            self.assertEqual(self.request(mobile_port, f"/wokintosh/v1/{action}", None, {})[0], 401)
        self.assertEqual(self.request(self.registry["adminPort"], "/v1/device-widgets", None)[0], 401)
        self.assertEqual(self.feed()[0], 200)

        self.stop()
        self.write_private(access_file, json.dumps({"withoutToken": ["device-widgets", "invalid-feed"]}))
        self.start()
        self.assertEqual(self.request(self.registry["mobilePort"], path, None)[0], 401)
        self.assertEqual(self.request(self.registry["mobilePort"], path, self.mobile)[0], 200)

    def test_feed_updates_after_a_short_lived_client_exits(self):
        self.start()
        first = self.feed()[1]["widgets"][0]["payload"]["sourceObservedAt"]
        code = "import urllib.request; r=urllib.request.Request('http://127.0.0.1:'+__import__('sys').argv[1]+'/wokintosh/v1/widgets',headers={'Authorization':'Bearer '+'A'*43}); print(urllib.request.urlopen(r).status)"
        client = subprocess.run([sys.executable, "-c", code, str(self.registry["mobilePort"])],
                                check=True, capture_output=True, text=True, timeout=5)
        self.assertEqual(client.stdout.strip(), "200")
        self.wait(lambda: self.feed()[1]["widgets"][0]["payload"]["sourceObservedAt"] > first,
                  "another collection after client exit")
        self.assertIsNone(self.process.poll())

    def test_kept_alive_connection_reauthorizes_the_next_request(self):
        self.start()
        conn = http.client.HTTPConnection("127.0.0.1", self.registry["mobilePort"], timeout=6)
        self.addCleanup(conn.close)
        path = "/wokintosh/v1/widgets"
        socket = None
        for _ in range(2):
            conn.request("GET", path, headers={"Authorization": "Bearer " + self.mobile})
            response = conn.getresponse()
            self.assertEqual(response.status, 200)
            self.assertEqual(response.getheader("Connection"), "keep-alive")
            response.read()
            if socket is None:
                socket = conn.sock
            else:
                self.assertIs(conn.sock, socket)
        conn.request("GET", path, headers={"Authorization": "Bearer " + "B" * 43})
        response = conn.getresponse()
        self.assertEqual(response.status, 401)
        self.assertEqual(response.getheader("Connection"), "close")
        response.read()

    def test_mobile_subscription_usage_remains_available_on_the_paired_route(self):
        report = {"status": "ready", "providers": [{"name": "Claude", "provider": "claude", "unavailable": False,
                    "observedAt": time.time(), "windows": [{"kind": "weekly", "label": "Weekly", "remaining": 78},
                    {"kind": "opus-only", "label": "Opus only", "remaining": 44}]}]}
        (self.root / "usage-source.json").write_text(json.dumps(report))
        self.start()
        port = self.registry["mobilePort"]
        route = "/wokintosh/v1/usage"
        self.assertEqual(self.request(port, route, "B" * 43)[0], 401)
        self.assertEqual(self.request(self.registry["adminPort"], route, self.registry["adminToken"])[0], 404)
        def ready():
            status, feed = self.request(port, route, self.mobile)
            return feed if status == 200 and feed["sources"] else None
        feed = self.wait(ready, "CodexBar usage publication")
        self.assertEqual(feed["publisherID"], self.feed()[1]["publisherID"])
        source, = feed["sources"]
        self.assertEqual(source["providers"], report["providers"])

    def test_desktop_usage_reuses_one_collector_read_without_mobile_publishing(self):
        state_file = self.profile / "state.json"
        state = json.loads(state_file.read_text())
        state["configuration"]["publishing"]["enabled"] = False
        self.write_private(state_file, json.dumps(state))
        report = {"status": "ready", "providers": [{"name": "Claude", "provider": "claude",
                  "unavailable": False, "observedAt": time.time(),
                  "windows": [{"kind": "weekly", "label": "Weekly", "remaining": 78}]}]}
        (self.root / "usage-source.json").write_text(json.dumps(report))
        self.start(mobile=False)
        self.assertIsNone(self.registry.get("mobilePort"))
        port, key = self.registry["adminPort"], self.registry["adminToken"]
        counter = self.root / "usage-count"
        self.assertEqual(self.request(port, "/v1/usage", self.mobile)[0], 401)
        self.assertFalse(counter.exists())

        def ready():
            status, feed = self.request(port, "/v1/usage", key)
            return feed if status == 200 and feed["sources"] else None

        feed = self.wait(ready, "usage read by local dashboard")
        self.assertEqual(feed["sources"][0]["providers"], report["providers"])
        for _ in range(3):
            self.assertEqual(self.request(port, "/v1/usage", key), (200, feed))
        self.assertEqual(counter.read_text(), "1")

    def test_mobile_rex_route_is_scoped_and_calls_the_matched_collector(self):
        host = "12345678-1234-4234-8234-123456789001"
        session = "12345678-1234-4234-8234-123456789002"
        window = "window:12345678-1234-4234-8234-123456789003"
        fixture = self.collector.read_text().replace("'id':'machine'", f"'id':'{host}'")
        fixture = fixture.replace("'id':'fixture'", f"'id':'{session}'")
        lookup = f"""if sys.argv[1:] == ['rex-target','--provider','codex','--session-id','{session}','--tab-on-host','{host}']:
    print(json.dumps({{'windowID': '{window}'}}))
    sys.exit(0)
"""
        self.collector.write_text(fixture.replace("root=pathlib.Path(__file__).parent", "root=pathlib.Path(__file__).parent\n" + lookup))
        self.start()
        _, feed = self.feed()
        view = feed["widgets"][0]
        route = {"publisherID": feed["publisherID"], "widgetID": view["id"],
                 "rowID": f"36:{host}5:codex36:{session}"}
        path, port = "/wokintosh/v1/rex-tab", self.registry["mobilePort"]
        self.assertNotIn(window, json.dumps(feed))
        self.assertEqual(self.request(port, path, "B" * 43, route)[0], 401)
        self.assertEqual(self.request(port, path, self.mobile, dict(route, rowID="other")), (200, None))
        self.assertEqual(self.request(port, path, self.mobile, route), (200, {"windowID": window}))

    def test_manual_block_and_clear_mirror_rex_unread_after_authentication(self):
        host = "12345678-1234-4234-8234-123456789001"
        session = "12345678-1234-4234-8234-123456789002"
        ledger = self.root / "rex-unread.jsonl"
        fixture = self.collector.read_text().replace("'id':'machine'", f"'id':'{host}'")
        fixture = fixture.replace("'id':'fixture'", f"'id':'{session}'")
        observer = """if sys.argv[1] == 'rex-unread':
    with (root/'rex-unread.jsonl').open('a') as ledger:
        print(json.dumps(sys.argv[2:]), file=ledger)
    sys.exit(0)
"""
        self.collector.write_text(fixture.replace("root=pathlib.Path(__file__).parent", "root=pathlib.Path(__file__).parent\n" + observer))
        self.change_state("needsAttention")
        self.start()
        _, feed = self.feed()
        view = feed["widgets"][0]
        row, = view["payload"]["rows"]
        mark = {"version": 1, "id": str(uuid.uuid4()), "issuedAt": stamp(),
                "publisherID": feed["publisherID"], "widgetID": view["id"],
                "rowID": f"36:{host}5:codex36:{session}", "action": "markBlocked",
                "revision": row["controls"]["revision"]}
        port, path = self.registry["mobilePort"], "/wokintosh/v1/agent-actions"
        self.assertEqual(self.request(port, path, "B" * 43, mark)[0], 401)
        self.assertFalse(ledger.exists())
        status, blocked = self.request(port, path, self.mobile, mark)
        self.assertEqual(status, 200)
        blocked_row, = blocked["widgets"][0]["payload"]["rows"]
        self.assertEqual(blocked_row["session"]["state"], "blocked")
        self.assertEqual(self.request(port, path, self.mobile, mark)[0], 200)
        self.wait(ledger.exists, "queued Rex unread action")
        clear = dict(mark, id=str(uuid.uuid4()), issuedAt=stamp(), action="clearManualBlocked",
                     revision=blocked_row["controls"]["revision"])
        status, cleared = self.request(port, path, self.mobile, clear)
        self.assertEqual(status, 200)
        self.assertEqual(cleared["widgets"][0]["payload"]["rows"][0]["session"]["state"], "needsAttention")
        def completed():
            arguments = [json.loads(line) for line in ledger.read_text().splitlines() if line]
            return arguments if len(arguments) >= 2 else None
        calls = self.wait(completed, "ordered Rex mark and clear")
        self.assertEqual([call[:-1] for call in calls], [
            ["--provider", "codex", "--session-id", session, "--tab-on-host", host, "--unread", unread]
            for unread in ("true", "false")])
        self.assertTrue(all(call[-1].startswith("--client-label=") for call in calls))

    def test_restart_preserves_view_and_review_receipt(self):
        self.start()
        before = self.feed()[1]
        view_id = before["widgets"][0]["id"]
        self.change_state("finished")
        def completed():
            feed = self.feed()[1]
            return feed if feed["widgets"][0]["payload"]["doneCount"] == 1 else None
        feed = self.wait(completed, "Done notice")
        row = feed["widgets"][0]["payload"]["rows"][0]
        command = {"version": 1, "id": str(uuid.uuid4()), "issuedAt": stamp(),
                   "publisherID": feed["publisherID"], "widgetID": view_id,
                   "rowID": "7:machine5:codex7:fixture", "action": "reviewDone", "revision": row["controls"]["revision"]}
        status, updated = self.request(self.registry["mobilePort"], "/wokintosh/v1/agent-actions", self.mobile, command)
        self.assertEqual(status, 200)
        self.assertEqual(updated["widgets"][0]["payload"]["doneCount"], 0)
        self.stop()
        self.start_without_row_wait()
        after = self.wait(lambda: self.feed()[1], "restarted feed")
        self.assertEqual(after["publisherID"], before["publisherID"])
        self.assertEqual(after["widgets"][0]["id"], view_id)
        self.assertEqual(after["widgets"][0]["payload"]["doneCount"], 0)

    def start_without_row_wait(self):
        self.output = (self.root / "restart.log").open("wb")
        self.process = subprocess.Popen(self.arguments(), stdout=self.output, stderr=subprocess.STDOUT, start_new_session=True)
        self.wait(lambda: self.load_registry(), "restarted registry")

    def test_admin_boundary_preserves_existing_music_and_calendar(self):
        self.start()
        status, _ = self.request(self.registry["adminPort"], "/v1/state", self.mobile)
        self.assertEqual(status, 401)
        status, _ = self.request(self.registry["mobilePort"], "/v1/state", self.mobile)
        self.assertEqual(status, 404)
        status, snapshot = self.request(self.registry["adminPort"], "/v1/state", self.registry["adminToken"])
        self.assertEqual(status, 200)
        source = snapshot["state"]["feeds"]["local"]["snapshot"]
        self.assertEqual(source["system"]["cpuPercent"], 42)
        self.assertEqual(source["sharedSources"]["music"]["title"], "Fixture song")
        self.assertEqual(source["sharedSources"]["calendar"]["events"][0]["title"], "Fixture event")

    def test_desktop_now_playing_cli_and_controls(self):
        (self.root / "allow-playback").touch()
        self.start()
        cli = [str(self.binary), "now-playing", "--data-dir", str(self.profile)]
        result = subprocess.run(cli, check=True, capture_output=True, text=True, timeout=8)
        source, = json.loads(result.stdout)
        self.assertEqual(source["title"], "Fixture song")
        self.assertEqual(source["state"], "ready")
        command = {"hostID": source["hostID"], "controlID": source["controlID"], "action": "next"}
        admin_port, admin_token = self.registry["adminPort"], self.registry["adminToken"]
        action_file = self.root / "playback-action.json"
        port, path = self.registry["mobilePort"], "/v1/now-playing"
        self.assertEqual(self.request(port, path, self.mobile, command)[0], 404)
        self.assertEqual(self.request(admin_port, path, self.mobile, command)[0], 401)
        wrong_target = dict(command, controlID=str(uuid.uuid4()))
        self.assertEqual(self.request(admin_port, path, admin_token, wrong_target)[0], 409)
        self.assertFalse(action_file.exists())
        result = subprocess.run(cli + ["--host-id", source["hostID"], "--action", "next"],
                                check=True, capture_output=True, text=True, timeout=8)
        self.assertEqual(json.loads(result.stdout), {"status": "ok"})
        self.assertEqual(json.loads(action_file.read_text()), ["next", source["controlID"]])
        (self.root / "allow-playback").unlink()
        self.wait(lambda: "controlID" not in self.request(admin_port, path, admin_token)[1][0],
                  "source playback opt-out")
        self.assertEqual(self.request(admin_port, path, admin_token, command)[0], 403)

    def test_cli_does_not_disclose_local_only_music_or_authorize_remote_controls(self):
        (self.root / "allow-playback").touch()
        permission = self.root / "music-sharing"
        permission.write_text("off")
        self.start()
        cli = [str(self.binary), "now-playing", "--data-dir", str(self.profile)]
        result = subprocess.run(cli, check=True, capture_output=True, text=True, timeout=8)
        self.assertEqual(json.loads(result.stdout), [])
        admin_port, admin_token = self.registry["adminPort"], self.registry["adminToken"]
        status, local = self.request(admin_port, "/v1/now-playing", admin_token)
        self.assertEqual(status, 200)
        source, = local
        self.assertEqual(source["title"], "Fixture song")
        command = {"hostID": source["hostID"], "controlID": source["controlID"], "action": "next"}
        self.assertEqual(self.request(admin_port, "/v1/shared-now-playing", admin_token, command)[0], 403)
        self.assertEqual(self.request(admin_port, "/v1/now-playing", admin_token, command)[0], 200)
        action_file = self.root / "playback-action.json"
        self.assertEqual(json.loads(action_file.read_text()), ["next", source["controlID"], "--local-sources"])
        permission.write_text("readOnly")
        def remotely_visible():
            status, sources = self.request(admin_port, "/v1/shared-now-playing", admin_token)
            return sources[0] if status == 200 and sources else None
        shared = self.wait(remotely_visible, "read-only sharing")
        self.assertNotIn("controlID", shared)
        self.assertEqual(shared["title"], "Fixture song")
        self.assertEqual(self.request(admin_port, "/v1/shared-now-playing", admin_token, command)[0], 403)

    def test_handoff_retries_after_acknowledgement_without_overwriting_new_state(self):
        self.start()
        _, snapshot = self.request(self.registry["adminPort"], "/v1/state", self.registry["adminToken"])
        source = snapshot["state"]
        transfer_id = str(uuid.uuid4())
        digest = "a" * 64
        bootstrap = {"id": transfer_id, "sourceDigest": digest, "state": source, "mobileToken": self.mobile}
        path = self.profile / "bootstrap.json"
        path.write_text(json.dumps(bootstrap))
        path.chmod(0o600)
        request = {"id": transfer_id, "sourceDigest": digest}
        status, imported = self.request(self.registry["adminPort"], "/v1/migration", self.registry["adminToken"], request)
        self.assertEqual(status, 200)
        self.assertFalse(path.exists())
        self.assertEqual(imported["state"]["configuration"]["publishing"]["publisherID"], source["configuration"]["publishing"]["publisherID"])
        config = imported["state"]["configuration"]
        config["views"][0]["name"] = "Independent name"
        status, _ = self.request(self.registry["adminPort"], "/v1/configuration", self.registry["adminToken"],
                                 {"expectedRevision": config["revision"], "configuration": config})
        self.assertEqual(status, 200)
        status, retried = self.request(self.registry["adminPort"], "/v1/migration", self.registry["adminToken"], request)
        self.assertEqual(status, 200)
        self.assertEqual(retried["state"]["configuration"]["views"][0]["name"], "Independent name")
        self.assertEqual(self.feed()[0], 200)

    def test_second_process_cannot_take_over_the_same_profile(self):
        self.start()
        identity = self.registry["instanceID"]
        second = subprocess.run(self.arguments(), capture_output=True, text=True, timeout=5)
        self.assertNotEqual(second.returncode, 0)
        self.assertNotIn(self.registry["adminToken"], second.stdout + second.stderr)
        self.assertEqual(self.feed()[0], 200)
        self.load_registry()
        self.assertEqual(self.registry["instanceID"], identity)

    def test_status_command_hides_credentials(self):
        self.start()
        command = subprocess.run([str(self.binary), "status", "--data-dir", str(self.profile)],
                                 capture_output=True, text=True, timeout=5)
        self.assertEqual(command.returncode, 0)
        self.assertNotIn(self.mobile, command.stdout)
        self.assertNotIn(self.registry["adminToken"], command.stdout)
        self.assertEqual(json.loads(command.stdout)["protocolVersion"], 1)

    def test_notifications_registration_is_private_and_revoked_with_publishing(self):
        self.start()
        feed = self.feed()[1]
        mobile_port = self.registry["mobilePort"]
        admin_port = self.registry["adminPort"]
        admin_token = self.registry["adminToken"]
        path = "/wokintosh/v1/notifications"
        token = "c" * 64
        registration = {
            "schemaVersion": 1, "publisherID": feed["publisherID"], "deviceID": str(uuid.uuid4()), "revision": 1,
            "options": {"deviceToken": token, "environment": "sandbox", "viewID": feed["widgets"][0]["id"],
                        "needsYou": False, "done": True},
        }

        self.assertEqual(self.request(mobile_port, path, admin_token, registration)[0], 401)
        self.assertEqual(self.request(admin_port, "/v1/notifications", admin_token, registration)[0], 404)
        wrong_list = dict(registration, options=dict(registration["options"], viewID=str(uuid.uuid4())))
        self.assertEqual(self.request(mobile_port, path, self.mobile, wrong_list)[0], 409)
        invalid = dict(registration, options=dict(registration["options"], deviceToken="nothex"))
        self.assertEqual(self.request(mobile_port, path, self.mobile, invalid)[0], 400)
        self.assertEqual(self.request(mobile_port, path, self.mobile, dict(registration, padding="a" * 4096))[0], 413)
        self.assertEqual(self.request(mobile_port, path, self.mobile, registration),
                         (200, {"registered": True, "deliveryConfigured": False}))

        subscriptions = self.profile / "notification-subscriptions.json"
        self.assertEqual(subscriptions.stat().st_mode & 0o777, 0o600)
        self.assertIn(token, subscriptions.read_text())
        self.assertNotIn(self.mobile, subscriptions.read_text())
        self.assertNotIn(token, json.dumps(self.feed()[1]))
        self.stop()
        self.start()
        self.assertIn(token, subscriptions.read_text())
        removal = dict(registration, options=None, revision=2)
        self.assertEqual(self.request(self.registry["mobilePort"], path, self.mobile, removal),
                         (200, {"registered": False, "deliveryConfigured": False}))
        self.assertNotIn(token, subscriptions.read_text())
        self.stop()
        self.start()
        self.assertEqual(self.request(self.registry["mobilePort"], path, self.mobile, registration)[0], 409)
        self.assertNotIn(token, subscriptions.read_text())

        renewal = dict(registration, revision=3)
        self.assertEqual(self.request(self.registry["mobilePort"], path, self.mobile, renewal)[0], 200)
        admin_port, admin_token = self.registry["adminPort"], self.registry["adminToken"]
        configuration = self.request(admin_port, "/v1/state", admin_token)[1]["state"]["configuration"]
        configuration["publishing"]["enabled"] = False
        self.assertEqual(self.request(admin_port, "/v1/configuration", admin_token,
                         {"expectedRevision": configuration["revision"], "configuration": configuration})[0], 200)
        self.assertNotIn(token, subscriptions.read_text())

    def test_extracted_runtime_runs_without_its_build_tree(self):
        distribution = self.root / "distribution"
        distribution.mkdir()
        binary = distribution / "fleetbridge"
        shutil.copy2(self.binary, binary)
        self.start(binary)
        self.assertEqual(self.feed()[1]["widgets"][0]["payload"]["rows"][0]["session"]["title"], "Fixture task")


if __name__ == "__main__":
    unittest.main()
