#!/usr/bin/env python3
"""Wokintosh protocol-v1 collector. Python 3.10+, macOS/Linux, stdlib only."""
import argparse
import base64
import binascii
import copy
import fcntl
import hashlib
import heapq
import json
import math
import os
from pathlib import Path
import platform
import re
import selectors
import shlex
import shutil
import socket
import stat
import struct
try:
    import sqlite3
except ImportError:
    sqlite3 = None  # Some portable Python builds omit the optional SQLite module.
import subprocess
import sys
import tempfile
import time
import uuid
from datetime import datetime, timezone, timedelta
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from urllib.parse import urlsplit, parse_qsl, quote, unquote

COLLECTOR_VERSION = '2.1.21'
MAX_COLLECTOR_BYTES = 1024 * 1024

MAX_LOG_BYTES = 2 * 1024 * 1024
MAX_SHARED_SOURCES_BYTES = 1024 * 1024
MAX_SHARED_ARTWORK_BYTES = 128 * 1024
NOW_PLAYING_ACTIONS = {
    'play': ('Play', 'CanPlay'), 'pause': ('Pause', 'CanPause'),
    'next': ('Next', 'CanGoNext'), 'previous': ('Previous', 'CanGoPrevious'),
}
NOW_PLAYING_RESPONSES = ('ok', 'denied', 'unavailable', 'error')
NOW_PLAYING_STARTUPS = ('atLogin', 'manual', 'approvalRequired')
NOW_PLAYING_CONTROL_TIMEOUT = 4
NOW_PLAYING_UNIT = 'fleetbridge-now-playing.service'
DBUS_NAME = 'org.freedesktop.DBus'
DBUS_PATH = '/org/freedesktop/DBus'
MPRIS_PREFIX = 'org.mpris.MediaPlayer2.'
MPRIS_PLAYER = MPRIS_PREFIX + 'Player'
MPRIS_PATH = '/org/mpris/MediaPlayer2'
STALE_SECONDS = 1800
MARKER = 'wokintosh-observer'
CACHE_VERSION = 5
MAX_CACHE_BYTES = 1024 * 1024
MAX_CACHE_ENTRIES = 512
SCAN_GAP = {'_wokintosh_scan_gap': True}
SESSION_FIELDS = ('id', 'provider', 'title', 'project', 'state', 'updatedAt', 'activity', 'parentId', 'isHelper', 'goalBlocked', 'openURLs', 'background')
MAX_BACKGROUND_TASKS = 64
BACKGROUND_STATUSES = {'running', 'completed', 'failed', 'cancelled', 'ended', 'unknown', 'needsAttention'}
BACKGROUND_ACTIVE = {'running', 'unknown', 'needsAttention'}
STATES = {'working', 'needsAttention', 'blocked', 'idle', 'finished', 'unknown'}
HOOK_EVENT_FIELDS = ('hook_event_name', 'session_id', 'sessionId', 'agent_id', 'tool_name',
                     'call_id', 'tool_use_id', 'notification_type', '_observedAt')
MAX_PENDING_INPUTS = 128
MAX_HOOK_EVENTS = 64
HOOK_STATE_VERSION = 1
MAX_GOAL_MARKERS = 512
MAX_GOAL_MARKER_BYTES = 4096
MAX_LEGACY_GOAL_MARKER_BYTES = 128 * 1024
GOAL_MARKER_FIELDS = tuple(field for field in SESSION_FIELDS if field not in ('background', 'goalBlocked', 'openURLs')) + (
    '_goalSource', '_goalId', '_codexThreadID', '_bridgeSessionID', '_codexInternalReview',
)
CODEX_BLOCKED_STATUSES = {'blocked', 'paused', 'usage_limited', 'budget_limited'}
CODEX_GOAL_STATUSES = CODEX_BLOCKED_STATUSES | {'active', 'complete'}


# Antigravity and OpenCode are observational integrations, fixture-tested only.
ADDITIONAL_PROVIDERS = ('antigravity', 'opencode')
PROVIDERS = ('codex', 'claude') + ADDITIONAL_PROVIDERS
MAX_PROVIDER_BYTES = 256 * 1024
MAX_PROVIDER_SESSIONS = 256
ANTIGRAVITY_EVENTS = ('SessionStart', 'PreInvocation', 'PostInvocation', 'PreToolUse', 'PostToolUse', 'Stop')
OPENCODE_EVENTS = ('session.created', 'session.renamed', 'session.forked', 'session.deleted',
                   'session.execution.started', 'session.execution.succeeded', 'session.execution.failed',
                   'session.execution.interrupted', 'session.idle', 'session.tool.called', 'session.tool.success',
                   'session.tool.failed', 'session.step.started', 'session.shell.started', 'session.shell.ended',
                   'permission.asked', 'permission.replied')


def bounded_text(path, limit=MAX_PROVIDER_BYTES, dir_fd=None):
    """Read one regular, non-symlink file; never block on a FIFO or follow state links."""
    descriptor = None
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NONBLOCK | getattr(os, 'O_NOFOLLOW', 0), dir_fd=dir_fd)
        info = os.fstat(descriptor)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            return None
        with os.fdopen(descriptor, 'rb') as stream:
            descriptor = None
            raw = stream.read(limit + 1)
        return raw.decode('utf-8') if len(raw) <= limit else None
    except (OSError, ValueError, UnicodeDecodeError):
        return None
    finally:
        if descriptor is not None:
            os.close(descriptor)


def bounded_json(path, limit=MAX_PROVIDER_BYTES, dir_fd=None):
    content = bounded_text(path, limit, dir_fd)
    try:
        return json.loads(content) if content is not None else None
    except (ValueError, RecursionError):
        return None


def safe_home_path(path, home):
    """Provider paths must remain under the selected home, without symlink components."""
    try:
        path, home = Path(path).absolute(), Path(home).absolute()
        parts = path.relative_to(home).parts
        current = home
        for part in parts:
            if part in ('.', '..'):
                return False
            current = current / part
            if current.is_symlink():
                return False
        return path.resolve().is_relative_to(home.resolve())
    except (OSError, ValueError, RuntimeError):
        return False


def antigravity_path(event, home):
    identity = canonical_thread_id(event.get('conversationId'))
    raw = event.get('transcriptPath')
    if not identity or not isinstance(raw, str) or len(raw) > 4096 or not raw.startswith('/'):
        return None
    path = Path(raw)
    for flavor in ('antigravity', 'antigravity-cli'):
        expected = home / '.gemini' / flavor / 'brain' / identity / '.system_generated/logs/transcript.jsonl'
        if path == expected and safe_home_path(path, home):
            return path
    return None


def discover_antigravity(home, now):
    """Only documented filenames identify sessions; transcript contents are not a public schema."""
    result = []
    for flavor in ('antigravity', 'antigravity-cli'):
        root = home / '.gemini' / flavor / 'brain'
        if not safe_home_path(root, home):
            continue
        try:
            with os.scandir(root) as entries:
                for index, entry in enumerate(entries):
                    if index >= MAX_PROVIDER_SESSIONS:
                        break
                    identity = canonical_thread_id(entry.name)
                    if not identity or not entry.is_dir(follow_symlinks=False):
                        continue
                    path = Path(entry.path) / '.system_generated/logs/transcript.jsonl'
                    if not safe_home_path(path, home):
                        continue
                    try:
                        info = path.stat()
                        if not stat.S_ISREG(info.st_mode):
                            continue
                        updated = parse_time(info.st_mtime, now)
                        if not 0 <= (now - updated).total_seconds() < 7 * 86400:
                            continue
                        session = base_session(identity, 'antigravity', '', updated)
                        session['activity'] = 'Lifecycle hooks not observed'
                        result.append(session)
                    except OSError:
                        continue
        except OSError:
            continue
    return result


def apply_antigravity_titles(home, rows):
    """Use only saved title metadata for already-discovered conversation UUIDs."""
    if sqlite3 is None:
        return
    by_id = {row['id']: row for row in rows if row['provider'] == 'antigravity' and canonical_thread_id(row['id'])}
    if not by_id:
        return
    identities = sorted(by_id, key=lambda identity: by_id[identity]['updatedAt'], reverse=True)[:2 * MAX_PROVIDER_SESSIONS]
    placeholders = ','.join('?' for _ in identities)
    titles = {}
    for flavor in ('antigravity-cli', 'antigravity'):
        database = home / '.gemini' / flavor / 'conversation_summaries.db'
        if not safe_home_path(database, home) or not database.is_file():
            continue
        connection = None
        try:
            deadline = time.monotonic() + 0.12
            # Read committed WAL updates so a live rename shows up on the next snapshot.
            connection = sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=0.03, isolation_level=None)
            connection.set_progress_handler(lambda: time.monotonic() >= deadline, 512)
            connection.execute('PRAGMA query_only=ON')
            connection.execute('PRAGMA trusted_schema=OFF')
            connection.execute('BEGIN')
            if connection.execute("SELECT type FROM sqlite_master WHERE name='conversation_summaries'").fetchone() != ('table',):
                continue
            saved = connection.execute(f"""SELECT conversation_id, title,
                CASE WHEN typeof(last_modified_time)='text' AND length(last_modified_time)<=64 THEN last_modified_time END
                FROM conversation_summaries
                WHERE conversation_id IN ({placeholders}) AND typeof(title)='text'
                AND length(CAST(title AS BLOB)) BETWEEN 1 AND 4096 LIMIT ?""",
                (*identities, len(identities) + 1)).fetchall()
            if len(saved) > len(identities):
                continue
            for identity, title, modified in saved:
                title = clean(title, 90)
                if not title.isprintable() or title.casefold() in ('untitled', '(untitled)'):
                    continue
                date = parse_time(modified, datetime.min.replace(tzinfo=timezone.utc))
                if identity not in titles or date > titles[identity][0]:
                    titles[identity] = (date, title)
        except (OSError, ValueError, sqlite3.Error):
            continue
        finally:
            if connection is not None:
                connection.close()
    for identity, (_, title) in titles.items():
        by_id[identity]['title'] = title


def explicit_https_url(value, provider=None, identity=None):
    """User-supplied navigation metadata only: no auth, credential queries, fragments or controls."""
    if (not isinstance(value, str) or not 1 <= len(value) <= 2048 or
            re.search(r'[\s\x00-\x1f\x7f\ud800-\udfff]', value) or '\\' in value):
        return None
    try:
        parsed = urlsplit(value)
        if (parsed.scheme != 'https' or not parsed.hostname or parsed.username is not None or
                parsed.password is not None or parsed.fragment or
                (parsed.port is not None and not 1 <= parsed.port <= 65535)):
            return None
        if re.search(r'[\x00-\x1f\x7f]', unquote(value)) or '%' in parsed.hostname:
            return None
        query = parse_qsl(parsed.query, keep_blank_values=True, max_num_fields=16)
        if any(re.search(r'(token|password|passwd|secret|auth|credential|apikey|signature|^sig$|^code$)',
                         re.sub(r'[^a-z0-9]', '', key.lower())) or len(key) > 64 or len(item) > 512
               for key, item in query):
            return None
        decoded_path = parsed.path
        for _ in range(8):
            decoded = unquote(decoded_path)
            if decoded == decoded_path:
                break
            decoded_path = decoded
        if '%' in decoded_path or '\\' in decoded_path or re.search(r'[\s\x00-\x1f\x7f]', decoded_path):
            return None
        segments = []
        for segment in decoded_path.split('/'):
            if segment == '..':
                if segments:
                    segments.pop()
            elif segment and segment != '.':
                segments.append(segment)
        if segments and segments[0].lower() in ('auth', 'oauth', 'login'):
            return None
        if provider == 'antigravity':
            if (parsed.hostname != 'antigravity.google.com' or parsed.port not in (None, 443) or
                    re.fullmatch(r'/r/[A-Za-z0-9._~-]{1,256}', decoded_path) is None or
                    decoded_path.split('/')[-1] in ('.', '..') or
                    query != [('p', 'c/' + str(identity))] or not canonical_thread_id(identity)):
                return None
        parsed.hostname.encode('idna')
        return value
    except (ValueError, UnicodeError):
        return None


def additional_provider_links(state_dir):
    value = bounded_json(state_dir / 'provider-links.json')
    if (not isinstance(value, dict) or value.get('version') != 1 or
            not isinstance(value.get('sessions'), list) or len(value['sessions']) > MAX_PROVIDER_SESSIONS):
        return {}
    links = {}
    for entry in value['sessions']:
        if not isinstance(entry, dict) or entry.get('provider') not in ADDITIONAL_PROVIDERS:
            continue
        identity = entry.get('id')
        if not isinstance(identity, str) or not identity or identity != clean(identity, 180):
            continue
        targets = {platform: {'primary': target} for platform in ('macOS', 'iOS')
                   if (target := explicit_https_url(entry.get(platform), entry['provider'], identity)) is not None}
        if targets:
            links[(entry['provider'], identity)] = targets
    return links


def provider_text(value, limit=90):
    """Display strings contain Unicode scalars; escaped lone surrogates cannot reach Swift."""
    return clean(re.sub(r'[\ud800-\udfff]', '\ufffd', str(value or '')), limit)


def opencode_identity(value):
    return value if isinstance(value, str) and re.fullmatch(r'ses[A-Za-z0-9_-]{1,176}', value) else None


def provider_event_id(value):
    return value if isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9_.:-]{1,180}', value) else None


def opencode_durable(value):
    if (not isinstance(value, dict) or not provider_event_id(value.get('aggregateID')) or
            type(value.get('seq')) is not int or not 0 <= value['seq'] <= 2**53 - 1 or
            type(value.get('version')) is not int or not 1 <= value['version'] <= 1000000):
        return None
    return {key: value[key] for key in ('aggregateID', 'seq', 'version')}


@contextmanager
def provider_hook_store(home, state_dir, wait_seconds=0.2):
    """Pin private directories with no-follow descriptors; lock contention is bounded."""
    root_fd = hooks_fd = lock_fd = None
    try:
        if state_dir.is_symlink() or (state_dir.is_relative_to(home) and not safe_home_path(state_dir, home)):
            raise ValueError('Unsafe observer state directory')
        state_dir.mkdir(parents=True, exist_ok=True)
        flags = os.O_RDONLY | os.O_DIRECTORY | getattr(os, 'O_NOFOLLOW', 0)
        root_fd = os.open(state_dir, flags)
        if os.fstat(root_fd).st_uid != os.getuid():
            raise ValueError('Observer state directory has a different owner')
        lock_fd = os.open('.provider-hook.lock', os.O_RDWR | os.O_CREAT | os.O_NONBLOCK |
                          getattr(os, 'O_NOFOLLOW', 0), 0o600, dir_fd=root_fd)
        info = os.fstat(lock_fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
            raise ValueError('Observer lock must be an owned regular file')
        deadline = time.monotonic() + wait_seconds
        while True:
            try:
                fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise ValueError('Observer lock unavailable') from None
                time.sleep(0.01)
        try:
            os.mkdir('hooks', mode=0o700, dir_fd=root_fd)
        except FileExistsError:
            pass
        hooks_fd = os.open('hooks', flags, dir_fd=root_fd)
        if os.fstat(hooks_fd).st_uid != os.getuid():
            raise ValueError('Observer hooks directory has a different owner')
        yield hooks_fd
    finally:
        for descriptor in (hooks_fd, lock_fd, root_fd):
            if descriptor is not None:
                os.close(descriptor)


def provider_atomic_json(directory_fd, name, value):
    temporary = '.wokintosh-' + uuid.uuid4().hex
    descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL |
                         getattr(os, 'O_NOFOLLOW', 0), 0o600, dir_fd=directory_fd)
    try:
        with os.fdopen(descriptor, 'w') as stream:
            json.dump(value, stream, ensure_ascii=True, separators=(',', ':'))
            stream.write('\n')
        os.replace(temporary, name, src_dir_fd=directory_fd, dst_dir_fd=directory_fd)
    finally:
        try:
            os.unlink(temporary, dir_fd=directory_fd)
        except FileNotFoundError:
            pass


def hook_summaries(state_dir):
    """A linked hooks directory is not a source; reads stay pinned to the opened directory."""
    descriptor = None
    try:
        if state_dir.is_symlink():
            return
        descriptor = os.open(state_dir / 'hooks', os.O_RDONLY | os.O_DIRECTORY | getattr(os, 'O_NOFOLLOW', 0))
        with os.scandir(descriptor) as entries:
            for entry in entries:
                if entry.name.endswith('.json') and entry.is_file(follow_symlinks=False):
                    yield bounded_json(entry.name, MAX_CACHE_BYTES, dir_fd=descriptor)
    except OSError:
        return
    finally:
        if descriptor is not None:
            os.close(descriptor)


def normalized_opencode_private(value):
    watermarks = value.get('_opencodeWatermarks', {})
    ids = value.get('_opencodeEventIDs', [])
    if not isinstance(watermarks, dict) or len(watermarks) > 8 or not isinstance(ids, list) or len(ids) > 64:
        return None
    result = {}
    for aggregate, item in watermarks.items():
        durable = opencode_durable(dict(item, aggregateID=aggregate)) if isinstance(item, dict) else None
        if durable is None or not provider_event_id(item.get('eventID')):
            return None
        result[aggregate] = {key: item[key] for key in ('seq', 'version', 'eventID')}
    if any(not provider_event_id(item) for item in ids):
        return None
    return dict(_opencodeWatermarks=result, _opencodeEventIDs=list(ids),
                _opencodeDeleted=value.get('_opencodeDeleted') is True,
                _opencodeHumanFork=value.get('_opencodeHumanFork') is True)


def ingest_additional_hook(provider, event, home, state_dir, now):
    """Normalize documented provider envelopes, persisting only body-free lifecycle metadata."""
    durable, event_id, human_fork = None, None, False
    if provider == 'antigravity':
        if antigravity_path(event, home) is None or event.get('hook_event_name') not in ANTIGRAVITY_EVENTS:
            return
        identity = event['conversationId']
        name, at = event['hook_event_name'], now
        paths = event.get('workspacePaths')
        cwd = paths[0] if isinstance(paths, list) and paths and isinstance(paths[0], str) and paths[0].startswith('/') else ''
        title, parent = None, None  # The public hook contract does not identify subagent parents.
        data = event
    else:
        name = event.get('type')
        if name not in OPENCODE_EVENTS + ('wokintosh.session.discovered',):
            return
        data = event.get('data')
        if not isinstance(data, dict) or not opencode_identity(data.get('sessionID')):
            return
        identity = data['sessionID']
        at = parse_time(event.get('created'), None)
        if at is None or (at - now).total_seconds() > 60:
            return
        event_id = provider_event_id(event.get('id'))
        if name != 'wokintosh.session.discovered' and event_id is None:
            return
        if 'durable' in event:
            durable = opencode_durable(event['durable'])
            if durable is None:
                return
        if name == 'permission.replied' and data.get('reply') not in ('once', 'always', 'reject'):
            return
        location = data.get('location', event.get('location'))
        cwd = location.get('directory', '') if isinstance(location, dict) else ''
        cwd = cwd if isinstance(cwd, str) and cwd.startswith('/') else ''
        title = data.get('title') if isinstance(data.get('title'), str) else None
        human_fork = name == 'session.forked' or data.get('fork') is True or isinstance(data.get('fork'), dict)
        parent = opencode_identity(data.get('parentID'))
        parent = parent if parent != identity and not human_fork else None
    name_hash = hashlib.sha256((provider + '\0' + identity).encode()).hexdigest() + '.json'
    with provider_hook_store(home, state_dir) as hooks_fd:
        raw = bounded_json(name_hash, dir_fd=hooks_fd)
        session = valid_session(raw, provider)
        exists = session is not None
        if raw is not None and session is None:
            return  # Corrupt summaries must not discard ordering/deletion evidence.
        if session is None:
            session = base_session(identity, provider, cwd, at, title, parent)
        metadata_only = name in ('wokintosh.session.discovered', 'session.renamed', 'session.forked')
        if provider == 'opencode':
            private = normalized_opencode_private(session)
            if private is None or private['_opencodeDeleted']:
                return  # A deleted provider identity cannot be revived by delayed bootstrap/events.
            session.update(private)
            if event_id and event_id in session['_opencodeEventIDs']:
                return
            if durable:
                aggregate = durable['aggregateID']
                previous = session['_opencodeWatermarks'].get(aggregate)
                if previous and durable['seq'] <= previous['seq']:
                    return
                if previous is None and len(session['_opencodeWatermarks']) >= 8:
                    return
                session['_opencodeWatermarks'][aggregate] = dict(seq=durable['seq'], version=durable['version'], eventID=event_id)
            elif session['_opencodeWatermarks'] and not metadata_only and name not in ('permission.asked', 'permission.replied', 'session.idle'):
                return  # Unsequenced compatibility traffic cannot supersede durable lifecycle evidence.
            elif exists and not metadata_only and at < parse_time(session['updatedAt'], at):
                return
            if event_id:
                session['_opencodeEventIDs'] = (session['_opencodeEventIDs'] + [event_id])[-64:]
            if human_fork or session.get('_opencodeHumanFork'):
                session.update(_opencodeHumanFork=True, parentId=None, isHelper=False)
                parent = None
        elif exists and at < parse_time(session['updatedAt'], at):
            return
        at = max(at, parse_time(session['updatedAt'], at))
        if title:
            session['title'] = provider_text(title, 90)
        if cwd:
            session['project'] = provider_text(Path(cwd).name, 90)
        if parent:
            session.update(parentId=parent, isHelper=True)
        def save():
            normalized = valid_session(session, provider)
            if normalized:
                provider_atomic_json(hooks_fd, name_hash, normalized)
        if metadata_only:
            save()
            return
        state, activity = 'unknown', 'Lifecycle state unavailable'
        calls, unknown = pending_input_state(session)
        if provider == 'antigravity':
            if name == 'SessionStart':
                if exists:
                    return
                state, activity = 'idle', 'Waiting for a task'
            elif name in ('PreInvocation', 'PostInvocation', 'PreToolUse', 'PostToolUse'):
                state, activity = 'working', 'Working'
            elif name == 'Stop':
                reason, fully_idle = data.get('terminationReason'), data.get('fullyIdle')
                if reason in ('error', 'max_steps_exceeded'):
                    state, activity = 'needsAttention', 'Agent stopped before completion'
                elif reason == 'model_stop' and fully_idle is True:
                    state, activity = 'finished', 'Turn completed'
                if fully_idle is False:
                    session['background'] = dict(version=1, foregroundState=state, foregroundUpdatedAt=stamp(at), tasks=[], incomplete=True)
                elif fully_idle is True:
                    session.pop('background', None)
        else:
            if name == 'session.deleted':
                session.update(_opencodeDeleted=True, state='unknown', activity='', updatedAt=stamp(at), title='', project='', parentId=None, isHelper=False)
                session.pop('background', None)
                session.pop('_pendingInput', None)
                save()
                return
            if name == 'session.idle' and exists and session['state'] in ('finished', 'needsAttention'):
                save()
                return
            if name == 'session.created':
                if exists:
                    save()
                    return
                state, activity = 'idle', 'Waiting for a task'
            elif name in ('session.execution.started', 'session.step.started', 'session.tool.called', 'session.tool.success', 'session.tool.failed', 'session.shell.started'):
                state, activity = 'working', 'Working'
            elif name == 'session.execution.succeeded':
                state, activity = 'finished', 'Turn completed'
            elif name == 'session.execution.failed':
                state, activity = 'needsAttention', 'Agent error'
            elif name in ('session.execution.interrupted', 'session.idle'):
                state, activity = 'idle', 'Waiting for a task'
            elif name == 'permission.asked':
                request = provider_event_id(data.get('id'))
                if request is None:
                    return
                calls[request] = stamp(at)
                state, activity = 'needsAttention', 'Approval needed'
            elif name == 'permission.replied':
                request = provider_event_id(data.get('requestID'))
                if request not in calls:
                    return
                calls.pop(request)
                state, activity = 'unknown', 'Awaiting execution activity'
            if name == 'session.shell.started':
                session['background'] = dict(version=1, foregroundState=state, foregroundUpdatedAt=stamp(at), tasks=[], incomplete=True)
            if name.startswith('session.execution.'):
                calls, unknown = {}, None
        if calls or unknown:
            state, activity = 'needsAttention', 'Approval needed'
        set_pending_input(session, calls, unknown)
        session.update(state=state, activity=activity, updatedAt=stamp(at))
        if session.get('background'):
            session['background'].update(foregroundState=state, foregroundUpdatedAt=stamp(at))
        save()


def antigravity_hook_config(command, existing):
    result = copy.deepcopy(existing)
    owned = result.get(MARKER)
    if owned is not None:
        if not isinstance(owned, dict):
            raise ValueError('Existing Wokintosh hook name is occupied; settings were not changed')
        handlers = []
        for name, entries in owned.items():
            if name == 'enabled' and isinstance(entries, bool):
                continue
            if name not in ANTIGRAVITY_EVENTS or not isinstance(entries, list):
                raise ValueError('Existing Wokintosh hook name is occupied; settings were not changed')
            for entry in entries:
                if not isinstance(entry, dict):
                    raise ValueError('Invalid existing observer; settings were not changed')
                handlers.extend(entry.get('hooks', []) if name in ('PreToolUse', 'PostToolUse') else [entry])
        if not handlers or not all(observer_handler(handler) for handler in handlers):
            raise ValueError('Existing Wokintosh hook name is occupied; settings were not changed')
    entry = {}
    for name in ANTIGRAVITY_EVENTS:
        handler = dict(type='command', command=command + ' --event ' + name + ' # ' + MARKER, timeout=3)
        entry[name] = [dict(matcher='*', hooks=[handler])] if name in ('PreToolUse', 'PostToolUse') else [handler]
    if owned is not None and 'enabled' in owned:
        entry['enabled'] = owned['enabled']
    result[MARKER] = entry
    return result


def opencode_plugin_source(command):
    """V2 server plugin: subscribe to public events; never register an interception hook."""
    source = r'''// wokintosh-observer: metadata only; requires OpenCode V2.
import { Plugin } from "@opencode/plugin";
import { spawn } from "node:child_process";
const argv = __ARGV__;
const types = __TYPES__;
const identity = value => typeof value === "string" && Array.from(value).length <= 180 ? value : undefined;
const short = (value, limit = 180) => typeof value === "string" ? Array.from(value).slice(0, limit).join("").replace(/[\uD800-\uDFFF]/gu, "�") : undefined;
function emit(event) {
  return new Promise((resolve) => {
    const child = spawn(argv[0], argv.slice(1), { stdio: ["pipe", "ignore", "ignore"], shell: false });
    const timer = setTimeout(() => { child.kill(); resolve(); }, 2500);
    child.on("error", () => { clearTimeout(timer); resolve(); });
    child.on("close", () => { clearTimeout(timer); resolve(); });
    child.stdin.on("error", () => {});
    child.stdin.end(JSON.stringify(event));
  });
}
function metadata(info) {
  return { sessionID: identity(info.id), title: short(info.title, 90), parentID: identity(info.parentID), fork: info.fork != null,
           location: { directory: short(info.location?.directory, 4096) } };
}
export default Plugin.define({
  id: "wokintosh-observer",
  async setup(ctx) {
    const controller = new AbortController();
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ types, signal: controller.signal })) {
          if (controller.signal.aborted) break;
          const data = event.data ?? {};
          await emit({ id: identity(event.id), type: event.type, created: event.created,
            durable: event.durable ? { aggregateID: identity(event.durable.aggregateID), seq: event.durable.seq, version: event.durable.version } : undefined,
            location: { directory: short(event.location?.directory, 4096) },
            data: { sessionID: identity(data.sessionID), title: short(data.title, 90), parentID: identity(data.parentID),
                    id: identity(data.id), requestID: identity(data.requestID), reply: short(data.reply, 16), fork: data.fork != null,
                    location: data.location ? { directory: short(data.location.directory, 4096) } : undefined } });
        }
      } catch {} // Provider shutdown or an unavailable stream is absence of evidence, never Done.
    })();
    void (async () => {
      try {
        const page = await ctx.session.list({ directory: ctx.location.directory, limit: 20 });
        for (const info of (page.data ?? []).slice(0, 20)) {
          if (controller.signal.aborted) break;
          await emit({ type: "wokintosh.session.discovered", created: info.time?.updated ?? Date.now(), data: metadata(info) });
        }
      } catch {} // Discovery failure leaves existing lifecycle evidence unchanged.
    })();
    return () => controller.abort();
  },
});
'''
    return source.replace('__ARGV__', json.dumps(shlex.split(command))).replace('__TYPES__', json.dumps(OPENCODE_EVENTS))


def opencode_config_text(text, plugin):
    """Insert one plugin while retaining JSONC comments, formatting, and every policy byte."""
    if len(text.encode()) > MAX_PROVIDER_BYTES:
        raise ValueError('OpenCode configuration is too large; settings were not changed')
    # Mask comments without changing character offsets. Strings remain byte-for-byte intact.
    tokens = list(re.finditer(r'"(?:\\.|[^"\\])*"|//[^\r\n]*|/\*[\s\S]*?\*/|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?|true|false|null|[{}\[\]:,]', text))
    previous_end = 0
    for token in tokens:
        if text[previous_end:token.start()].strip():
            raise ValueError('OpenCode configuration contains invalid syntax; settings were not changed')
        previous_end = token.end()
    if text[previous_end:].strip():
        raise ValueError('OpenCode configuration contains invalid syntax; settings were not changed')
    masked = list(text)
    for token in tokens:
        if token.group().startswith(('/', '/*')):
            masked[token.start():token.end()] = ['\n' if char == '\n' else ' ' for char in token.group()]
    syntax = [token for token in tokens if not token.group().startswith('/')]
    for index, token in enumerate(syntax[:-1]):
        if token.group() == ',' and syntax[index + 1].group() in (']', '}'):
            masked[token.start()] = ' '
    def unique_keys(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError('Duplicate configuration keys; settings were not changed')
            result[key] = value
        return result
    try:
        existing = json.loads(''.join(masked), object_pairs_hook=unique_keys)
    except (ValueError, RecursionError):
        raise ValueError('OpenCode configuration must be valid JSON or JSONC; settings were not changed') from None
    if not isinstance(existing, dict) or not isinstance(existing.get('plugins', []), list):
        raise ValueError('OpenCode settings require a plugins array; settings were not changed')
    plugins = existing.get('plugins', [])
    if plugin in plugins or any(isinstance(item, dict) and item.get('package') == plugin for item in plugins):
        return text
    depth = 0
    for index, token in enumerate(syntax):
        word = token.group()
        if depth == 1 and word.startswith('"') and json.loads(word) == 'plugins' and syntax[index + 1].group() == ':':
            start = index + 2
            if syntax[start].group() != '[':
                raise ValueError('OpenCode settings require a plugins array; settings were not changed')
            level = 0
            for end in range(start, len(syntax)):
                item = syntax[end].group()
                if item in ('[', '{'):
                    level += 1
                elif item in (']', '}'):
                    level -= 1
                if level == 0:
                    previous = syntax[end - 1].group()
                    separator = ',' if plugins and previous != ',' else ''
                    position = syntax[end].start()
                    return text[:position] + separator + '\n    ' + json.dumps(plugin) + '\n  ' + text[position:]
        if word in ('{', '['):
            depth += 1
        elif word in ('}', ']'):
            depth -= 1
    # Add a top-level property before the final closing brace, respecting trailing commas.
    position = syntax[-1].start()
    separator = ',' if existing and syntax[-2].group() != ',' else ''
    insertion = separator + '\n  "plugins": [' + json.dumps(plugin) + ']\n'
    return text[:position] + insertion + text[position:]


def install_additional_hooks(provider, home, state_dir, command, dry_run):
    changes = {}
    if provider == 'antigravity':
        config = home / '.gemini/config/hooks.json'
        if not safe_home_path(config, home):
            raise ValueError('Provider configuration uses a symlink or unsafe path; settings were not changed')
        existing = bounded_json(config) if config.exists() else {}
        if not isinstance(existing, dict):
            raise ValueError('Existing hook settings must be a bounded JSON object; settings were not changed')
        changes[config] = json.dumps(antigravity_hook_config(command, existing), indent=2) + '\n'
    else:
        config = home / '.config/opencode/opencode.json'
        alternate = config.with_suffix('.jsonc')
        if alternate.exists():
            if config.exists():
                raise ValueError('Both OpenCode global JSON and JSONC settings exist; choose a single source before installing')
            config = alternate
        if not safe_home_path(config, home):
            raise ValueError('Provider configuration uses a symlink or unsafe path; settings were not changed')
        if config.exists() and (not config.is_file() or config.stat().st_size > MAX_PROVIDER_BYTES):
            raise ValueError('OpenCode configuration is unavailable or too large; settings were not changed')
        original = bounded_text(config) if config.exists() else '{}\n'
        if original is None:
            raise ValueError('OpenCode configuration is unavailable; settings were not changed')
        plugin = home / '.local/share/wokintosh/opencode-observer'
        updated = opencode_config_text(original, str(plugin))
        changes[plugin / 'index.js'] = opencode_plugin_source(command)
        changes[plugin / 'package.json'] = json.dumps(dict(name='wokintosh-observer', version=COLLECTOR_VERSION,
            type='module', exports='./index.js', dependencies={'@opencode/plugin': 'latest'}), indent=2) + '\n'
        changes[config] = updated
    # Validate and capture every bounded regular file before any backup or replacement.
    originals = {}
    for path in changes:
        if not safe_home_path(path, home):
            raise ValueError('Provider installation path is unsafe; settings were not changed')
        previous = bounded_text(path) if path.exists() else None
        if path.exists() and previous is None:
            raise ValueError('Provider installation file is unavailable or too large; settings were not changed')
        originals[path] = previous
        if path.name == 'package.json' and previous is not None:
            try:
                package = json.loads(previous)
            except ValueError:
                package = None
            if not isinstance(package, dict) or package.get('name') != MARKER:
                raise ValueError('Plugin package path contains unrelated settings; settings were not changed')
        if path.name == 'index.js' and previous is not None and MARKER not in previous:
            raise ValueError('Plugin path contains unrelated code; settings were not changed')
    for path, content in changes.items():
        if originals[path] == content:
            continue
        if dry_run:
            print(f'Wokintosh dry run: update {path}', file=sys.stderr)
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        if path.exists():
            shutil.copy2(path, path.with_name(path.name + '.wokintosh-backup-' + str(time.time_ns())))
        fd, temporary = tempfile.mkstemp(prefix='.wokintosh-', dir=path.parent)
        try:
            with os.fdopen(fd, 'w') as stream:
                stream.write(content)
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    print(f'{"Prepared" if dry_run else "Installed"} observational {provider} observer (Untested). Restart provider sessions/server to load it. Configuration: {config}')


def stamp(value):
    return value.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')


def parse_time(value, fallback):
    try:
        if isinstance(value, (int, float)):
            return datetime.fromtimestamp(value / 1000 if value > 10**11 else value, timezone.utc)
        return datetime.fromisoformat(str(value).replace('Z', '+00:00')).astimezone(timezone.utc)
    except (ValueError, TypeError, OverflowError, OSError):
        return fallback


def clean(value, limit=100):
    return ' '.join(str(value or '').split())[:limit]


def canonical_thread_id(value):
    if not isinstance(value, str) or len(value) != 36:
        return None
    try:
        return value if str(uuid.UUID(value)) == value.lower() else None
    except ValueError:
        return None


def valid_bridge_id(value):
    return value if isinstance(value, str) and re.fullmatch(r'session_[A-Za-z0-9]{16,128}', value) else None


def claude_process_identity(pid, timeout):
    """Match Claude's process-start token and host/PID namespace, never PID alone."""
    try:
        if platform.system() == 'Linux':
            process = Path('/proc') / str(pid)
            if process.stat().st_uid != os.getuid():
                return None
            fields = (process / 'stat').read_text().rsplit(')', 1)[1].split()
            if fields[0] in ('Z', 'X'):
                return None
            machine = Path('/etc/machine-id').read_text().strip()
            if not re.fullmatch(r'[0-9a-f]{32}', machine):
                return None
            domain = 'linux:' + machine + ':' + os.readlink('/proc/self/ns/pid')
            return fields[19], domain
        if platform.system() == 'Darwin':
            result = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'uid=', '-o', 'state=', '-o', 'lstart='],
                                    env=dict(os.environ, LC_ALL='C', TZ='UTC'), capture_output=True,
                                    text=True, timeout=min(0.2, timeout), check=False)
            fields = result.stdout.strip().split(None, 2)
            if result.returncode == 0 and len(fields) == 3 and fields[0] == str(os.getuid()) and not fields[1].startswith('Z'):
                return fields[2].strip(), 'darwin'
    except (OSError, ValueError, IndexError, subprocess.TimeoutExpired):
        pass
    return None


def live_claude_bridge_links(home, session_ids):
    """Best-effort undocumented registry fallback; IDs never enter collector caches."""
    if not session_ids:
        return {}
    claude_fd = registry_fd = None
    deadline = time.monotonic() + 1.0
    try:
        flags = os.O_RDONLY | os.O_DIRECTORY | getattr(os, 'O_NOFOLLOW', 0)
        claude_fd = os.open(home / '.claude', flags)
        registry_fd = os.open('sessions', flags, dir_fd=claude_fd)
        if any(os.fstat(fd).st_uid != os.getuid() for fd in (claude_fd, registry_fd)):
            return {}
        entries = []
        with os.scandir(registry_fd) as scan:
            for entry in scan:
                entries.append(entry)
                if len(entries) > 256 or time.monotonic() >= deadline:
                    return {}  # A partial scan cannot rule out conflicting associations.
        matches, identities = {}, {}
        for entry in entries:
            if not re.fullmatch(r'[1-9][0-9]{0,9}\.json', entry.name):
                continue
            info = entry.stat(follow_symlinks=False)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
                continue
            record = bounded_json(entry.name, 16384, dir_fd=registry_fd)
            if not isinstance(record, dict):
                continue
            identity, bridge, pid = canonical_thread_id(record.get('sessionId')), valid_bridge_id(record.get('bridgeSessionId')), record.get('pid')
            if (identity not in session_ids or not bridge or type(pid) is not int or not 1 < pid <= 2147483647 or
                    entry.name != str(pid) + '.json' or record.get('kind') != 'interactive'):
                continue
            start, domain = record.get('procStart'), record.get('pidDomain')
            if not isinstance(start, str) or not 0 < len(start) <= 128 or not isinstance(domain, str) or len(domain) > 256:
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return {}
            if pid not in identities:
                identities[pid] = claude_process_identity(pid, remaining)
            if identities[pid] == (start, domain):
                matches.setdefault(identity, set()).add(bridge)
        return {identity: next(iter(bridges)) for identity, bridges in matches.items() if len(bridges) == 1}
    except (OSError, ValueError):
        return {}
    finally:
        for fd in (registry_fd, claude_fd):
            if fd is not None:
                os.close(fd)


# Rex is one transport for OSC 7501. Keep pane IDs and process identities
# private, and combine only structured status with existing provider sessions.
REX_APPS = {'claude-code': 'claude', 'codex': 'codex', 'antigravity': 'antigravity',
            'opencode': 'opencode', 'pi': 'pi'}
OSC_STATUS = {
    'idle': ('idle', 'Waiting for a task', 'ended'),
    'working': ('working', 'Working', 'running'),
    'done': ('finished', 'Turn completed', 'completed'),
    'blocked': ('needsAttention', 'Needs input', 'needsAttention'),
    'error': ('needsAttention', 'Agent error', 'needsAttention'),
}


def rex_osc_enabled(state_dir, home=None):
    if platform.system() not in ('Linux', 'Darwin') or state_dir.is_symlink():
        return False
    marker = state_dir / 'rex-osc-7501'
    try:
        info = marker.lstat()
    except FileNotFoundError:
        return home is None or home == Path.home()
    except OSError:
        return False
    return (info.st_uid == os.getuid() and info.st_mode & 0o077 == 0 and
            bounded_text(marker, 16) == 'enabled\n')


def rex_executable():
    bundled = 'Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex'
    if platform.system() == 'Darwin':
        for folder in (Path('/Applications'), Path.home() / 'Applications'):
            path = folder / bundled
            if path.is_file() and os.access(path, os.X_OK):
                return str(path)
    return shutil.which('rex')


def rex_object_id(value, kind):
    if isinstance(value, str) and value.startswith(kind + ':') and canonical_thread_id(value[len(kind)+1:]):
        return value
    return None


def rex_pid(value):
    return value if type(value) is int and 1 < value <= 2147483647 else None


def bounded_process_output(command, deadline, env=None):
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return None
    try:
        with subprocess.Popen(command,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL, env=env) as process:
            try:
                with selectors.DefaultSelector() as selector:
                    selector.register(process.stdout, selectors.EVENT_READ)
                    output = bytearray()
                    while selector.select(max(0, deadline - time.monotonic())):
                        chunk = os.read(process.stdout.fileno(), 16384)
                        if not chunk:
                            if process.wait(timeout=max(0, deadline - time.monotonic())) == 0:
                                return bytes(output)
                            return None
                        output.extend(chunk)
                        if len(output) > 1024 * 1024 or time.monotonic() >= deadline:
                            break
            finally:
                if process.poll() is None:
                    process.kill()
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass
    return None


def rex_output(command, deadline, timeout='400ms'):
    rex = rex_executable()
    if not rex:
        return None
    # Observe the local server without inheriting a caller's server or pane.
    env = {key: value for key, value in os.environ.items() if not key.startswith('REX_')}
    return bounded_process_output([rex, '--autostart=false', '--timeout=' + timeout, *command],
                                  deadline, env)


def rex_json(command, deadline):
    payload = rex_output(command, deadline)
    try:
        value = json.loads(payload) if payload is not None else None
        return value if isinstance(value, dict) else None
    except (ValueError, RecursionError):
        return None


def linux_process_started_at(start):
    try:
        boot = time.time() - time.clock_gettime(time.CLOCK_BOOTTIME)
        return datetime.fromtimestamp(boot + int(start) / os.sysconf('SC_CLK_TCK'), timezone.utc)
    except (AttributeError, ValueError, OSError, OverflowError):
        return None


def rex_process_started_at(identity):
    start, domain = identity
    if domain == 'darwin':
        try:
            return datetime.strptime(start, '%a %b %d %H:%M:%S %Y').replace(tzinfo=timezone.utc)
        except ValueError:
            return None
    return linux_process_started_at(start) if domain.startswith('linux:') else None


def rex_process_graph(deadline):
    output = bounded_process_output(['/bin/ps', '-ax', '-o', 'pid=,ppid=,uid=,comm='],
                                    min(deadline, time.monotonic() + 0.25))
    if output is None:
        return {}
    result = {}
    for line in output.decode('utf-8', 'replace').splitlines():
        fields = line.split(None, 3)
        if len(fields) != 4 or not all(s.isdecimal() and len(s) <= 10 for s in fields[:3]):
            continue
        pid, ppid, uid = map(int, fields[:3])
        if uid == os.getuid():
            result[pid] = (ppid, Path(fields[3]).name.removesuffix(' (deleted)'))
    return result


def rex_codex_processes(graph, pid):
    if graph.get(pid, (None, None))[1] != 'codex':
        return set()
    owners = {pid}
    for _ in range(4):
        descendants = {child for child, (parent, name) in graph.items()
                       if parent in owners and name == 'codex'}
        if descendants <= owners:
            break
        owners |= descendants
        if len(owners) > 8:
            return set()
    return owners


def rex_rollout_path(path, root):
    if not isinstance(path, str) or not path.startswith(str(root) + '/'):
        return False
    return re.fullmatch(r'rollout-[A-Za-z0-9_-]+\.jsonl', Path(path).name) is not None


def rex_linux_rollouts(pid, root, deadline):
    paths = set()
    descriptors = Path('/proc') / str(pid) / 'fd'
    try:
        with os.scandir(descriptors) as entries:
            for index, entry in enumerate(entries):
                if index >= 256 or time.monotonic() >= deadline:
                    return None
                try:
                    path = os.readlink(entry.path)
                    if not rex_rollout_path(path, root):
                        continue
                    with (descriptors.parent / 'fdinfo' / entry.name).open() as stream:
                        text = stream.read(4096)
                    flags = re.search(r'^flags:\s*([0-7]+)$', text, re.M)
                    if flags and int(flags[1], 8) & os.O_ACCMODE in (os.O_WRONLY, os.O_RDWR):
                        paths.add(path)
                except OSError:
                    continue
    except OSError:
        return None
    return paths


def rex_mac_rollouts(owners, root, deadline):
    output = bounded_process_output(['/usr/sbin/lsof', '-nP', '-a', '-p',
                                     ','.join(map(str, sorted(owners))), '-F0pafn'],
                                    min(deadline, time.monotonic() + 0.35))
    if output is None:
        return None
    paths = set()
    access = None
    for field in output.decode('utf-8', 'surrogateescape').split('\0'):
        field = field.lstrip('\n')
        code, value = field[:1], field[1:]
        if code in ('f', 'p'):
            access = None
        elif code == 'a':
            access = value
        elif code == 'n' and access in ('w', 'u') and rex_rollout_path(value, root):
            paths.add(value)
    return paths


def rex_codex_rollouts(home, pid, deadline, graph):
    """Look only at writable rollout descriptors in the foreground Codex process tree."""
    owners = rex_codex_processes(graph, pid)
    if not owners:
        return set()
    root = home / '.codex' / 'sessions'
    if not safe_home_path(root, home):
        return None
    if platform.system() == 'Darwin':
        paths = rex_mac_rollouts(owners, root, deadline)
    else:
        paths = set()
        for owner in owners:
            result = rex_linux_rollouts(owner, root, deadline)
            if result is None:
                return None
            paths.update(result)
    if paths and owners != rex_codex_processes(rex_process_graph(deadline), pid):
        return None
    return paths


def rex_codex_match(home, pid, process, block, deadline, graph, hook_bindings, known_rollouts):
    observed = rex_codex_rollouts(home, pid, deadline, graph)
    hook = dict(hook_bindings.get(('codex', None, pid, *process), {}))
    for identity, bound_at in hook_bindings.get(('codex', block, pid, *process), {}).items():
        hook[identity] = max(hook.get(identity, bound_at), bound_at)
    if observed:
        if any(path not in known_rollouts for path in observed):
            return None, None, None
        identities = {known_rollouts[path] for path in observed} - {None}
        if len(identities) != 1:
            return None, None, None
        identity = next(iter(identities))
        # A hook recorded after this terminal record can indicate a thread switch,
        # even if the app server has already opened the new rollout.
        binding = hook.get(identity)
        if hook:
            newest = max(hook.values())
            if binding != newest or sum(value == newest for value in hook.values()) != 1:
                return None, None, None
        return identity, binding, 'codexOpenRollout'
    if len(hook) == 1:
        identity, binding = next(iter(hook.items()))
        return identity, binding, 'codexHook'
    return None, None, None


def rex_binding(value):
    if not isinstance(value, dict):
        return None
    block, pid = value.get('block'), rex_pid(value.get('pid'))
    start, domain = value.get('start'), value.get('domain')
    if (block is not None and not rex_object_id(block, 'block')) or not pid:
        return None
    if not isinstance(start, str) or not 0 < len(start) <= 128 or not isinstance(domain, str) or len(domain) > 256:
        return None
    if domain == 'darwin' or (domain.startswith('linux:') and re.fullmatch(r'[0-9]{1,24}', start)):
        return {'block': block, 'pid': pid, 'start': start, 'domain': domain}
    return None


def rex_hook_binding(provider, state_dir):
    # The provider's app server can be a child of the TUI, and Codex can
    # remove terminal environment variables when it launches a hook.
    if provider != 'codex' or not rex_osc_enabled(state_dir) or not rex_executable():
        return None
    block = rex_object_id(os.environ.get('REX_BLOCK'), 'block')
    graph = rex_process_graph(time.monotonic() + 0.2)
    pid, owner = os.getppid(), None
    for _ in range(16):
        if pid not in graph:
            break
        parent, executable = graph[pid]
        if executable == 'codex':
            owner = pid
        elif owner is not None:
            break
        pid = parent
    if owner is None:
        return None
    identity = claude_process_identity(owner, 0.1)
    return rex_binding({'block': block, 'pid': owner, 'start': identity[0],
                        'domain': identity[1]}) if identity else None


def rex_claude_session(home, pid, process):
    path = home / '.claude' / 'sessions' / f'{pid}.json'
    if not safe_home_path(path, home):
        return None
    value = bounded_json(path, 16384)
    if (isinstance(value, dict) and value.get('pid') == pid and value.get('kind') == 'interactive' and
            (value.get('procStart'), value.get('pidDomain')) == process):
        return canonical_thread_id(value.get('sessionId'))
    return None


def rex_antigravity_sessions(home, pid):
    """The live CLI holds the UUID-named presence file for its conversation."""
    if platform.system() != 'Linux':
        return set()
    presence = home / '.gemini' / 'antigravity-cli' / 'presence'
    if not safe_home_path(presence, home):
        return set()
    identities = set()
    try:
        with os.scandir(Path('/proc') / str(pid) / 'fd') as entries:
            for index, entry in enumerate(entries):
                if index >= 256:
                    return set()
                try:
                    path = Path(os.readlink(entry.path))
                    if path.parent == presence and path.suffix == '.lock':
                        identity = canonical_thread_id(path.stem)
                        if identity:
                            identities.add(identity)
                except OSError:
                    pass
    except OSError:
        return set()
    return identities


def rex_record_time(value):
    if (not isinstance(value, str) or len(value) > 50 or
            re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,9})?(?:Z|[+-]\d{2}:\d{2})', value) is None):
        return None
    return parse_time(value, None)


def osc7501_records(records, pid, started, now, process_name=None):
    """Normalize observed records without retaining titles, messages or owner metadata."""
    selected = {}
    conflicts = set()
    for entry in records:
        if not isinstance(entry, dict):
            continue
        owner, state = entry.get('owner'), entry.get('state')
        if (not isinstance(owner, dict) or rex_pid(owner.get('pid')) != pid or
                not isinstance(state, str) or state not in OSC_STATUS):
            continue
        app = entry.get('effective_app') or entry.get('app')
        if not isinstance(app, str) or app not in REX_APPS:
            continue
        identity = entry.get('id', '')
        if not isinstance(identity, str) or len(identity) > 128:
            continue
        if identity and not re.fullmatch(r'[A-Za-z0-9_.+-]{1,32}(?:/[A-Za-z0-9_.+-]{1,32}){0,7}', identity):
            continue
        observed = rex_record_time(entry.get('updated_at'))
        if observed is None or not started <= observed <= now:
            continue
        provider = REX_APPS[app]
        if provider == 'pi' and (not process_name or owner.get('name') != process_name):
            continue
        key = (provider, identity)
        if key in selected:
            conflicts.add(key)
        kind = entry.get('kind')
        selected[key] = (state, observed, kind if kind in ('permission', 'question', 'auth') else None)
    return {key: value for key, value in selected.items() if key not in conflicts}


def rex_pi_binding(block_id, foreground, started, now, deadline):
    """Read Pi's selected-session report. Resume commands are data only."""
    pid = rex_pid(foreground.get('pid'))
    name, argv0 = foreground.get('name'), foreground.get('argv0')
    if not pid or not isinstance(name, str) or not name or not isinstance(argv0, str) or Path(argv0).name != 'pi':
        return None
    result = rex_json(['block', 'call', '-b', block_id, 'program_resume_records'], deadline) or {}
    records = result.get('records')
    if not isinstance(records, list) or len(records) > 256:
        return None
    owned = [entry for entry in records if isinstance(entry, dict) and
             entry.get('owner') == {'pid': pid, 'name': name}]
    if len(owned) != 1:
        return None
    entry = owned[0]
    reported = rex_record_time(entry.get('reported_at'))
    if reported is None or not started.replace(microsecond=0) <= reported <= now:
        return None
    command = entry.get('command')
    if (entry.get('program') != 'pi' or not isinstance(command, list) or not 3 <= len(command) <= 256 or
            not all(isinstance(arg, str) for arg in command) or Path(command[0]).name != 'pi' or
            command.count('--session') != 1):
        return None
    position = command.index('--session') + 1
    if position == len(command):
        return None
    identity = canonical_thread_id(command[position])
    if not identity:
        return None
    cwd = entry.get('cwd')
    project = Path(cwd).name if isinstance(cwd, str) and Path(cwd).is_absolute() else ''
    return identity.lower(), reported, project


def rex_pi_channel_directory():
    if platform.system() != 'Linux' or not hasattr(socket, 'SO_PEERCRED'):
        return None
    directory = Path('/run/user') / str(os.getuid()) / 'rex-peer-pi'
    try:
        directory.lstat()
    except FileNotFoundError:
        return None
    except OSError:
        pass  # An inaccessible receiver must fail verification, not fall back.
    return directory


def rex_pi_hello(directory, session_id, block_id, pid, process, deadline):
    start, _ = process
    if not re.fullmatch(r'[0-9]{1,24}', start):
        return None
    uid = os.getuid()
    path = directory / f'p{pid}-{start}.sock'
    deadline = min(deadline, time.monotonic() + 0.4)

    def remaining():
        timeout = deadline - time.monotonic()
        if timeout <= 0:
            raise TimeoutError
        return timeout

    def socket_generation():
        info = path.lstat()
        if not stat.S_ISSOCK(info.st_mode) or info.st_uid != uid or stat.S_IMODE(info.st_mode) != 0o600:
            raise OSError
        return info.st_dev, info.st_ino, info.st_ctime_ns

    try:
        info = directory.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != uid or stat.S_IMODE(info.st_mode) != 0o700:
            return None
        boot = Path('/proc/sys/kernel/random/boot_id').read_text().strip()
        if not canonical_thread_id(boot):
            return None
        generation = socket_generation()
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
            channel.settimeout(remaining())
            channel.connect(str(path))
            peer_pid, peer_uid, _ = struct.unpack('3i', channel.getsockopt(socket.SOL_SOCKET,
                                                                         socket.SO_PEERCRED, struct.calcsize('3i')))
            if (peer_pid, peer_uid) != (pid, uid) or socket_generation() != generation:
                return None
            channel.settimeout(remaining())
            channel.sendall(b'{"version":1,"op":"hello"}\n')
            reply = bytearray()
            while len(reply) < 65536:
                channel.settimeout(remaining())
                data = channel.recv(min(4096, 65536 - len(reply)))
                if not data:
                    return None
                reply.extend(data)
                if b'\n' in data:
                    break
        line, delimiter, trailing = reply.partition(b'\n')
        if not delimiter or trailing or socket_generation() != generation:
            return None
        body = json.loads(line.decode('utf-8'))
        if (not isinstance(body, dict) or 'error' in body or 'status' in body or
                type(body.get('working')) is not bool or type(body.get('blocked')) is not bool):
            return None
        binding = body.get('binding')
        if not isinstance(binding, dict):
            return None
        identity = canonical_thread_id(binding.get('native_session'))
        if (not identity or identity != identity.lower() or binding.get('session') != session_id or
                binding.get('block') != block_id or type(binding.get('pid')) is not int or
                binding['pid'] != pid or binding.get('start') != start or
                type(binding.get('channel_pid')) is not int or binding['channel_pid'] != pid or
                binding.get('channel_start') != start):
            return None
        quiet = body.get('working') is False and body.get('blocked') is False
        return identity, boot, generation, quiet
    except (OSError, ValueError, RecursionError):
        return None


def rex_pi_channel_sample(directory, session_id, block_id, foreground, process, started, now, deadline):
    pid = foreground['pid']
    before = rex_pi_hello(directory, session_id, block_id, pid, process, deadline)
    if not before:
        return None
    sample = rex_json(['block', 'call', '-b', block_id, 'program_status'], deadline) or {}
    current = rex_json(['block', 'call', '-b', block_id, 'process'], deadline) or {}
    after = rex_pi_hello(directory, session_id, block_id, pid, process, deadline)
    if current.get('foreground') != foreground or not after or after[:3] != before[:3]:
        return None
    records = sample.get('records')
    if not isinstance(records, list) or len(records) > 256:
        return None
    return before[:3], before[3] and after[3], osc7501_records(records, pid, started, now, foreground.get('name'))


def rex_pi_observation(directory, pane, now, deadline):
    session_id, block_id, foreground, process, started, entries = pane
    pid = foreground['pid']
    if directory is None:
        selected = rex_pi_binding(block_id, foreground, started, now, deadline)
        if not selected:
            return None
        identity, binding, project = selected
        quiet = False
        match = 'piProgramResume'
        bound_at = max(started, binding)
    else:
        sample = rex_pi_channel_sample(directory, session_id, block_id, foreground, process, started, now, deadline)
        if not sample:
            return None
        selected, quiet, entries = sample
        identity, boot, generation = selected
        project = ''
        match = 'piChannel'
        # Pi may report idle just before creating the receiver. An actionable
        # status before that generation is ambiguous and must be discarded.
        binding = datetime.fromtimestamp(generation[2] / 1e9, timezone.utc)
        bound_at = max(started, binding - timedelta(milliseconds=50))
    if claude_process_identity(pid, 0.1) != process:
        return None
    session = base_session(identity, 'pi', project, min(bound_at, now),
                           title=None if project else f'Pi session · {identity[:6]}')
    if quiet:
        session.update(state='idle', activity='Waiting for a task', _statusSource='piChannel')
    root = entries.get(('pi', ''))
    if root and (root[1] < bound_at or (root[0] != 'idle' and (
            root[1] < binding if directory is not None else root[1].replace(microsecond=0) <= binding))):
        root = None
    child_bound_at = binding if directory is not None else bound_at
    children = {name: value for (app, name), value in entries.items()
                if app == 'pi' and name and value[1] >= child_bound_at}
    scope = ['pi', session_id, block_id, pid, *process]
    target = {'sessionID': session_id, 'blockID': block_id, 'foregroundPID': pid,
              'piSelectedAt': stamp(binding), 'piProcess': process}
    if directory is not None:
        target['piPane'] = hashlib.sha256(json.dumps([*scope, boot]).encode()).hexdigest()
        target['piChannel'] = selected
        scope.extend(selected)
    else:
        scope.extend([identity, stamp(binding)])
    digest = hashlib.sha256(json.dumps(scope).encode()).hexdigest()
    return ('pi', identity), (digest, root, children, match, False, session, target)


def rex_osc_observations(home, sessions, hook_bindings, now, known_rollouts=None, only_pi=False):
    deadline = time.monotonic() + 1.5
    raw = rex_json(['ls', '--json'], deadline) or {}
    groups = raw.get('sessions')
    if not isinstance(groups, list) or len(groups) > 32:
        return {}
    known_rollouts = known_rollouts or {}
    process_graph = None
    candidates = {}
    seen = set()
    conflicts = set()
    pi_channel = rex_pi_channel_directory()
    pi_panes = []
    for group in groups:
        session_id = rex_object_id(group.get('session_id'), 'session') if isinstance(group, dict) else None
        if time.monotonic() >= deadline:
            return {}
        if not session_id:
            continue
        listing = rex_json(['block', 'ls', '-s', session_id, '--json'], deadline) or {}
        blocks = listing.get('blocks')
        if not isinstance(blocks, list) or len(blocks) > 48:
            return {}
        for block in blocks:
            if len(seen) >= 64 or time.monotonic() >= deadline:
                return {}  # Partial inventory cannot rule out duplicate bindings.
            if not isinstance(block, dict) or block.get('creator_name') != 'com.superlogical.terminal':
                continue
            block_id = rex_object_id(block.get('block_id'), 'block')
            if not block_id or block_id in seen:
                continue
            seen.add(block_id)
            result = rex_json(['block', 'call', '-b', block_id, 'program_status'], deadline) or {}
            records = result.get('records')
            if not isinstance(records, list) or len(records) > 256:
                return {}
            if not records or (only_pi and not any(isinstance(item, dict) and
                    (item.get('effective_app') or item.get('app')) == 'pi' for item in records)):
                continue
            proc = rex_json(['block', 'call', '-b', block_id, 'process'], deadline)
            if proc is None:
                return {}
            foreground = proc.get('foreground')
            if not isinstance(foreground, dict) or foreground.get('user_id') != os.getuid():
                continue
            pid = rex_pid(foreground.get('pid'))
            process = claude_process_identity(pid, 0.1) if pid else None
            started = rex_process_started_at(process) if process else None
            if started is None:
                continue
            entries = osc7501_records(records, pid, started, now, foreground.get('name'))
            if ('pi', '') in entries:
                pi_panes.append((session_id, block_id, foreground, process, started, entries))
            if only_pi:
                continue
            for provider, name in entries:
                if name or provider == 'pi':  # A named worker cannot establish a session binding.
                    continue
                root = entries[(provider, '')]
                bound_at = started
                needs_fresh_status = False
                if provider == 'claude':
                    identity = rex_claude_session(home, pid, process)
                    match = 'claudeRegistry'
                elif provider == 'antigravity':
                    identities = rex_antigravity_sessions(home, pid)
                    identity = next(iter(identities)) if len(identities) == 1 else None
                    match = 'antigravityPresence'
                elif provider == 'codex':
                    if process_graph is None:
                        process_graph = rex_process_graph(deadline)
                    identity, binding, match = rex_codex_match(
                        home, pid, process, block_id, deadline, process_graph, hook_bindings, known_rollouts)
                    bound_at = max(started, binding) if binding else started
                    needs_fresh_status = match == 'codexOpenRollout' and binding is None
                else:
                    continue
                key = (provider, identity)
                session = sessions.get(key)
                if (not session or session.get('isHelper') or session.get('parentId') or
                        root[1] < bound_at or claude_process_identity(pid, 0.1) != process):
                    continue
                if key in candidates:
                    conflicts.add(key)
                scope = hashlib.sha256(json.dumps([provider, block_id, pid, *process]).encode()).hexdigest()
                children = {name: value for (app, name), value in entries.items()
                            if app == provider and name and value[1] >= bound_at}
                target = {'sessionID': session_id, 'blockID': block_id, 'foregroundPID': pid}
                candidates[key] = (scope, root, children, match, needs_fresh_status, session, target)
    if pi_panes:
        # Each receiver launches local checks. Run pane checks concurrently
        # after inventory so one slow pane cannot starve the other harnesses.
        until = time.monotonic() + 1.1
        with ThreadPoolExecutor(max_workers=4) as workers:
            for result in workers.map(lambda pane: rex_pi_observation(pi_channel, pane, now, until), pi_panes):
                if result:
                    key, observation = result
                    if key in candidates:
                        conflicts.add(key)
                    candidates[key] = observation
    return {key: value for key, value in candidates.items() if key not in conflicts}


def apply_osc7501(session, root, children, now, previous):
    state, at, kind = root
    background = normalized_background(session.get('background'))
    provider_time = (background or {}).get('foregroundUpdatedAt', session['updatedAt'])
    current = parse_time(provider_time, now)
    provider_state = (background or {}).get('foregroundState', session['state'])
    if session.get('_staleWorking'):
        provider_state = 'working'
    codex_permission = session['provider'] == 'codex' and state == 'blocked' and kind == 'permission'
    if (session['state'] == 'blocked' and not codex_permission) or at < parse_time(previous.get('rootAt'), at):
        return previous

    prior_done = parse_time(previous.get('doneAt'), None)
    if state == 'idle' and prior_done and prior_done >= current:
        state, at = 'done', prior_done
    discovery_only = session['provider'] == 'antigravity' and session.get('activity') == 'Lifecycle hooks not observed'
    agrees_on_work = state == 'working' and provider_state == 'working'
    # Claude can report an OSC Working update for a just-finished turn after its
    # Stop hook, especially when that turn has left a background watcher.
    late_claude_work = (session['provider'] == 'claude' and state == 'working' and provider_state == 'finished' and
                        0 <= (at - current).total_seconds() <= 1)
    uses_foreground = at >= current or discovery_only or agrees_on_work
    if uses_foreground and not late_claude_work and not (state == 'idle' and provider_state == 'finished'):
        foreground, activity, _ = OSC_STATUS[state]
        if state == 'done':
            started_work = parse_time(previous.get('workAt'), None)
            if prior_done is not None:
                at = max(current, prior_done) if provider_state == 'finished' else prior_done
            elif provider_state == 'finished' and (started_work is None or current >= started_work):
                # The provider and terminal saw the same completion. Reuse the
                # existing receipt unless we observed newer work between them.
                at = current
        elif agrees_on_work:
            at = max(at, current)
        elif codex_permission:
            activity = 'Approval needed'
        elif state == 'blocked':
            activity = {'permission': 'Needs permission', 'auth': 'Sign-in needed'}.get(kind, activity)
        session.update(state=foreground, activity=activity, updatedAt=stamp(at), _osc7501Foreground=True)
        if background:
            background.update(foregroundState=foreground, foregroundUpdatedAt=stamp(at), foregroundObservedAt=stamp(now))
    history = {'rootAt': stamp(root[1])}
    if state == 'done' and session.get('_osc7501Foreground'):
        history['doneAt'] = stamp(at)
    elif state in ('working', 'blocked') and not late_claude_work:
        history['workAt'] = stamp(root[1])
    if children and not background:
        background = dict(version=1, foregroundState=session['state'],
                          foregroundUpdatedAt=session['updatedAt'], tasks=[])
        if session.get('_osc7501Foreground'):
            background['foregroundObservedAt'] = stamp(now)
    if background:
        history['tasks'] = apply_osc7501_children(background, children, now, previous.get('tasks'))
        if background['tasks'] or session.get('background'):
            session['background'] = background
    finalize(session, now)
    return history


def previous_osc_task(value, task_id):
    if not isinstance(value, dict) or not isinstance(value.get('status'), str) or value['status'] not in BACKGROUND_STATUSES:
        return None
    updated, started = (parse_time(value.get(date), None) for date in ('updatedAt', 'startedAt'))
    if updated is None or started is None or started > updated:
        return None
    return dict(id=task_id, kind='other', label='Terminal background task', status=value['status'],
                startedAt=stamp(started), updatedAt=stamp(updated), observedAt=stamp(updated))


def apply_osc7501_children(background, children, now, previous):
    remembered = previous if isinstance(previous, dict) else {}
    current_ids = set()
    for name, (child_state, child_at, _) in children.items():
        # OSC IDs identify terminal records. Use a provider task's kind only
        # when its exact ID corroborates the relationship.
        old = next((task for task in background['tasks'] if task['id'] == name), None)
        task_id = name if old else 'osc7501:' + hashlib.sha256(name.encode()).hexdigest()[:32]
        prior = previous_osc_task(remembered.get(task_id), task_id) if old is None else None
        existing = old or prior
        status = OSC_STATUS[child_state][2]
        if existing is None and status not in BACKGROUND_ACTIVE:
            continue  # No receipt for a cold-start retained terminal record.
        if existing is not None:
            existing_at = parse_time(existing['updatedAt'], now)
            if child_at < existing_at and status != existing['status']:
                continue
            child_at = max(child_at, existing_at)
        if prior is not None:
            background['tasks'].append(prior)
        new_run = existing is not None and existing['status'] not in BACKGROUND_ACTIVE and status == 'running'
        # Avoid replaying an old launch, even if the terminal reorders reports.
        observe_background_task(background, task_id, old['kind'] if old else 'other', status, child_at,
                                old['label'] if old else 'Terminal background task', new_launch=new_run)
        for task in background['tasks']:
            if task['id'] == task_id:
                task['observedAt'] = stamp(now)
        if old is None:
            current_ids.add(task_id)
    return {task['id']: {field: task[field] for field in ('startedAt', 'updatedAt', 'status')}
            for task in background['tasks'] if task['id'] in current_ids}


def reconcile_rex_osc(home, state_dir, sessions, bindings, now, known_rollouts):
    observations = rex_osc_observations(home, sessions, bindings, now, known_rollouts)
    if not observations:
        return
    # An isolated metadata file uses the existing bounded, no-follow hook
    # store. Keep only hashes, transition times and known worker lifetimes.
    name = '.rex-osc7501-state'
    try:
        with provider_hook_store(home, state_dir) as fd:
            raw = bounded_json(name, MAX_CACHE_BYTES, dir_fd=fd)
            history = raw if isinstance(raw, dict) and len(raw) <= 64 else {}
            recent, updated = {}, {}
            for scope, entry in history.items():
                if isinstance(entry, dict) and re.fullmatch(r'[0-9a-f]{64}', scope):
                    last_seen = parse_time(entry.get('seenAt'), None)
                    if last_seen and now - last_seen <= timedelta(hours=6):
                        recent[scope] = entry
            for key, (scope, root, children, match, needs_fresh_status, session, target) in observations.items():
                identity = hashlib.sha256(key[1].encode()).hexdigest()
                old = recent.get(scope, {})
                pi_pane = target.get('piPane')
                if pi_pane and root and any(
                        other_scope != scope and entry.get('piPane') == pi_pane and
                        parse_time(entry.get('rootAt'), datetime.min.replace(tzinfo=timezone.utc)) >= root[1]
                        for other_scope, entry in recent.items()):
                    root = None
                if parse_time(old.get('seenAt'), now) > now:
                    continue
                changed = old.get('session') not in (None, identity)
                cold = needs_fresh_status and old.get('session') is None
                wait_for_switch = changed and key[0] != 'pi'
                after = now if wait_for_switch or cold else parse_time(old.get('boundAfter'), None)
                candidate = dict(session)
                evidence = {'rexMatch': match}
                if root:
                    evidence.update(rexState=root[0], rexUpdatedAt=stamp(root[1]))
                if not root or wait_for_switch or cold or (after and root[1] < after):
                    lifecycle = {}
                    evidence['rexUseReason'] = 'awaitingFreshStatus'
                else:
                    if after:
                        children = {name: child for name, child in children.items() if child[1] >= after}
                    lifecycle = apply_osc7501(candidate, root, children, now, {} if changed else old)
                    if candidate.get('_osc7501Foreground') or (candidate['state'] != session['state'] and children):
                        candidate['_statusSource'] = 'osc7501ViaRex'
                    elif root[0] == 'idle' and candidate['state'] == 'finished':
                        evidence['rexUseReason'] = 'keptCompletion'
                    else:
                        evidence['rexUseReason'] = 'keptProviderStatus'
                candidate['_rexDiagnostic'] = evidence
                updated[key] = candidate
                recent[scope] = dict(lifecycle, session=identity, seenAt=stamp(now),
                                     boundAfter=stamp(after) if after else None)
                if pi_pane:
                    recent[scope]['piPane'] = pi_pane
            latest = dict(sorted(recent.items(), key=lambda pair: pair[1]['seenAt'], reverse=True)[:64])
            provider_atomic_json(fd, name, latest)
            sessions.update(updated)
    except (OSError, ValueError):
        pass  # Retain the provider path when private observation state is unavailable.


def session_open_urls(session):
    """Provider-owned navigation; never derive a mobile bridge ID from a hook UUID."""
    if not session or session.get('isHelper') or session.get('parentId'):
        return None
    if session.get('provider') == 'codex':
        identity = canonical_thread_id(session.get('_codexThreadID'))
        if identity and identity == session.get('id'):
            primary = 'codex://threads/' + identity
            return {'macOS': {'primary': primary},
                    'iOS': {'primary': primary, 'fallback': 'https://chatgpt.com/app', 'fallbackLabel': 'Open ChatGPT (new chat)'}}
    elif session.get('provider') == 'claude':
        bridge = valid_bridge_id(session.get('_bridgeSessionID'))
        if bridge:
            target = {'primary': 'claude://code/' + bridge, 'fallback': 'https://claude.ai/code/' + bridge}
            return {'macOS': dict(target), 'iOS': dict(target)}
    return None


def verified_rex_pane(home, state_dir, now, provider, identity, expected_host, *, single_pane=False):
    """Resolve the live pane on the verified collector host."""
    def matches_host():
        saved_host = bounded_text(state_dir / 'host-id', 80)
        return saved_host is not None and canonical_thread_id(saved_host.strip()) == expected_host

    if not identity or not canonical_thread_id(expected_host) or not matches_host():
        return None
    target = make_snapshot(home, state_dir, now, rex_lookup=(provider, identity))
    if not target:
        return None
    deadline = time.monotonic() + 1.0
    listing = rex_json(['block', 'ls', '-s', target['sessionID'], '--json'], deadline) or {}
    blocks = listing.get('blocks')
    if not isinstance(blocks, list) or not 0 < len(blocks) <= 48:
        return None
    panes = [pane for pane in blocks if isinstance(pane, dict)]
    if len(panes) != len(blocks):
        return None
    matches = [pane for pane in panes if pane.get('block_id') == target['blockID']]
    if len(matches) != 1:
        return None
    window = rex_object_id(matches[0].get('window_id'), 'window')
    if not window or any(not rex_object_id(pane.get('window_id'), 'window') for pane in panes):
        return None
    if single_pane and sum(pane.get('window_id') == window for pane in panes) != 1:
        return None
    process = rex_json(['block', 'call', '-b', target['blockID'], 'process'], deadline) or {}
    foreground = process.get('foreground') or {}
    if (not isinstance(foreground, dict) or foreground.get('pid') != target['foregroundPID'] or
            foreground.get('user_id') != os.getuid() or not matches_host()):
        return None
    if provider == 'pi':
        current = claude_process_identity(target['foregroundPID'], 0.1)
        if current != target['piProcess']:
            return None
        pi_channel = rex_pi_channel_directory()
        if pi_channel is not None:
            selected = rex_pi_hello(pi_channel, target['sessionID'], target['blockID'],
                                    target['foregroundPID'], current, deadline)
            if not selected or selected[:3] != target.get('piChannel') or selected[0] != identity:
                return None
        else:
            started = rex_process_started_at(current)
            selected = rex_pi_binding(target['blockID'], foreground, started, now, deadline) if started else None
            if target.get('piChannel') or not selected or (selected[0], stamp(selected[1])) != (identity, target['piSelectedAt']):
                return None
    return window, target['blockID']


def mobile_rex_tab(home, state_dir, now, provider, identity, expected_host):
    # A tab URL has no pane selector.
    pane = verified_rex_pane(home, state_dir, now, provider, identity, expected_host, single_pane=True)
    return pane[0] if pane else None


def set_rex_unread(home, state_dir, now, provider, identity, expected_host, client_label, unread):
    if not client_label or len(client_label.encode()) > 180 or not client_label.isprintable():
        return False
    result = rex_json(['client', 'ls', '--json'], time.monotonic() + 1.0) or {}
    clients = result.get('clients')
    if not isinstance(clients, list) or len(clients) > 128:
        return False
    matches = []
    for client in clients:
        info = client.get('info') if isinstance(client, dict) else None
        if (isinstance(info, dict) and info.get('kind') == 'app' and info.get('platform') == 'macos' and
                info.get('label') == client_label):
            matches.append(rex_object_id(client.get('client_id'), 'client'))
    if len(matches) != 1 or matches[0] is None:
        return False
    pane = verified_rex_pane(home, state_dir, now, provider, identity, expected_host)
    if not pane:
        return False
    window, block = pane
    return rex_output(['-C', matches[0], 'do', 'client.tab.unread', 'window_id=' + window,
                       'block_id=' + block, 'unread=' + str(unread).lower()],
                      time.monotonic() + 2.5, timeout='2s') is not None


def records(path):
    """Read bounded head/tail data; ignore partial or corrupt JSONL records."""
    try:
        with path.open('rb') as stream:
            size = path.stat().st_size
            if size <= MAX_LOG_BYTES:
                chunks = [stream.read(MAX_LOG_BYTES)]
            else:
                chunks = [stream.read(65536)]
                stream.seek(max(0, size - MAX_LOG_BYTES + 65536))
                tail = stream.read(MAX_LOG_BYTES - 65536)
                chunks.append(tail.partition(b'\n')[2])  # discard partial tail record, bounded
        for index, chunk in enumerate(chunks):
            if index:
                yield SCAN_GAP
            for line in chunk.splitlines():
                try:
                    item = json.loads(line)
                    if isinstance(item, dict):
                        yield item
                except (ValueError, UnicodeDecodeError):
                    continue
    except (OSError, ValueError):
        return


def base_session(identity, provider, cwd, updated, title=None, parent=None):
    project = Path(cwd).name if cwd else 'Untitled project'
    return {'id': clean(identity, 180), 'provider': provider,
            'title': clean(title or f'{project} · {str(identity)[:6]}', 90),
            'project': clean(project, 90), 'state': 'unknown',
            'updatedAt': stamp(updated), 'activity': '',
            'parentId': (clean(parent, 180) or None) if isinstance(parent, str) else None,
            'isHelper': isinstance(parent, str) and bool(clean(parent, 180)), '_startedAt': stamp(updated)}


def finalize(session, now):
    if session and not session.get('_osc7501Foreground') and session.get('provider') in ADDITIONAL_PROVIDERS:
        age = (now - parse_time(session['updatedAt'], now)).total_seconds()
        if not -60 <= age <= STALE_SECONDS:
            if session['state'] == 'working':
                session['_staleWorking'] = True
            session.update(state='unknown', activity='No recent lifecycle signal')
            return session
    if session and session.get('background'):
        return apply_background(session, now)
    if session and session['state'] == 'working' and not session.get('_osc7501Foreground'):
        updated = parse_time(session['updatedAt'], now)
        if (now - updated).total_seconds() > STALE_SECONDS:
            session.update(state='unknown', activity='No recent lifecycle signal', _staleWorking=True)
    return session


def background_id(value):
    return value if isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9_.:-]{1,180}', value) else None


def normalized_background(value):
    """Only bounded lifecycle metadata crosses caches or the protocol boundary."""
    if (not isinstance(value, dict) or value.get('version') != 1 or
            value.get('foregroundState') not in STATES or
            not isinstance(value.get('tasks'), list) or len(value['tasks']) > MAX_BACKGROUND_TASKS):
        return None
    foreground = parse_time(value.get('foregroundUpdatedAt'), None)
    if foreground is None:
        return None
    tasks = []
    for task in value['tasks']:
        if (not isinstance(task, dict) or not background_id(task.get('id')) or
                task.get('status') not in BACKGROUND_STATUSES or
                task.get('kind') not in ('shell', 'monitor', 'subagent', 'other') or
                not isinstance(task.get('label'), str) or len(task['label']) > 90):
            return None
        dates = {key: parse_time(task.get(key), None) for key in ('startedAt', 'updatedAt', 'observedAt')}
        if any(date is None for date in dates.values()):
            return None
        tasks.append(dict(id=task['id'], kind=task['kind'], label=clean(task['label'], 90),
                          status=task['status'], **{key: stamp(date) for key, date in dates.items()}))
    if len({task['id'] for task in tasks}) != len(tasks):
        return None
    result = dict(version=1, foregroundState=value['foregroundState'], foregroundUpdatedAt=stamp(foreground),
                  tasks=tasks, incomplete=value.get('incomplete') is True)
    observed = parse_time(value.get('foregroundObservedAt'), None)
    if observed is not None and observed >= foreground:
        result['foregroundObservedAt'] = stamp(observed)
    inventory_at = parse_time(value.get('inventoryAt'), None)
    if inventory_at:
        result['inventoryAt'] = stamp(inventory_at)
    return result


def merge_background(first, second):
    first, second = normalized_background(first), normalized_background(second)
    if first is None:
        return second
    if second is None:
        return first
    result = dict(first if parse_time(first['foregroundUpdatedAt'], None) > parse_time(second['foregroundUpdatedAt'], None) else second)
    tasks = {task['id']: task for task in first['tasks']}
    for task in second['tasks']:
        old = tasks.get(task['id'])
        if old is None or (parse_time(task['updatedAt'], None), parse_time(task['observedAt'], None)) >= (parse_time(old['updatedAt'], None), parse_time(old['observedAt'], None)):
            tasks[task['id']] = task
    inventories = [value for value in (first, second) if value.get('inventoryAt')]
    clears_incomplete = False
    if inventories:
        inventory = max(inventories, key=lambda value:parse_time(value['inventoryAt'], None))
        inventory_at = parse_time(inventory['inventoryAt'], None)
        result['inventoryAt'] = inventory['inventoryAt']
        in_flight = {task['id'] for task in inventory['tasks'] if task['status'] in BACKGROUND_ACTIVE}
        for task in tasks.values():
            if (task['status'] in BACKGROUND_ACTIVE and task['id'] not in in_flight and
                    max(parse_time(task['updatedAt'], None), parse_time(task['observedAt'], None)) < inventory_at):
                task.update(status='ended', updatedAt=inventory['inventoryAt'], observedAt=inventory['inventoryAt'])
        incomplete_dates = [parse_time(value['foregroundUpdatedAt'], None) for value in (first, second) if value.get('incomplete')]
        clears_incomplete = not incomplete_dates or inventory_at >= max(incomplete_dates)
    ordered = sorted(tasks.values(), key=lambda task: (task['status'] in BACKGROUND_ACTIVE, parse_time(task['updatedAt'], None)), reverse=True)
    lost_active = any(task['status'] in BACKGROUND_ACTIVE for task in ordered[MAX_BACKGROUND_TASKS:])
    result['incomplete'] = lost_active or (not clears_incomplete and (first.get('incomplete', False) or second.get('incomplete', False)))
    result['tasks'] = ordered[:MAX_BACKGROUND_TASKS]
    return result


def observe_background_task(background, identity, kind, status, at, label=None, new_launch=False):
    identity = background_id(str(identity)) if identity is not None else None
    if identity is None or status not in BACKGROUND_STATUSES:
        return
    old = next((task for task in background['tasks'] if task['id'] == identity), None)
    timestamp = stamp(at)
    if old and parse_time(old['updatedAt'], None) > at:
        return
    # Replaying the original launch must not resurrect a later completed task.
    if old and old['updatedAt'] == timestamp and old['status'] != 'running' and status == 'running':
        return
    kind = kind if kind in ('shell', 'monitor', 'subagent') else 'other'
    new_run = old and new_launch and at > parse_time(old['startedAt'], at)
    same_run = old and not new_run
    repeated = same_run and old['status'] == status
    terminal_repeat = same_run and old['status'] not in BACKGROUND_ACTIVE and status not in BACKGROUND_ACTIVE
    if terminal_repeat and old['status'] != 'ended':
        status = old['status']
    label = re.sub(r'[\x00-\x1f\x7f]', ' ', label) if isinstance(label, str) else None
    task = dict(id=identity, kind=old['kind'] if old and kind == 'other' else kind,
                label=clean(label or (old and old['label']) or ('Monitor' if kind == 'monitor' else 'Background task') + ' · ' + identity[:12], 90),
                status=status, startedAt=old['startedAt'] if same_run else timestamp,
                updatedAt=old['updatedAt'] if repeated or terminal_repeat else timestamp,
                observedAt=max([timestamp, old['observedAt']] if same_run else [timestamp], key=lambda value:parse_time(value, at)))
    background['tasks'] = [item for item in background['tasks'] if item['id'] != identity] + [task]
    ordered = sorted(background['tasks'], key=lambda item: (item['status'] in BACKGROUND_ACTIVE, parse_time(item['updatedAt'], None)), reverse=True)
    if any(task['status'] in BACKGROUND_ACTIVE for task in ordered[MAX_BACKGROUND_TASKS:]):
        background['incomplete'] = True
    background['tasks'] = ordered[:MAX_BACKGROUND_TASKS]


def apply_background(session, now):
    background = normalized_background(session.get('background'))
    if background is None:
        return session
    session['background'] = background
    foreground = background['foregroundState']
    foreground_seen = parse_time(background.get('foregroundObservedAt', background['foregroundUpdatedAt']), now)
    foreground_fresh = -60 <= (now - foreground_seen).total_seconds() <= STALE_SECONDS
    active = [task for task in background['tasks'] if task['status'] in ('running', 'unknown', 'needsAttention')]
    uncertain = background.get('incomplete') is True or any(task['status'] == 'unknown' or
                    not -60 <= (now - parse_time(task['observedAt'], now)).total_seconds() <= STALE_SECONDS for task in active)
    if session['state'] in ('needsAttention', 'blocked'):
        return session
    if foreground == 'needsAttention' or any(task['status'] == 'needsAttention' for task in active):
        session.update(state='needsAttention', activity='Background agent needs input')
    elif foreground == 'working' and foreground_fresh:
        session.update(state='working', activity='Working')
    elif any(task['kind'] != 'monitor' and task['status'] == 'running' and
             -60 <= (now - parse_time(task['observedAt'], now)).total_seconds() <= STALE_SECONDS for task in active):
        count = sum(task['kind'] != 'monitor' and task['status'] == 'running' for task in active)
        session.update(state='working', activity=f'{count} background task' + ('s' if count != 1 else '') + ' running')
    elif uncertain:
        session.update(state='unknown', activity='Background task activity unverified')
    elif active:
        session.update(state='idle', activity='Monitoring')
    else:
        session.update(state=foreground, activity='Turn completed' if foreground == 'finished' else session.get('activity', ''))
        if foreground == 'working' and not foreground_fresh:
            session.update(state='unknown', activity='No recent lifecycle signal')
    # Lifecycle time is stable across polls. Liveness checks never manufacture Done.
    session['updatedAt'] = max([background['foregroundUpdatedAt']] +
                               [task['updatedAt'] for task in background['tasks'] if task['kind'] != 'monitor'], key=lambda value: parse_time(value, now))
    return session


def background_notifications(item):
    """Read provider task envelopes, not arbitrary text fragments in a response."""
    if item.get('type') == 'queue-operation' and item.get('operation') == 'enqueue':
        content = item.get('content')
    elif item.get('type') == 'user':
        message = item.get('message')
        content = message.get('content') if isinstance(message, dict) else None
    else:
        return []
    if isinstance(content, list):
        content = '\n'.join(part['text'] for part in content if isinstance(part, dict) and part.get('type') == 'text' and isinstance(part.get('text'), str))
    if not isinstance(content, str) or not content.lstrip().startswith('<task-notification>') or len(content) > 65536:
        return []
    identity = re.search(r'<task-id>([A-Za-z0-9_.:-]{1,180})</task-id>', content)
    status = re.search(r'<status>(completed|failed|killed|cancelled)</status>', content)
    return [(identity.group(1), 'cancelled' if status.group(1) == 'killed' else status.group(1))] if identity and status else []


def read_background(path, session, now, previous=None):
    if not session:
        return session
    prior = normalized_background(previous)
    background = dict(version=1, foregroundState=session['state'], foregroundUpdatedAt=session['updatedAt'],
                      tasks=copy.deepcopy(prior['tasks']) if prior else [], incomplete=prior.get('incomplete', False) if prior else False)
    if prior and parse_time(prior['foregroundUpdatedAt'], now) > parse_time(session['updatedAt'], now):
        background.update(foregroundState=prior['foregroundState'], foregroundUpdatedAt=prior['foregroundUpdatedAt'])
    calls = {}
    for item in records(path):
        if item is SCAN_GAP:
            calls.clear()
            continue
        at = parse_time(item.get('timestamp'), None)
        if at is None:
            continue
        if session['provider'] == 'claude':
            message = item.get('message') if isinstance(item.get('message'), dict) else {}
            content = message.get('content')
            if isinstance(content, list):
                for part in content:
                    if not isinstance(part, dict):
                        continue
                    if part.get('type') == 'tool_use':
                        name = part.get('name')
                        data = part.get('input') if isinstance(part.get('input'), dict) else {}
                        if name in ('Bash', 'Monitor', 'Agent', 'Task'):
                            calls[part.get('id')] = ('monitor' if name == 'Monitor' else 'subagent' if name in ('Agent', 'Task') else 'shell', clean(data.get('description'), 90))
                    elif part.get('type') == 'tool_result':
                        data = item.get('toolUseResult')
                        if isinstance(data, dict):
                            task_id = data.get('backgroundTaskId') or data.get('monitorId') or (data.get('agentId') if data.get('isAsync') is True else None)
                            kind, label = calls.get(part.get('tool_use_id'), ('other', ''))
                            if task_id:
                                observe_background_task(background, task_id, kind, 'running', at, label, new_launch=True)
            notifications = background_notifications(item)
            for identity, status in notifications:
                observe_background_task(background, identity, 'other', status, at)
        else:
            payload = item.get('payload')
            if not isinstance(payload, dict):
                continue
            command = payload.get('item') if payload.get('type') == 'item_completed' else payload
            if isinstance(command, dict) and command.get('type') in ('CommandExecution', 'commandExecution'):
                identity = command.get('process_id') or command.get('processId')
                status = command.get('status')
                mapped = {'in_progress': 'running', 'inProgress': 'running', 'running': 'running', 'completed': 'completed', 'failed': 'failed', 'declined': 'cancelled'}.get(status)
                if mapped == 'completed' and command.get('exit_code', command.get('exitCode')) is None:
                    mapped = 'unknown'
                if identity is not None and mapped:
                    observe_background_task(background, identity, 'shell', mapped, at, new_launch=mapped == 'running' and command.get('source') == 'unified_exec_startup')
            if item.get('type') == 'response_item':
                name = str(payload.get('name', '')).split('.')[-1]
                if payload.get('type') == 'function_call' and name in ('exec_command', 'write_stdin'):
                    try:
                        args = json.loads(payload.get('arguments', '{}'))
                    except (ValueError, TypeError):
                        args = {}
                    calls[payload.get('call_id')] = (name, args.get('session_id') if isinstance(args, dict) else None)
                elif payload.get('type') == 'function_call_output' and payload.get('call_id') in calls:
                    name, previous_id = calls[payload['call_id']]
                    output = payload.get('output')
                    if isinstance(output, str):
                        # Match harness headers only, before any command output.
                        header = output.partition('Output:')[0][:2048]
                        running = re.search(r'^Process running with session ID (\d+)\s*$', header, re.M)
                        exited = re.search(r'^Process exited with code (-?\d+)\s*$', header, re.M)
                        if running:
                            observe_background_task(background, running.group(1), 'shell', 'running', at, new_launch=name == 'exec_command')
                        elif name == 'write_stdin' and previous_id is not None and exited:
                            observe_background_task(background, previous_id, 'shell', 'completed' if exited.group(1) == '0' else 'failed', at)
    if background['tasks']:
        session['background'] = background
    return finalize(session, now)


def background_file_is_open(path, timeout):
    """Positive writer evidence only; a reader of old output proves nothing."""
    utility = shutil.which('fuser' if platform.system() == 'Linux' else 'lsof')
    if utility is None:
        return False
    try:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            return False
        linux = platform.system() == 'Linux'
        args = [utility, str(path.resolve())] if linux else [utility, '-Fpa', '--', str(path)]
        result = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                text=True, timeout=timeout, check=False)
        if result.returncode != 0:
            return False
        if not linux:
            return any(line in ('aw', 'au') for line in result.stdout.splitlines())
        for pid in result.stdout.split():
            if not pid.isdigit():
                continue
            directory = Path('/proc') / pid / 'fd'
            try:
                if directory.stat().st_uid != os.getuid():
                    continue
                for descriptor in list(directory.iterdir())[:256]:
                    try:
                        opened = descriptor.stat()
                        if (opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino):
                            continue
                        flags = (directory.parent / 'fdinfo' / descriptor.name).read_text()[:4096]
                        match = re.search(r'^flags:\s*([0-7]+)$', flags, re.M)
                        if match and int(match.group(1), 8) & os.O_ACCMODE in (os.O_WRONLY, os.O_RDWR):
                            return True
                    except OSError:
                        continue
            except OSError:
                continue
        return False
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return False


def refresh_background_liveness(session, path, now, deadline):
    if not session or session.get('provider') != 'claude' or not session.get('background'):
        return
    for task in session['background']['tasks']:
        if task['status'] != 'running' or (now - parse_time(task['observedAt'], now)).total_seconds() < 60:
            continue
        for root in (Path('/tmp'), Path(tempfile.gettempdir())):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return
            project = root / ('claude-' + str(os.getuid())) / path.parent.name
            # Current Claude versions isolate outputs by session; retain the old layout too.
            outputs = [project / path.stem / 'tasks' / (task['id'] + '.output'),
                       project / 'tasks' / (task['id'] + '.output')]
            for output in outputs:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return
                if output.exists() and background_file_is_open(output, min(0.4, remaining)):
                    task['observedAt'] = stamp(now)
                    break
            if task['observedAt'] == stamp(now):
                break


def read_codex(path, now, title_index=None, previous_background=None):
    session = None
    pending_input = {}
    unmatched_input = None
    lifecycle_seen = False
    last_time = now
    for item in records(path):
        if item is SCAN_GAP:
            if session:
                session.update(state='unknown', activity='Lifecycle outside bounded scan')
            pending_input.clear()
            unmatched_input = None
            lifecycle_seen = False
            continue
        last_time = parse_time(item.get('timestamp'), last_time)
        payload = item.get('payload') or {}
        if not isinstance(payload, dict):
            continue
        kind = item.get('type')
        if kind == 'session_meta':
            identity = payload.get('id') or payload.get('session_id')
            if not isinstance(identity, str) or not identity:
                continue
            title = (title_index or {}).get(identity) or payload.get('title') or payload.get('thread_name')
            source = payload.get('source')
            parent = payload.get('parent_thread_id')
            if isinstance(source, dict):
                sub = source.get('subagent', {})
                if isinstance(sub, dict):
                    spawn = sub.get('thread_spawn', sub)
                    if isinstance(spawn, dict):
                        parent = parent if isinstance(parent, str) and parent else spawn.get('parent_thread_id')
            metadata = base_session(identity, 'codex', payload.get('cwd', ''), last_time, title, parent)
            if canonical_thread_id(payload.get('id')):
                metadata['_codexThreadID'] = payload['id']
            metadata['isHelper'] = metadata['isHelper'] or (isinstance(source, dict) and 'subagent' in source)
            if isinstance(source, dict) and isinstance(source.get('subagent'), dict) and source['subagent'].get('other') == 'guardian':
                metadata['_codexInternalReview'] = True
            if session and session['id'] == metadata['id']:
                for field in ('title', 'project', 'parentId', 'isHelper', '_codexThreadID', '_codexInternalReview'):
                    if field not in metadata:
                        continue
                    session[field] = metadata[field]
            else:
                session = metadata
        elif session:
            observed_activity = False
            event = payload.get('type')
            if kind == 'event_msg':
                transitions = {'task_started': ('working', 'Working'),
                               'task_complete': ('finished', 'Turn completed'),
                               'turn_aborted': ('idle', 'Interrupted'),
                               'approval_request': ('working', 'Working'),
                               'request_user_input': ('needsAttention', 'Input needed')}
                if event == 'approval_request' and (pending_input or unmatched_input):
                    continue
                if event in transitions:
                    observed_activity = True
                    lifecycle_seen = True
                    session['state'], session['activity'] = transitions[event]
                    if event in ('task_started', 'task_complete', 'turn_aborted'):
                        pending_input.clear()
                        unmatched_input = None
                    elif event == 'request_user_input':
                        call_id = payload.get('call_id')
                        if isinstance(call_id, str) and call_id:
                            pending_input[call_id] = stamp(last_time)
                        else:
                            unmatched_input = stamp(last_time)
                elif (event in ('agent_reasoning', 'agent_message') and not lifecycle_seen
                      and session['state'] != 'needsAttention' and not pending_input and not unmatched_input):
                    session['state'], session['activity'] = 'working', 'Working'
                if event in ('agent_reasoning', 'agent_message') and session['state'] == 'working':
                    observed_activity = True
            elif kind == 'response_item':
                name = str(payload.get('name', ''))
                if event in ('function_call', 'custom_tool_call') and name.endswith('request_user_input'):
                    observed_activity = True
                    session['state'], session['activity'] = 'needsAttention', 'Input needed'
                    call_id = payload.get('call_id')
                    if isinstance(call_id, str) and call_id:
                        pending_input[call_id] = stamp(last_time)
                    else:
                        unmatched_input = stamp(last_time)
                elif event in ('function_call_output', 'custom_tool_call_output'):
                    call_id = payload.get('call_id')
                    if isinstance(call_id, str) and call_id in pending_input:
                        observed_activity = True
                        del pending_input[call_id]
                        if not pending_input and not unmatched_input:
                            session['state'], session['activity'] = 'working', 'Working'
                    elif not lifecycle_seen and session['state'] != 'needsAttention':
                        session['state'], session['activity'] = 'working', 'Working'
                elif (event in ('function_call', 'custom_tool_call', 'reasoning') or
                      (event == 'message' and payload.get('role') == 'assistant')):
                    if not lifecycle_seen and session['state'] != 'needsAttention':
                        session['state'], session['activity'] = 'working', 'Working'
                if (event in ('function_call', 'custom_tool_call', 'function_call_output',
                              'custom_tool_call_output', 'reasoning') or
                        (event == 'message' and payload.get('role') == 'assistant')) and session['state'] == 'working':
                    observed_activity = True
            if observed_activity:
                session['updatedAt'] = stamp(last_time)
    if session:
        set_pending_input(session, pending_input, unmatched_input)
    return read_background(path, session, now, previous_background)


def claude_helper_metadata(path):
    if path.parent.name != 'subagents' or not path.stem.startswith('agent-'):
        return None
    metadata = path.with_suffix('.meta.json')
    try:
        info = metadata.lstat()
    except OSError:
        return None
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022 or info.st_size > 32768:
        return None
    return metadata, info


def claude_helper_finished_at(path, last_activity, now):
    observed = claude_helper_metadata(path)
    if observed is None:
        return None
    metadata, info = observed
    result = bounded_json(metadata, 32768)
    if not isinstance(result, dict) or result.get('finished') is not True:
        return None
    current = claude_helper_metadata(path)
    if current is None or any(getattr(info, field) != getattr(current[1], field)
                              for field in ('st_ino', 'st_mtime_ns', 'st_ctime_ns', 'st_size')):
        return None
    # The explicit flag proves the helper ended. Its write time orders that
    # observation against transcript activity if the same helper later resumes.
    if not parse_time(last_activity, now).timestamp() <= info.st_mtime <= now.timestamp():
        return None
    return datetime.fromtimestamp(info.st_mtime, timezone.utc)


def finish_uncertain_claude_helpers(session, parent_path, now):
    background = session.get('background')
    if not background or session.get('parentId') or session['id'] != parent_path.stem:
        return
    children = parent_path.with_suffix('') / 'subagents'
    for task in tuple(background['tasks']):
        identity = task['id']
        if task['kind'] != 'subagent' or task['status'] not in BACKGROUND_ACTIVE or not background_id(identity):
            continue
        child = children / ('agent-' + identity + '.jsonl')
        try:
            info = child.lstat()
        except OSError:
            continue
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            continue
        # An older child can be outside the transcript inventory. Its exact final
        # marker still supersedes the cached task, unless the child wrote again.
        latest = max(parse_time(task['updatedAt'], now), parse_time(task['observedAt'], now),
                     datetime.fromtimestamp(info.st_mtime, timezone.utc))
        finished = claude_helper_finished_at(child, latest, now)
        if finished is not None:
            observe_background_task(background, identity, 'subagent', 'ended', finished)


def read_claude(path, now, previous_background=None):
    session = None
    title = None
    last_time = now
    compacted_at = set()
    for item in records(path):
        if item is SCAN_GAP:
            if session:
                session.update(state='unknown', activity='Lifecycle outside bounded scan')
                session.pop('_continuedIn', None)
            continue
        if item.get('type') == 'custom-title':
            title = clean(item.get('customTitle'), 90)
            if session and title:
                session['title'] = title
        identity = item.get('sessionId')
        if not isinstance(identity, str) or not identity:
            continue
        last_time = parse_time(item.get('timestamp'), last_time)
        parent = None
        if 'subagents' in path.parts:
            parent = identity
            identity = identity + ':' + path.stem
        if session is None:
            session = base_session(identity, 'claude', item.get('cwd', ''), last_time, title, parent)
        if item.get('cwd'):
            session['project'] = clean(Path(item['cwd']).name, 90)
        kind = item.get('type')
        if kind == 'user' and item.get('isCompactSummary') is True:
            compacted_at.add(stamp(last_time))
            continue
        if kind == 'continued-in' and not parent and identity == session['id'] == path.stem:
            target = canonical_thread_id(item.get('continuedInSessionId'))
            handoff_at = parse_time(item.get('timestamp'), None)
            if target and target != identity and handoff_at and handoff_at <= now:
                session['_continuedIn'] = {'id': target, 'at': stamp(handoff_at)}
        if background_notifications(item):
            continue
        message = item.get('message') or {}
        if not isinstance(message, dict):
            message = {}
        if kind == 'user':
            session['state'], session['activity'] = 'working', 'Working'
        elif kind == 'assistant':
            if message.get('stop_reason') == 'end_turn':
                session['state'], session['activity'] = 'finished', 'Turn completed'
            else:
                session['state'], session['activity'] = 'working', 'Working'
        elif kind == 'system' and item.get('subtype') == 'turn_duration':
            session['state'], session['activity'] = 'finished', 'Turn completed'
        if kind in ('user', 'assistant') or (kind == 'system' and item.get('subtype') == 'turn_duration'):
            session['updatedAt'] = stamp(last_time)
            handoff = session.get('_continuedIn')
            if handoff and last_time > parse_time(handoff['at'], now):
                session.pop('_continuedIn')  # The original transcript has fresh activity.
    if session and session.get('parentId') == path.parent.parent.name and session['state'] in ('working', 'unknown'):
        finished = claude_helper_finished_at(path, session['updatedAt'], now)
        if finished is not None:
            session.update(state='finished', activity='Helper finished', updatedAt=stamp(finished))
    if (session and previous_background and previous_background.get('foregroundState') in ('working', 'unknown') and
            previous_background.get('foregroundUpdatedAt') in compacted_at):
        # A known compaction summary was cached as a user turn by older collectors.
        # Keep the task history and use genuine transcript evidence for the foreground.
        previous_background = dict(previous_background, foregroundState=session['state'],
                                   foregroundUpdatedAt=session['updatedAt'])
        previous_background.pop('foregroundObservedAt', None)
    return read_background(path, session, now, previous_background)


def hook_identity(provider, event):
    identity = event.get('session_id') or event.get('sessionId')
    if not isinstance(identity, str) or not identity:
        return None
    child = event.get('agent_id')
    if isinstance(child, str) and child:
        if child == identity:
            return None
        if provider == 'claude':
            child = identity + ':' + (child if child.startswith('agent-') else 'agent-' + child)
        return child, identity
    if event.get('hook_event_name') in ('SubagentStart', 'SubagentStop'):
        return None  # Internal helpers can fire these without a usable child identity.
    return identity, None


def pending_input_state(session):
    value = session.get('_pendingInput')
    if isinstance(value, dict):
        return dict(value.get('calls', {})), value.get('unknownSince')
    if session.get('state') == 'needsAttention' and session.get('activity') == 'Input needed':
        return {}, session['updatedAt']  # Legacy summaries have no matching-call evidence.
    return {}, None


def set_pending_input(session, calls, unknown_since):
    if len(calls) > MAX_PENDING_INPUTS:
        unknown_since = unknown_since or min(calls.values())
    calls = dict(list(calls.items())[:MAX_PENDING_INPUTS])
    if calls or unknown_since:
        session['_pendingInput'] = {'calls': calls, 'unknownSince': unknown_since}
    else:
        session.pop('_pendingInput', None)


def apply_hook_state(session, event, now):
    result = dict(session)
    target = hook_identity(session.get('provider'), event)
    name = event.get('hook_event_name', '')
    if name in ('SubagentStart', 'SubagentStop') and target is None:
        return result
    if target and target[1] and result.get('id') != clean(target[0], 180):
        return result
    if name == 'Notification' and event.get('notification_type') == 'idle_prompt':
        # Claude emits this after a response has already finished. It is not an input
        # request or a new completion, and must not refresh the lifecycle timestamp.
        calls, unknown = pending_input_state(result)
        if result.get('provider') == 'claude' and result.get('state') == 'unknown' and not calls and not unknown:
            result.update(state='idle', activity='Waiting for a task')
        return result
    supported = {'SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse',
                 'PostToolUseFailure', 'PermissionRequest', 'Notification', 'Stop',
                 'SessionEnd', 'SubagentStart', 'SubagentStop', 'StopFailure', 'Interrupt'}
    if name not in supported or (name == 'Notification' and event.get('notification_type') not in
                                ('permission_prompt', 'elicitation_dialog')):
        return result
    # Starting/resuming a process is not fresh task activity. Preserve known lifecycle evidence.
    if name == 'SessionStart':
        if result.get('state') == 'unknown':
            result.update(state='idle', activity='Waiting for a task')
        return result
    if target and target[1]:
        result.update(parentId=clean(target[1], 180), isHelper=True)
    calls, unknown_since = pending_input_state(result)
    call_id = event.get('tool_use_id') or event.get('call_id')
    progression = name in ('UserPromptSubmit', 'SessionStart', 'SessionEnd', 'Stop',
                           'Interrupt', 'SubagentStart', 'SubagentStop')
    if progression:
        calls = {key: at for key, at in calls.items() if parse_time(at, now) > now}
        if unknown_since and parse_time(unknown_since, now) <= now:
            unknown_since = None
    elif name == 'PostToolUse' and isinstance(call_id, str) and call_id in calls:
        if parse_time(calls[call_id], now) <= now:
            del calls[call_id]
    if name == 'PreToolUse' and str(event.get('tool_name', '')).endswith('request_user_input'):
        if isinstance(call_id, str) and call_id:
            calls[call_id] = stamp(now)
        else:
            unknown_since = stamp(now)
    state, activity = result.get('state', 'unknown'), result.get('activity', '')
    if name in ('UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'SubagentStart'):
        state, activity = 'working', 'Working'
    elif name == 'PermissionRequest':
        if result['provider'] == 'codex':
            # Codex runs the hook before routing to automatic or human review.
            # The exact live terminal reports when a human prompt is pending.
            state, activity = 'working', 'Working'
        else:
            state, activity = 'needsAttention', 'Approval needed'
    elif name == 'Notification' and event.get('notification_type') in ('permission_prompt', 'elicitation_dialog'):
        state, activity = 'needsAttention', 'Input needed'
    elif name in ('Stop', 'SessionEnd', 'SubagentStop'):
        state, activity = 'finished', 'Turn completed'
    elif name in ('StopFailure',):
        state, activity = 'needsAttention', 'Agent error'
    elif name in ('Interrupt', 'SessionStart'):
        state, activity = 'idle', 'Waiting for a task'
    if calls or unknown_since:
        state, activity = 'needsAttention', 'Input needed'
    set_pending_input(result, calls, unknown_since)
    result.update(state=state, activity=activity, updatedAt=stamp(now), source='hook')
    previous = normalized_background(result.get('background'))
    snapshot = event.get('background_tasks') if session.get('provider') == 'claude' and name == 'Stop' and not result.get('isHelper') else None
    if previous or isinstance(snapshot, list):
        background = previous or dict(version=1, tasks=[])
        background.update(foregroundState=state, foregroundUpdatedAt=stamp(now))
        valid_tasks = [task for task in snapshot[:MAX_BACKGROUND_TASKS] if isinstance(task, dict) and
                       background_id(task.get('id')) and isinstance(task.get('status'), str)] if isinstance(snapshot, list) else []
        complete = (isinstance(snapshot, list) and len(snapshot) <= MAX_BACKGROUND_TASKS and
                    len(valid_tasks) == len(snapshot) and len({task['id'] for task in valid_tasks}) == len(valid_tasks))
        if complete:
            background['incomplete'] = False
            background['inventoryAt'] = stamp(now)
            present = {task['id'] for task in snapshot}
            for task in list(background['tasks']):
                if task['status'] in ('running', 'unknown', 'needsAttention') and task['id'] not in present:
                    observe_background_task(background, task['id'], task['kind'], 'ended', now)
        elif isinstance(snapshot, list):
            background['incomplete'] = True
        for task in valid_tasks:
            status = {'running':'running','pending':'running','completed':'completed','failed':'failed','killed':'cancelled','cancelled':'cancelled'}.get(task['status'], 'unknown')
            observe_background_task(background, task['id'], task.get('type'), status, now, task.get('description'))
        if previous or background['tasks'] or background.get('incomplete') or complete:
            result['background'] = background
    return result


def normalize_claude_hook_summary(session):
    """Repair proven legacy idle overwrites once; preserve authoritative newer state.

    History is bounded, so it cannot reconstruct a genuine wait/completion after its
    event is evicted. New and repaired summaries carry their lifecycle independently.
    A legacy wait without a real lifecycle anchor remains conservatively pending.
    """
    events = session.get('_hookEvents', [])
    if (session['provider'] != 'claude' or '_hookEvents' not in session or
            session.get('_hookStateVersion', 0) >= HOOK_STATE_VERSION):
        return session
    result = dict(session)
    result['_hookStateVersion'] = HOOK_STATE_VERSION
    if session['state'] != 'needsAttention' or session['activity'] != 'Input needed' or not any(
            event.get('hook_event_name') == 'Notification' and event.get('notification_type') == 'idle_prompt'
            for event in events):
        return result
    observed_events = []
    for event in events:
        observed = parse_time(event['_observedAt'], None)
        if observed is not None and observed.tzinfo is not None:
            observed_events.append((observed, event))
    if not observed_events:
        return result
    observed_events.sort(key=lambda item: item[0])
    first = observed_events[0][0]
    pending = session.get('_pendingInput', {})
    calls = {}
    for key, at in pending.get('calls', {}).items():
        observed = parse_time(at, None)
        if observed is not None and observed.tzinfo is not None:
            calls[key] = at
    has_anchor = any(
        event.get('hook_event_name') in ('UserPromptSubmit', 'Stop', 'SessionEnd', 'Interrupt',
                                         'SubagentStart', 'SubagentStop', 'PermissionRequest', 'StopFailure') or
        (event.get('hook_event_name') == 'PreToolUse' and event.get('tool_name', '').endswith('request_user_input')) or
        (event.get('hook_event_name') == 'Notification' and event.get('notification_type') in
         ('permission_prompt', 'elicitation_dialog')) for _, event in observed_events)
    if not has_anchor:
        if calls:
            result['updatedAt'] = max(calls.values(), key=lambda at: parse_time(at, first))
        return result  # Idle-only history cannot prove an older real wait was answered.
    idle_times = {observed for observed, event in observed_events
                  if event.get('hook_event_name') == 'Notification' and event.get('notification_type') == 'idle_prompt'}
    unknown = pending.get('unknownSince')
    if parse_time(unknown, None) in idle_times:
        unknown = None  # Only this timestamp has proven idle-notice provenance.
    result.update(state='unknown', activity='', updatedAt=stamp(first))
    result.pop('_pendingInput', None)
    if calls or unknown:
        set_pending_input(result, calls, unknown)
        result.update(state='needsAttention', activity='Input needed')
    for observed, event in observed_events:
        result = apply_hook_state(result, event, observed)
    return result


def state_directory(home=None):
    home = home or Path.home()
    if platform.system() == 'Darwin':
        return home / 'Library/Application Support/Wokintosh/collector'
    return Path(os.environ.get('XDG_STATE_HOME', str(home / '.local/state'))) / 'wokintosh'


def atomic_json(path, data, *, ensure_ascii=True):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.wokintosh-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(data, stream, separators=(',', ':'), ensure_ascii=ensure_ascii)
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def host_identity(state_dir):
    path = state_dir / 'host-id'
    state_dir.mkdir(parents=True, exist_ok=True)
    try:
        return path.read_text().strip()
    except OSError:
        identity = str(uuid.uuid4())
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, 'w') as stream:
                stream.write(identity)
            return identity
        except FileExistsError:
            return path.read_text().strip()


def command_output(args):
    try:
        return subprocess.run(args, capture_output=True, text=True, timeout=2, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return ''


def disk_metrics(path):
    try:
        usage = shutil.disk_usage(path)
        return {'freeBytes': usage.free, 'totalBytes': usage.total}
    except OSError:
        return {'freeBytes': None, 'totalBytes': None}


def mounted_drives():
    """Root plus 64 user volumes; use bounded df measurements for added mounts."""
    mounts = {}
    system = platform.system()
    for line in command_output(['df', '-P', '-k']).splitlines():
        fields = line.split(maxsplit=5)
        if len(fields) != 6 or not fields[1].isdigit():
            continue
        source, mount = fields[0], fields[5]
        mount = re.sub(r'\\([0-7]{3})', lambda match: chr(int(match[1], 8)), mount)
        if not mount.startswith('/') or mount == '/':
            continue
        if system == 'Darwin':
            if not mount.startswith('/Volumes/'):
                continue
        elif system == 'Linux':
            # Real devices and network shares only. Container /etc file binds and
            # pseudo/system mounts are not useful disk selections.
            excluded = ('/dev', '/proc', '/sys', '/etc', '/boot', '/snap',
                        '/var/lib/docker', '/var/lib/containerd')
            if any(mount == prefix or mount.startswith(prefix + '/') for prefix in excluded):
                continue
            if (mount == '/run' or mount.startswith('/run/')) and not mount.startswith('/run/media/'):
                continue
            if not (source.startswith('/dev/') or ':' in source or source.startswith('//')):
                continue
        else:
            continue
        try:
            total, free = int(fields[1]) * 1024, int(fields[3]) * 1024
            if total < 0 or free < 0:
                raise ValueError('negative disk measurement')
            metrics = {'freeBytes': free, 'totalBytes': total}
        except ValueError:
            metrics = {'freeBytes': None, 'totalBytes': None}
        mounts[mount] = metrics
    # df already obtains filesystem statistics in a process with a two-second
    # timeout. Restatting each user mount here can block indefinitely on stale
    # network volumes and prevent otherwise healthy session snapshots.
    return [{'id': '/', 'name': 'System', 'mountPoint': '/', **disk_metrics('/')}]+[
        {'id': mount, 'name': Path(mount).name, 'mountPoint': mount, **mounts[mount]}
        for mount in sorted(mounts)[:64]]


def macos_cpu_ticks():
    """Read aggregate Mach host CPU ticks; percentages require two observations."""
    import ctypes
    try:
        library = ctypes.CDLL('/usr/lib/libSystem.B.dylib')
        library.mach_host_self.restype = ctypes.c_uint
        library.host_statistics.argtypes = (ctypes.c_uint, ctypes.c_int, ctypes.c_void_p,
                                            ctypes.POINTER(ctypes.c_uint))
        ticks = (ctypes.c_uint * 4)()
        count = ctypes.c_uint(4)
        if library.host_statistics(library.mach_host_self(), 3, ticks, ctypes.byref(count)) != 0:
            return None
        return sum(ticks), ticks[2]  # CPU_STATE_IDLE in HOST_CPU_LOAD_INFO.
    except (OSError, AttributeError):
        return None


def system_stats(home, state_dir):
    usage = disk_metrics(home)
    result = {'diskFreeBytes': usage['freeBytes'], 'diskTotalBytes': usage['totalBytes'],
              'drives': mounted_drives()}
    if platform.system() == 'Linux':
        try:
            mem = {}
            for line in Path('/proc/meminfo').read_text().splitlines():
                key, value = line.split(':', 1)
                mem[key] = int(value.strip().split()[0]) * 1024
            result.update(memoryTotalBytes=mem['MemTotal'], memoryUsedBytes=mem['MemTotal']-mem['MemAvailable'])
            cpu = [int(v) for v in Path('/proc/stat').read_text().splitlines()[0].split()[1:]]
            total, idle = sum(cpu[:8]), cpu[3] + (cpu[4] if len(cpu) > 4 else 0)
            previous_path = state_dir / 'cpu.json'
            try:
                previous = json.loads(previous_path.read_text())
                delta = total - previous['total']
                if delta > 0:
                    result['cpuPercent'] = max(0, min(100, 100*(1-(idle-previous['idle'])/delta)))
            except (OSError, ValueError, KeyError, TypeError):
                pass
            atomic_json(previous_path, {'total': total, 'idle': idle})
        except (OSError, ValueError, KeyError):
            pass
    elif platform.system() == 'Darwin':
        try:
            total = int(command_output(['/usr/sbin/sysctl', '-n', 'hw.memsize']).strip())
            output = command_output(['/usr/bin/vm_stat'])
            import re
            page_match = re.search(r'page size of (\d+) bytes', output)
            page_size = int(page_match.group(1)) if page_match else 16384
            pages = {}
            for line in output.splitlines()[1:]:
                key, _, value = line.partition(':')
                if value.strip().rstrip('.').isdigit():
                    pages[key] = int(value.strip().rstrip('.'))
            free = (pages.get('Pages free', 0)+pages.get('Pages inactive', 0)+pages.get('Pages speculative', 0))*page_size
            result.update(memoryTotalBytes=total, memoryUsedBytes=max(0,total-free))
        except (ValueError, OSError):
            pass
        try:
            ticks = macos_cpu_ticks()
            if ticks is not None:
                total_ticks, idle_ticks = ticks
                previous_path = state_dir / 'macos-cpu.json'
                try:
                    previous = json.loads(previous_path.read_text())
                    delta = total_ticks - previous['total']
                    idle_delta = idle_ticks - previous['idle']
                    if delta > 0 and 0 <= idle_delta <= delta:
                        result['cpuPercent'] = 100 * (1 - idle_delta / delta)
                except (OSError, ValueError, KeyError, TypeError):
                    pass
                atomic_json(previous_path, {'total': total_ticks, 'idle': idle_ticks})
        except (ValueError, OSError):
            pass
    return result


def valid_session(value, provider=None):
    """Validate persisted summaries; whitelist fields so cache contents cannot add bodies."""
    if not isinstance(value, dict) or value.get('provider') not in PROVIDERS:
        return None
    if provider and value['provider'] != provider:
        return None
    if not isinstance(value.get('state'), str) or value['state'] not in STATES:
        return None
    for field in SESSION_FIELDS[:7]:
        if not isinstance(value.get(field), str) or len(value[field]) > 180:
            return None
    if not value['id'] or not isinstance(value.get('parentId'), (str, type(None))):
        return None
    if isinstance(value.get('parentId'), str) and len(value['parentId']) > 180:
        return None
    try:
        datetime.fromisoformat(value['updatedAt'].replace('Z', '+00:00'))
    except ValueError:
        return None
    if 'isHelper' in value and not isinstance(value['isHelper'], bool):
        return None
    if value.get('goalBlocked') is not None and not isinstance(value['goalBlocked'], bool):
        return None
    result = {field: value.get(field) for field in SESSION_FIELDS}
    started = parse_time(value.get('_startedAt'), None)
    if started:
        result['_startedAt'] = stamp(started)
    result.pop('background', None)
    background = normalized_background(value.get('background'))
    if background:
        result['background'] = background
    # Wire targets are regenerated from bounded provider evidence, never trusted
    # merely because a cached summary contained an arbitrary openURLs object.
    result.pop('openURLs', None)
    thread_id = canonical_thread_id(value.get('_codexThreadID'))
    if value['provider'] == 'codex' and thread_id == value['id']:
        result['_codexThreadID'] = thread_id
    bridge_id = valid_bridge_id(value.get('_bridgeSessionID'))
    if value['provider'] == 'claude' and bridge_id:
        result['_bridgeSessionID'] = bridge_id
    handoff = value.get('_continuedIn')
    if value['provider'] == 'claude' and isinstance(handoff, dict):
        target = canonical_thread_id(handoff.get('id'))
        at = parse_time(handoff.get('at'), None)
        if target and target != result['id'] and at:
            result['_continuedIn'] = {'id': target, 'at': stamp(at)}
    result['isHelper'] = value.get('isHelper', False) or bool(value.get('parentId'))
    if value['provider'] == 'codex' and result['isHelper'] and value.get('_codexInternalReview') is True:
        result['_codexInternalReview'] = True
    if value['provider'] in ADDITIONAL_PROVIDERS:
        if ((value['provider'] == 'opencode' and not opencode_identity(value['id'])) or
                (value['provider'] == 'antigravity' and not canonical_thread_id(value['id'])) or
                (value.get('parentId') is not None and not provider_event_id(value['parentId']))):
            return None
        for field in ('title', 'project', 'activity'):
            result[field] = provider_text(result[field], 90 if field != 'activity' else 180)
        if background:
            for task in background['tasks']:
                if not provider_event_id(task['id']):
                    return None
                task['label'] = provider_text(task['label'], 90)
        if value['provider'] == 'opencode':
            private = normalized_opencode_private(value)
            if private is None:
                return None
            result.update(private)
            if private['_opencodeHumanFork']:
                result.update(parentId=None, isHelper=False)
    if type(value.get('_hookStateVersion')) is int and value['_hookStateVersion'] >= HOOK_STATE_VERSION:
        result['_hookStateVersion'] = value['_hookStateVersion']
    pending = value.get('_pendingInput')
    if pending is not None:
        if not isinstance(pending, dict) or not isinstance(pending.get('calls'), dict):
            return None
        calls, unknown = pending['calls'], pending.get('unknownSince')
        if len(calls) > MAX_PENDING_INPUTS or any(
                not isinstance(key, str) or len(key) > 180 or not isinstance(at, str) or len(at) > 50
                for key, at in calls.items()):
            return None
        if unknown is not None and (not isinstance(unknown, str) or len(unknown) > 50):
            return None
        set_pending_input(result, calls, unknown)
    binding = rex_binding(value.get('_rexBinding')) if value['provider'] == 'codex' else None
    if binding and not result['isHelper']:
        binding_at = parse_time(value['_rexBinding'].get('boundAt'), None)
        if binding_at:
            result['_rexBinding'] = dict(binding, boundAt=stamp(binding_at))
    events = value.get('_hookEvents')
    if events is not None:
        if not isinstance(events, list) or len(events) > MAX_HOOK_EVENTS:
            return None
        if any(not isinstance(event, dict) or not isinstance(event.get('_observedAt'), str) or
               any(not isinstance(item, str) or len(item) > 180 for item in event.values())
               for event in events):
            return None
        result['_hookEvents'] = [{key: event[key] for key in HOOK_EVENT_FIELDS if key in event}
                                 for event in events]
    if result['provider'] == 'codex' and result['state'] == 'needsAttention' and result['activity'] == 'Approval needed':
        # Older provider summaries mistook pre-review observations for a prompt.
        # Verified OSC state is overlaid later and isn't stored in these summaries.
        result.update(state='working', activity='Working')
        if background and background['foregroundState'] == 'needsAttention':
            background['foregroundState'] = 'working'
    return normalize_claude_hook_summary(result)


def load_parse_cache(path):
    try:
        with path.open('rb') as stream:
            content = stream.read(MAX_CACHE_BYTES + 1)
        if len(content) > MAX_CACHE_BYTES:
            return {}
        data = json.loads(content)
        if (not isinstance(data, dict) or data.get('version') != CACHE_VERSION or
                not isinstance(data.get('entries'), dict) or len(data['entries']) > MAX_CACHE_ENTRIES):
            return {}
        return data['entries']
    except (OSError, ValueError):
        return {}


def save_parse_cache(path, entries, previous=None):
    # Store only this poll's bounded discovery set, dropping deleted/old transcript entries.
    bounded = {}
    size = 64
    for key, entry in list(entries.items())[:MAX_CACHE_ENTRIES]:
        size += len(json.dumps({key: entry}, separators=(',', ':')).encode())
        if size > MAX_CACHE_BYTES - 1024:
            break
        bounded[key] = entry
    if bounded == previous:
        return
    try:
        atomic_json(path, {'version': CACHE_VERSION, 'entries': bounded})
    except OSError:
        pass  # A cache write failure must not hide otherwise readable sessions.



def read_codex_goals(home):
    """A complete, bounded metadata observation, or None when absence is unproven."""
    path = home / '.codex/goals_1.sqlite'
    if sqlite3 is None:
        return None
    connection = None
    deadline = time.monotonic() + 0.15
    try:
        if not path.is_file():
            return None
        # mode=ro must see committed WAL changes; immutable=1 would silently miss them.
        connection = sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True,
                                     timeout=0.05, isolation_level=None)
        connection.set_progress_handler(lambda: time.monotonic() > deadline, 1000)
        connection.execute('PRAGMA query_only=ON')
        connection.execute('BEGIN')
        kind = connection.execute("SELECT type FROM sqlite_master WHERE name='thread_goals'").fetchone()
        if kind != ('table',):
            return None
        columns = {row[1]: row[2].upper() for row in connection.execute('PRAGMA table_info(thread_goals)')}
        required = {'thread_id': 'TEXT', 'goal_id': 'TEXT', 'status': 'TEXT',
                    'created_at_ms': 'INTEGER', 'updated_at_ms': 'INTEGER'}
        if any(columns.get(name) != kind for name, kind in required.items()):
            return None
        # SQL bounds text before it crosses into Python, including malformed huge IDs.
        query = """SELECT
            CASE WHEN typeof(thread_id)='text' AND length(thread_id) BETWEEN 1 AND 180
                 AND length(CAST(thread_id AS BLOB))<=720 THEN thread_id END,
            CASE WHEN typeof(goal_id)='text' AND length(goal_id) BETWEEN 1 AND 180
                 AND length(CAST(goal_id AS BLOB))<=720 THEN goal_id END,
            CASE WHEN typeof(status)='text' AND length(status)<=32
                 AND length(CAST(status AS BLOB))<=128 THEN status END,
            CASE WHEN typeof(created_at_ms)='integer' THEN created_at_ms END,
            CASE WHEN typeof(updated_at_ms)='integer' THEN updated_at_ms END
            FROM thread_goals LIMIT ?"""
        rows = connection.execute(query, (MAX_GOAL_MARKERS + 1,)).fetchall()
        if len(rows) > MAX_GOAL_MARKERS:
            return None
        result = {}
        for identity, goal_id, status, created, updated in rows:
            if (not isinstance(identity, str) or not identity.isprintable() or
                    identity != clean(identity, 180) or not isinstance(goal_id, str) or
                    not goal_id.isprintable() or goal_id != clean(goal_id, 180) or
                    status not in CODEX_GOAL_STATUSES or
                    type(created) is not int or type(updated) is not int or
                    not 0 <= created <= updated <= 253402300799999 or identity in result):
                return None
            result[identity] = {'goalId': goal_id, 'status': status,
                                'updatedAt': stamp(datetime.fromtimestamp(updated / 1000, timezone.utc))}
        return result
    except (OSError, ValueError, OverflowError, sqlite3.Error):
        return None
    finally:
        if connection is not None:
            connection.close()


def load_codex_goal_bindings(path):
    """Separate provenance survives older observers rewriting a marker's fields."""
    try:
        with path.open('rb') as stream:
            raw = stream.read(MAX_CACHE_BYTES + 1)
        value = json.loads(raw) if len(raw) <= MAX_CACHE_BYTES else None
        entries = value.get('goals') if isinstance(value, dict) and value.get('version') == 1 else None
        if not isinstance(entries, dict) or len(entries) > MAX_GOAL_MARKERS:
            return {}
        result = {}
        for identity, entry in entries.items():
            if (not isinstance(identity, str) or not identity or identity != clean(identity, 180) or
                    not isinstance(entry, dict) or not isinstance(entry.get('goalId'), str) or
                    not entry['goalId'] or entry['goalId'] != clean(entry['goalId'], 180) or
                    not isinstance(entry.get('updatedAt'), str) or len(entry['updatedAt']) > 50):
                return {}
            datetime.fromisoformat(entry['updatedAt'].replace('Z', '+00:00'))
            result[identity] = {key: entry[key] for key in ('goalId', 'updatedAt')}
        return result
    except (OSError, ValueError, TypeError):
        return {}


def reconcile_codex_goals(sessions, markers, goals, state_dir):
    """Called under the marker lock; automatic evidence never replaces explicit marks."""
    binding_path = state_dir / 'codex-goal-bindings.json'
    previous = load_codex_goal_bindings(binding_path)
    bindings = dict(previous)
    for key, (path, marker) in list(markers.items()):
        if key[0] != 'codex' or marker.get('_goalSource') == 'explicit':
            continue
        goal = goals.get(key[1])
        known = marker.get('_goalSource') == 'codex' or key[1] in bindings
        if known and (goal is None or goal['status'] not in CODEX_BLOCKED_STATUSES):
            path.unlink(missing_ok=True)
            del markers[key]
    pending = [(identity, goal) for identity, goal in goals.items()
               if goal['status'] in CODEX_BLOCKED_STATUSES and
               ('codex', identity) not in markers]
    # Existing explicit/legacy marks have priority when the shared bounded store is full.
    available = max(0, MAX_GOAL_MARKERS - len(markers))
    pending.sort(key=lambda item: item[1]['updatedAt'], reverse=True)
    eligible = {identity for identity, goal in pending[:available]}
    for identity, goal in goals.items():
        if goal['status'] not in CODEX_BLOCKED_STATUSES:
            continue
        key = ('codex', identity)
        old = markers.get(key)
        if old is not None and old[1].get('_goalSource') == 'explicit':
            continue
        if old is None and identity not in eligible:
            continue
        current = sessions.get(key)
        if current is not None:
            marker = compact_goal_marker(current)
        elif old is not None:
            marker = compact_goal_marker(old[1])
        else:
            marker = base_session(identity, 'codex', '', parse_time(goal['updatedAt'], datetime.now(timezone.utc)))
        marker.update(state='blocked', activity='Goal blocked', updatedAt=goal['updatedAt'],
                      _goalSource='codex', _goalId=goal['goalId'])
        path = goal_marker_path(state_dir, 'codex', identity)
        if old is None or marker != old[1]:
            write_goal_marker(path, marker)
        markers[key] = (path, marker)
        bindings[identity] = {field: goal[field] for field in ('goalId', 'updatedAt')}
    # Keep deletion receipts too: a delayed old helper must not resurrect a known goal.
    bindings = dict(sorted(bindings.items(), key=lambda item: item[1]['updatedAt'],
                           reverse=True)[:MAX_GOAL_MARKERS])
    if bindings != previous:
        atomic_json(binding_path, {'version': 1, 'goals': bindings})


def goal_marker_path(state_dir, provider, identity):
    key = hashlib.sha256((provider + '\0' + identity).encode()).hexdigest()
    return state_dir / 'goals' / (key + '.json')


def compact_goal_marker(value):
    return {field: value[field] for field in GOAL_MARKER_FIELDS if field in value}


def write_goal_marker(path, value):
    marker = compact_goal_marker(value)
    if len(json.dumps(marker, separators=(',', ':'), ensure_ascii=False).encode()) > MAX_GOAL_MARKER_BYTES:
        raise ValueError('Goal marker is too large')
    atomic_json(path, marker, ensure_ascii=False)


def load_goal_marker(path, strict=False, *, recover_oversized=False):
    try:
        limit = MAX_LEGACY_GOAL_MARKER_BYTES if recover_oversized else MAX_GOAL_MARKER_BYTES
        with path.open('rb') as stream:
            data = stream.read(limit + 1)
        if len(data) > limit:
            raise ValueError('Goal marker is too large')
        raw = json.loads(data)
        oversized = len(data) > MAX_GOAL_MARKER_BYTES
        if oversized:
            # Older collectors copied live task inventories into automatic goal
            # records. Recover only that known format under the marker-store lock.
            if (not isinstance(raw, dict) or raw.get('provider') != 'codex' or
                    raw.get('_goalSource') != 'codex' or not isinstance(raw.get('background'), dict) or
                    not isinstance(raw.get('id'), str) or path.is_symlink() or
                    goal_marker_path(path.parent.parent, 'codex', raw['id']) != path):
                raise ValueError('Goal marker is too large')
            raw = compact_goal_marker(raw)
        result = valid_session(raw)
        if result is None or result['state'] != 'blocked':
            raise ValueError('Invalid goal marker')
        result.pop('goalBlocked', None)
        source = raw.get('_goalSource')
        if source is not None:
            if source not in ('explicit', 'codex') or (source == 'codex' and result['provider'] != 'codex'):
                raise ValueError('Invalid goal source')
            result['_goalSource'] = source
        goal_id = raw.get('_goalId')
        if goal_id is not None:
            if not isinstance(goal_id, str) or not goal_id or goal_id != clean(goal_id, 180):
                raise ValueError('Invalid goal identity')
            result['_goalId'] = goal_id
        if oversized:
            write_goal_marker(path, result)
        return result
    except (OSError, ValueError, TypeError):
        if strict:
            raise
        return None


def set_goal_status(state_dir, provider, identity, status, now, title=None, project=None, source='explicit'):
    """Persist only an explicit goal status and small display metadata, never a goal body."""
    if (provider not in PROVIDERS or not isinstance(identity, str) or
            not identity or len(identity) > 180 or identity != clean(identity, 180) or
            status not in ('blocked', 'stalled', 'paused', 'active', 'complete') or
            source not in ('explicit', 'codex') or (source == 'codex' and provider != 'codex')):
        raise ValueError('Invalid goal provider, session identity or status')
    path = goal_marker_path(state_dir, provider, identity)
    path.parent.mkdir(parents=True, exist_ok=True)
    # Cross-process status writes and pruning share one bounded store on macOS/Linux.
    with (path.parent / '.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        existing = load_goal_marker(path)
        if source == 'codex' and existing is not None and existing.get('_goalSource') == 'explicit':
            return
        if status in ('active', 'complete'):
            if source == 'explicit' or (existing is not None and existing.get('_goalSource') == 'codex'):
                path.unlink(missing_ok=True)
            return
        entry = dict(existing) if existing else base_session(identity, provider, '', now)
        entry.update(state='blocked', activity='Goal blocked', _goalSource=source)
        if title is not None:
            entry['title'] = clean(title, 90) or entry['title']
        if project is not None:
            entry['project'] = clean(project, 90) or entry['project']
        if entry != existing:
            entry['updatedAt'] = stamp(now)
            write_goal_marker(path, entry)
        paths = sorted(path.parent.glob('*.json'), key=lambda item: item.stat().st_mtime_ns, reverse=True)
        for old in paths[MAX_GOAL_MARKERS:]:
            old.unlink(missing_ok=True)


def structured_goal_status(provider, event):
    """Only recognized successful goal-tool envelopes can change a durable marker."""
    if provider != 'codex' or event.get('hook_event_name') != 'PostToolUse':
        return None
    name = event.get('tool_name')
    if name not in ('update_goal', 'get_goal', 'functions.update_goal', 'functions.get_goal'):
        return None
    def object_value(value):
        if isinstance(value, str) and len(value) <= 65536:
            try:
                value = json.loads(value)
            except ValueError:
                return None
        return value if isinstance(value, dict) else None
    response = object_value(event.get('tool_response'))
    if response is None:
        return None
    if response and (response.get('isError') is True or response.get('error') or response.get('success') is False):
        return None
    if name in ('get_goal', 'functions.get_goal') and 'goal' in response and response['goal'] is None:
        return 'complete'  # Verified successful get_goal no-goal envelope, unlike {}.
    goal = response.get('goal', response)
    status = goal.get('status') if isinstance(goal, dict) else None
    return status if status in ('blocked', 'paused', 'active', 'complete') else None


def merge_goal_markers(sessions, state_dir, home=None, transcript_identities=frozenset()):
    directory = state_dir / 'goals'
    if not directory.exists() and home is None:
        return set()
    try:
        directory.mkdir(parents=True, exist_ok=True)
        # Read and classify under the same lock as explicit status writes, so one
        # concurrently cleared marker cannot make unrelated goals disappear.
        with (directory / '.lock').open('a') as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            paths = sorted(directory.glob('*.json'), key=lambda item: item.stat().st_mtime_ns,
                           reverse=True)[:MAX_GOAL_MARKERS]
            retained = set()
            complete = True
            markers = {}
            for path in paths:
                try:
                    marker = load_goal_marker(path, strict=True, recover_oversized=True)
                except (OSError, ValueError, TypeError):
                    complete = False
                    continue
                key = (marker['provider'], marker['id'])
                markers[key] = (path, marker)
            # Read after acquiring the marker lock: a queued hook may have committed
            # a new goal or cleared an old one while this snapshot was waiting.
            codex_goals = read_codex_goals(home) if home is not None else None
            if codex_goals is not None:
                reconcile_codex_goals(sessions, markers, codex_goals, state_dir)
            for key, (path, marker) in markers.items():
                retained.add(key)
                current = sessions.get(key)
                if current is not None and (key in transcript_identities or current.get('isHelper') or current.get('parentId')):
                    classified = dict(marker)
                    # A saved transcript supersedes a prior hook-only helper guess,
                    # including when that classification was retained with a goal.
                    classified['isHelper'] = bool(current.get('isHelper') or current.get('parentId'))
                    classified['parentId'] = (current.get('parentId') if key in transcript_identities else
                                              current.get('parentId') or marker.get('parentId'))
                    if classified != marker:
                        write_goal_marker(path, classified)
                        marker = classified
                if current is None:
                    sessions[key] = marker
                else:
                    if marker.get('isHelper'):
                        current['isHelper'] = True
                        current['parentId'] = current.get('parentId') or marker.get('parentId')
                    if current['state'] != 'needsAttention':
                        # Turn completion does not prove an unfinished goal resolved.
                        current.update(state='blocked', activity='Goal blocked')
                        current['updatedAt'] = max((current['updatedAt'], marker['updatedAt']),
                                                  key=lambda value: parse_time(value, datetime.min.replace(tzinfo=timezone.utc)))
                sessions[key]['goalBlocked'] = True
            return retained if complete else None
    except (OSError, ValueError, TypeError):
        return None  # An incomplete store cannot prove that a goal was cleared.


def shared_source_date(value):
    """Validate transport dates without inventing a fresh timestamp on failure."""
    if not isinstance(value, str) or len(value) > 512 or not re.fullmatch(
            r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})', value):
        return None
    try:
        date = datetime.fromisoformat(value.replace('Z', '+00:00'))
        return date.astimezone(timezone.utc) if date.utcoffset() is not None else None
    except (ValueError, OverflowError):
        return None


def shared_source_text(value):
    if not isinstance(value, str) or len(value) > 512:
        return False
    try:
        value.encode('utf-8')  # Reject lone surrogates that Swift JSONDecoder cannot represent.
        return True
    except UnicodeEncodeError:
        return False


def shared_source_base(value):
    if (not isinstance(value, dict) or type(value.get('available')) is not bool or
            shared_source_date(value.get('updatedAt')) is None or not shared_source_text(value.get('status'))):
        return None
    return {field: value[field] for field in ('available', 'updatedAt', 'status')}


def now_playing_uuid(value):
    return canonical_thread_id(value) if isinstance(value, str) and value == value.lower() else None


def shared_music(value, generated_at, now, allow_controls=False):
    result = shared_source_base(value)
    if result is None:
        return None
    if not result['available']:
        return dict(result, title='', artist='', album='', isPlaying=False, position=0, duration=0)
    if (not all(shared_source_text(value.get(field)) for field in ('title', 'artist', 'album')) or
            type(value.get('isPlaying')) is not bool):
        return None
    duration, position = value.get('duration'), value.get('position')
    if (type(duration) not in (int, float) or not 0 <= duration <= 604800 or
            type(position) not in (int, float) or not 0 <= position <= duration):
        return None
    result.update({field: value[field] for field in ('title', 'artist', 'album', 'isPlaying', 'position', 'duration')})
    # The original timestamps remain on the wire so clients can visibly label stale data.
    if any(not -30 <= (now - date).total_seconds() <= 90
           for date in (generated_at, shared_source_date(value['updatedAt']))):
        result['isPlaying'] = False
    elif allow_controls and (target := now_playing_uuid(value.get('controlID'))):
        result['controlID'] = target
    artwork = value.get('artworkBase64')
    if isinstance(artwork, str) and 0 < len(artwork) <= 4 * ((MAX_SHARED_ARTWORK_BYTES + 2) // 3):
        try:
            data = base64.b64decode(artwork, validate=True)
            if len(data) <= MAX_SHARED_ARTWORK_BYTES and base64.b64encode(data).decode('ascii') == artwork:
                result['artworkBase64'] = artwork
        except (binascii.Error, ValueError):
            pass  # A bad optional thumbnail need not hide an otherwise valid song.
    return result


def shared_calendar(value, now, allowed_ids=None, calendar_limit=128, event_limit=256):
    result = shared_source_base(value)
    if result is None:
        return None
    if not result['available']:
        return dict(result, calendars=[], events=[])
    if not isinstance(value.get('calendars'), list) or not isinstance(value.get('events'), list):
        return None
    calendars = []
    for item in value['calendars']:
        if (isinstance(item, dict) and all(shared_source_text(item.get(field)) for field in ('id', 'title', 'sourceTitle'))
                and (allowed_ids is None or item['id'] in allowed_ids)):
            calendars.append({field: item[field] for field in ('id', 'title', 'sourceTitle')})
            if len(calendars) == calendar_limit:
                break
    selected = {item['id'] for item in calendars}
    events = []
    for item in value['events']:
        if (not isinstance(item, dict) or
                not all(shared_source_text(item.get(field)) for field in ('id', 'title', 'calendarID', 'calendarTitle')) or
                type(item.get('isAllDay')) is not bool or item['calendarID'] not in selected):
            continue
        start, end = shared_source_date(item.get('startDate')), shared_source_date(item.get('endDate'))
        if start is None or end is None or end <= start or end <= now or start >= now + timedelta(days=7):
            continue
        events.append({field: item[field] for field in ('id', 'title', 'startDate', 'endDate',
                                                       'isAllDay', 'calendarID', 'calendarTitle')})
    events.sort(key=lambda item: shared_source_date(item['startDate']))
    result.update(calendars=calendars, events=events[:event_limit])
    return result


def private_source_json(path, limit, directory=None):
    try:
        # O_NONBLOCK keeps a malicious FIFO from stalling collection before fstat;
        # O_NOFOLLOW checks the opened object rather than a racy path preflight.
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                              dir_fd=directory), 'rb') as stream:
            info = os.fstat(stream.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                    info.st_mode & 0o077 or info.st_size > limit):
                return None
            data = stream.read(limit + 1)
        value = json.loads(data) if len(data) <= limit else None
        return value if isinstance(value, dict) else None
    except (OSError, ValueError, TypeError, OverflowError, RecursionError):
        return None


def codexbar_executable(home):
    if platform.system() == 'Darwin':
        for directory in (Path('/Applications'), home / 'Applications'):
            candidate = directory / 'CodexBar.app/Contents/Helpers/CodexBarCLI'
            if candidate.is_file() and os.access(candidate, os.X_OK):
                return str(candidate)
    return shutil.which('codexbar')


def codexbar_windows(row, provider, now):
    def epoch(value, upper):
        date = parse_time(value, None)
        return date.timestamp() if date and 0 < date.timestamp() <= upper else None

    def percentage(value):
        return value if type(value) in (float, int) and 0 <= value <= 100 else None

    observed = epoch(row.get('updatedAt'), now.timestamp() + 60)
    raw = row.get('windows')
    windows = []
    if isinstance(raw, list) and observed is not None:
        for window in raw[:24]:
            if not isinstance(window, dict) or window.get('idle') is True:
                continue
            kind, label = window.get('kind'), window.get('label')
            if not isinstance(kind, str) or not re.fullmatch(r'[a-zA-Z0-9_-]{1,80}', kind):
                continue
            if provider == 'antigravity' and kind == 'antigravity-offline-conversations':
                continue
            if not isinstance(label, str) or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9 .()+/_-]{0,63}', label):
                label = kind.replace('-', ' ').replace('_', ' ')
            minutes = window.get('windowMinutes')
            if type(minutes) is not int or not 1 <= minutes <= 527040:
                minutes = None
            if kind == 'session' and (minutes == 300 or (minutes is None and provider in ('claude', 'codex') and label.lower() == 'session')):
                label = '5-hour'
            remaining = None
            if window.get('usageKnown') is not False:
                remaining = percentage(window.get('remainingPercent'))
                used = window.get('usedPercent')
                if remaining is None and type(used) in (float, int) and 0 <= used < float('inf'):
                    remaining = max(0, 100 - used)
            reset = epoch(window.get('resetAt'), now.timestamp() + 366 * 86400)
            if remaining is not None or reset is not None:
                windows.append(dict(kind=kind, label=label[:64], remaining=remaining, resetsAt=reset,
                                    windowMinutes=minutes))
    return observed, windows


def antigravity_cache_windows(standard, extra):
    families = {}
    for window in extra:
        kind = window['kind']
        if isinstance(kind, str) and kind.startswith('antigravity-quota-summary-'):
            family = re.sub(r'-(?:5h|weekly)$', '', kind)
            families.setdefault(family, []).append(window)
    if not families:
        return standard + extra

    # CodexBar uses the standard slots as menu-bar aliases for these same quota buckets.
    idle = [lanes for lanes in families.values() if all(
        window['usageKnown'] and type(window['usedPercent']) in (int, float) and window['usedPercent'] == 0
        for window in lanes)]
    if len(idle) < len(families):
        for lanes in idle:
            for window in lanes:
                window['idle'] = True
    return extra


def codexbar_app_windows(home, now):
    """Read CodexBar's opt-in, same-user CLI quota cache from the running app."""
    directory = home / 'Library/Application Support/CodexBar/CLIUsageCache'
    try:
        fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            info = os.fstat(fd)
            cache = private_source_json('usage.json', 256 * 1024, directory=fd) if (
                info.st_uid == os.getuid() and not info.st_mode & 0o077) else None
        finally:
            os.close(fd)
    except OSError:
        return {}
    entries = (cache or {}).get('entries')
    if not isinstance(entries, list) or len(entries) > 128:
        return {}
    cached = {}
    for entry in entries:
        if not isinstance(entry, dict) or not isinstance(entry.get('provider'), str):
            continue
        usage = entry.get('usage')
        if not isinstance(usage, dict):
            continue
        observed = parse_time(usage.get('updatedAt'), None)
        if not observed or not 0 <= (now - observed).total_seconds() <= 3600:
            continue
        standard = []
        extra_windows = []

        def append_window(target, window, kind, label, usage_known=True):
            if isinstance(window, dict) and window.get('isSyntheticPlaceholder') is not True:
                target.append(dict(kind=kind, label=label, usedPercent=window.get('usedPercent'),
                                   windowMinutes=window.get('windowMinutes'), resetAt=window.get('resetsAt'),
                                   usageKnown=usage_known and window.get('usageKnown') is not False))
        for field, kind, default in (('primary', 'session', 'Session'), ('secondary', 'weekly', 'Weekly'),
                                     ('tertiary', 'tertiary', 'Additional quota')):
            window = usage.get(field)
            if isinstance(window, dict):
                append_window(standard, window, kind, window.get('title') or default)
        extras = usage.get('extraRateWindows')
        if isinstance(extras, list):
            for extra in extras[:24]:
                if isinstance(extra, dict):
                    append_window(extra_windows, extra.get('window'), extra.get('id'), extra.get('title'),
                                  usage_known=extra.get('usageKnown') is not False)
        provider = entry['provider']
        windows = (antigravity_cache_windows(standard, extra_windows) if provider == 'antigravity'
                   else standard + extra_windows)
        if windows:
            cached[provider] = dict(updatedAt=usage['updatedAt'], windows=windows)
    return cached


def codexbar_usage(home, state_dir, now):
    setting = None if state_dir.is_symlink() else private_source_json(state_dir / 'codexbar-usage.json', 256)
    if not setting or setting.get('enabled') is not True:
        return {'status': 'disabled', 'providers': []}
    exe = codexbar_executable(home)
    if exe is None:
        return {'status': 'unavailable', 'providers': []}
    payload = bounded_process_output([exe, 'dashboard', '--identity', 'redacted', '--no-cost', '--timeout', '15'],
                                     time.monotonic() + 17)
    try:
        data = json.loads(payload) if payload else None
    except (ValueError, RecursionError):
        data = None
    if not isinstance(data, dict) or data.get('schemaVersion') != 1 or not isinstance(data.get('providers'), list):
        return {'status': 'unavailable', 'providers': []}
    providers = {}
    app_windows = codexbar_app_windows(home, now) if platform.system() == 'Darwin' else {}
    for row in data['providers'][:128]:
        if not isinstance(row, dict) or row.get('enabled') is not True:
            continue
        provider = row.get('id')
        if not isinstance(provider, str) or not re.fullmatch(r'[a-z0-9][a-z0-9-]{0,47}', provider):
            continue
        observed, windows = codexbar_windows(row, provider, now)
        unavailable = row.get('error') is not None or (provider == 'antigravity' and not windows)
        if not windows and unavailable and provider in app_windows:
            observed, windows = codexbar_windows(app_windows[provider], provider, now)
            unavailable = not windows
        if not windows and not unavailable:
            continue
        name = row.get('name')
        if not isinstance(name, str) or not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9 .()+/_-]{0,63}', name):
            name = provider
        providers[provider] = dict(provider=provider, name=name, observedAt=observed, windows=windows,
                                   unavailable=unavailable)
        if len(providers) >= 24:
            break
    return {'status': 'ready', 'providers': list(providers.values())}


def source_version_one(value):
    return value is not None and type(value.get('version')) is int and value['version'] == 1


def now_playing_directory(home):
    if platform.system() == 'Darwin':
        return home / 'Library/Application Support/FleetBridge/Sources'
    return home / '.local/state/fleetbridge/sources'


@contextmanager
def open_music_sources(home, create=False):
    """Pin the private directory without following links below the selected home."""
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    directory = os.open(home, flags)
    try:
        for part in now_playing_directory(home).relative_to(home).parts:
            if create:
                try:
                    os.mkdir(part, mode=0o700, dir_fd=directory)
                except FileExistsError:
                    pass
            child = os.open(part, flags, dir_fd=directory)
            os.close(directory)
            directory = child
        info = os.fstat(directory)
        if info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise PermissionError('FleetBridge Sources must be a private user-owned directory')
        yield directory
    finally:
        os.close(directory)


def read_music_settings(directory):
    value = private_source_json('music-settings.json', 4096, directory)
    if value and type(value.get('enabled')) is bool and type(value.get('allowControls')) is bool:
        shared = value.get('shareMusic', True) is True and value['enabled']
        return {'enabled': value['enabled'], 'shareMusic': shared, 'allowControls': shared and value['allowControls']}
    return {'enabled': False, 'shareMusic': False, 'allowControls': False}


def read_current_music(directory, now, allow_controls, local_sources=False):
    value = private_source_json('music-local.json', MAX_SHARED_SOURCES_BYTES, directory) if local_sources else None
    if value is None:
        value = private_source_json('music.json', MAX_SHARED_SOURCES_BYTES, directory)
    if not source_version_one(value) or (generated_at := shared_source_date(value.get('generatedAt'))) is None:
        return None
    music = shared_music(value.get('music'), generated_at, now, allow_controls)
    result = {'version': 1, 'generatedAt': value['generatedAt']}
    if music is not None:
        result['music'] = music
    if value.get('musicStartup') in NOW_PLAYING_STARTUPS:
        result['musicStartup'] = value['musicStartup']
    return result


def read_managed_calendar(directory, now, local_sources):
    settings = private_source_json('calendar-settings.json', 128 * 1024, directory)
    if not settings or settings.get('enabled') is not True:
        return None
    if not local_sources and settings.get('shareCalendar') is not True:
        return None
    if local_sources:
        publication = private_source_json('calendar-local.json', 8 * 1024 * 1024, directory)
        selected, calendar_limit, event_limit = None, 512, 8192
    else:
        publication = private_source_json('calendar.json', MAX_SHARED_SOURCES_BYTES, directory)
        identifiers = settings.get('calendarIDs')
        selected = {item for item in identifiers[:128] if shared_source_text(item)} if isinstance(identifiers, list) else set()
        calendar_limit, event_limit = 128, 256
    if source_version_one(publication) and shared_source_date(publication.get('generatedAt')) is not None:
        calendar = shared_calendar(publication.get('calendar'), now, selected, calendar_limit, event_limit)
        if calendar is not None:
            result = {'generatedAt': publication['generatedAt'], 'calendar': calendar}
            if publication.get('calendarStartup') in NOW_PLAYING_STARTUPS:
                result['calendarStartup'] = publication['calendarStartup']
            if selected is not None and calendar['available']:
                if not calendar['calendars']:
                    calendar['status'] = 'No calendars selected for sharing'
                else:
                    calendar['status'] = 'Upcoming · next 7 days' if calendar['events'] else 'No events in the next 7 days'
            return result
    updated = stamp(now)
    return {'generatedAt': updated, 'calendar': {'available': False, 'updatedAt': updated,
             'status': 'Calendar helper is not reporting', 'calendars': [], 'events': []}}


def read_shared_sources(home, now, local_sources=False):
    """Combine independently owned sources without granting remote access to local-only readings."""
    legacy = private_source_json(home / 'Library/Application Support/Wokintosh/shared-sources.json',
                                 MAX_SHARED_SOURCES_BYTES)
    legacy_date = shared_source_date(legacy.get('generatedAt')) if source_version_one(legacy) else None
    music = calendar = None
    if legacy_date is not None:
        published_music = shared_music(legacy.get('music'), legacy_date, now)
        if published_music is not None:
            music = {'generatedAt': legacy['generatedAt'], 'music': published_music}
            if local_sources:
                music['musicSharing'] = 'readOnly'
        published_calendar = shared_calendar(legacy.get('calendar'), now)
        if published_calendar is not None:
            calendar = {'generatedAt': legacy['generatedAt'], 'calendar': published_calendar}

    directory = now_playing_directory(home)
    managed_music = os.path.lexists(directory / 'music-settings.json')
    managed_calendar = os.path.lexists(directory / 'calendar-settings.json')
    if managed_music:
        music = None
    if managed_calendar:
        calendar = None
    if managed_music or managed_calendar:
        try:
            with open_music_sources(home) as descriptor:
                if managed_music:
                    settings = read_music_settings(descriptor)
                    if settings['enabled'] and (local_sources or settings['shareMusic']):
                        music = read_current_music(descriptor, now, local_sources or settings['allowControls'], local_sources)
                        if not music or 'music' not in music:
                            updated = stamp(now)
                            music = {'generatedAt': updated, 'music': {
                                'available': False, 'updatedAt': updated, 'status': 'Now Playing helper is not reporting',
                                'title': '', 'artist': '', 'album': '', 'isPlaying': False, 'position': 0, 'duration': 0,
                            }}
                        if local_sources:
                            music['musicSharing'] = ('controls' if settings['allowControls'] else
                                                     'readOnly' if settings['shareMusic'] else 'off')
                if managed_calendar:
                    calendar = read_managed_calendar(descriptor, now, local_sources)
        except OSError:
            pass

    if music is not None and calendar is not None:
        result = {**calendar, **music, 'version': 1}
        if calendar['generatedAt'] != music['generatedAt']:
            result['calendarGeneratedAt'] = calendar['generatedAt']
        return result
    if publication := music or calendar:
        return {**publication, 'version': 1}
    if legacy_date is not None and not (managed_music or managed_calendar):
        return {'version': 1, 'generatedAt': legacy['generatedAt']}
    return None


def remove_source_file(directory, name):
    try:
        os.unlink(name, dir_fd=directory)
    except FileNotFoundError:
        pass


def now_playing_control(home, action, target, local_sources=False):
    if action not in NOW_PLAYING_ACTIONS or not now_playing_uuid(target):
        return {'status': 'denied'}
    try:
        with open_music_sources(home) as directory:
            def control_allowed():
                settings = read_music_settings(directory)
                return settings['enabled'] if local_sources else settings['allowControls']
            if not control_allowed():
                return {'status': 'denied'}
            snapshot = read_current_music(directory, datetime.now(timezone.utc), allow_controls=True, local_sources=local_sources)
            if not snapshot or snapshot.get('music', {}).get('controlID') != target:
                return {'status': 'unavailable'}
            identity = str(uuid.uuid4())
            request, response = identity + '.request', identity + '.response'
            deadline = time.monotonic() + NOW_PLAYING_CONTROL_TIMEOUT
            try:
                provider_atomic_json(directory, request, {
                    'version': 1, 'id': identity, 'target': target, 'action': action, 'includeObservation': True,
                    'expiresAt': time.time() + NOW_PLAYING_CONTROL_TIMEOUT,
                    **({'local': True} if local_sources else {}),
                })
                while (remaining := deadline - time.monotonic()) > 0:
                    if not control_allowed():
                        return {'status': 'denied'}
                    value = private_source_json(response, 16 * 1024, directory)
                    if source_version_one(value) and value.get('id') == identity and value.get('status') in NOW_PLAYING_RESPONSES:
                        result = {'status': value['status']}
                        if value['status'] != 'ok' or not control_allowed():
                            return result if value['status'] != 'ok' else {'status': 'denied'}
                        reading = value.get('music')
                        if isinstance(reading, dict) and (observed_at := shared_source_date(reading.get('updatedAt'))):
                            observed = shared_music(reading, observed_at, datetime.now(timezone.utc), allow_controls=True)
                            if observed:
                                observed.pop('artworkBase64', None)
                                # Older hubs decode an all-string reply with a 4096-byte bound.
                                result['music'] = json.dumps(observed, separators=(',', ':'), ensure_ascii=False)
                                if len(json.dumps(result, ensure_ascii=False).encode('utf-8')) + 1 > 4096:
                                    result.pop('music')
                        return result
                    time.sleep(min(0.05, remaining))
            finally:
                remove_source_file(directory, request)
                remove_source_file(directory, response)
    except FileNotFoundError:
        return {'status': 'denied'}
    except OSError:
        return {'status': 'unavailable'}
    return {'status': 'unavailable'}


def mpris_bus_address():
    address = os.environ.get('DBUS_SESSION_BUS_ADDRESS')
    if address:
        # An address GUID, when supplied, pins the authenticated peer.
        endpoint = address.partition(';')[0]
        if re.fullmatch(r'unix:(?:path|abstract)=[^,;\s]+(?:,guid=[a-fA-F0-9]{32})?', endpoint):
            return endpoint
        return None
    runtime = Path(os.environ.get('XDG_RUNTIME_DIR') or f'/run/user/{os.getuid()}')
    return 'unix:path=' + quote(str(runtime / 'bus'), safe='/') if runtime.is_absolute() else None


def mpris_call(address, deadline, *arguments):
    return bounded_process_output(
        ['busctl', '--user', '--address=' + address, '--json=short', '--timeout=500ms',
         '--auto-start=no', '--allow-interactive-authorization=no', 'call', *arguments],
        min(deadline, time.monotonic() + 0.6),
    )


def mpris_reply(address, deadline, signature, *arguments):
    raw = mpris_call(address, deadline, *arguments)
    try:
        value = json.loads(raw) if raw else None
        if isinstance(value, dict) and value.get('type') == signature:
            data = value.get('data')
            if isinstance(data, list) and len(data) == 1:
                return data[0]
    except (ValueError, RecursionError):
        pass
    return None


def mpris_signal(properties, name, signature):
    entry = properties.get(name)
    if isinstance(entry, dict) and entry.get('type') == signature:
        return entry.get('data')
    return None


def mpris_daemon_id(address, deadline):
    value = mpris_reply(address, deadline, 's', DBUS_NAME, DBUS_PATH, DBUS_NAME, 'GetId')
    return value if isinstance(value, str) and re.fullmatch(r'[a-f0-9]{32}', value) else None


def mpris_owner(address, deadline, name):
    owner = mpris_reply(address, deadline, 's', DBUS_NAME, DBUS_PATH, DBUS_NAME, 'GetNameOwner', 's', name)
    return owner if isinstance(owner, str) and re.fullmatch(r':[A-Za-z0-9_.-]{1,254}', owner) else None


def mpris_players(deadline):
    address = mpris_bus_address()
    if address is None:
        return None, []
    daemon_id = mpris_daemon_id(address, deadline)
    if daemon_id is None:
        return None, []
    names = mpris_reply(address, deadline, 'as', DBUS_NAME, DBUS_PATH, DBUS_NAME, 'ListNames')
    if not isinstance(names, list):
        return None, []
    players = []
    candidates = sorted({name for name in names if isinstance(name, str) and len(name) <= 255
                         and name.startswith(MPRIS_PREFIX)
                         and re.fullmatch(r'[A-Za-z0-9_.-]+', name)})
    if len(candidates) > 16:
        return None, []
    for name in candidates:
        if time.monotonic() >= deadline:
            return None, []  # A partial view cannot establish the preferred player.
        if (owner := mpris_owner(address, deadline, name)) is None:
            continue
        props = mpris_reply(address, deadline, 'a{sv}', owner, MPRIS_PATH,
                            DBUS_NAME + '.Properties', 'GetAll', 's', MPRIS_PLAYER)
        if isinstance(props, dict):
            playback = mpris_signal(props, 'PlaybackStatus', 's')
            metadata = mpris_signal(props, 'Metadata', 'a{sv}')
            if playback in ('Playing', 'Paused', 'Stopped') and isinstance(metadata, dict):
                title = mpris_signal(metadata, 'xesam:title', 's')
                if mpris_text(title):
                    players.append(((address, daemon_id, name, owner), props, playback, metadata))
    if players and mpris_daemon_id(address, deadline) != daemon_id:
        return None, []
    return (address, players) if time.monotonic() < deadline else (None, [])


def mpris_text(value):
    return provider_text(re.sub(r'[\x00-\x1f\x7f-\x9f]', ' ', value), 512) if isinstance(value, str) else ''


def mpris_media_position(properties, name):
    value = mpris_signal(properties, name, 'x')
    return min(604800 * 1_000_000, max(0, value)) / 1_000_000 if type(value) is int else 0


def mpris_music(properties, playback, metadata, updated):
    duration = mpris_media_position(metadata, 'mpris:length')
    artists = mpris_signal(metadata, 'xesam:artist', 'as')
    return {
        'available': True, 'updatedAt': updated, 'status': playback, 'isPlaying': playback == 'Playing',
        'title': mpris_text(mpris_signal(metadata, 'xesam:title', 's')),
        'artist': mpris_text(', '.join(mpris_text(artist) for artist in artists[:16])) if isinstance(artists, list) else '',
        'album': mpris_text(mpris_signal(metadata, 'xesam:album', 's')),
        'position': min(duration, mpris_media_position(properties, 'Position')), 'duration': duration,
    }


def music_requests(directory):
    identities = []
    with os.scandir(directory) as entries:
        for index, entry in enumerate(entries):
            if index >= 256:
                break
            identity, separator, suffix = entry.name.partition('.')
            if not separator or not now_playing_uuid(identity):
                continue
            if suffix == 'request' and len(identities) < 4:
                identities.append(identity)
            elif suffix in ('processing', 'response'):
                try:
                    if entry.stat(follow_symlinks=False).st_mtime < time.time() - 120:
                        remove_source_file(directory, entry.name)
                except FileNotFoundError:
                    pass
    return identities


class LinuxNowPlayingSource:
    def __init__(self, home, startup='atLogin'):
        self.home = home
        self.startup = startup
        self.player = None
        self.track = None
        self.target = None
        self.next_sample = 0
        self.last_settings = None

    def poll(self):
        with open_music_sources(self.home) as directory:
            settings = read_music_settings(directory)
            if not settings['enabled']:
                self.player = self.track = self.target = None
                remove_source_file(directory, 'music.json')
                return False
            requests = music_requests(directory)
            sample_start = time.monotonic()
            if not requests and sample_start < self.next_sample and settings == self.last_settings:
                return True
            sample = self.sample(directory, settings, sample_start)
            if sample is None:
                return False
            _, capabilities = sample
            for identity in requests:
                self.handle_request(directory, identity, capabilities)
            return True

    def sample(self, directory, settings, sample_start, player=None):
        self.next_sample = sample_start + 2
        self.last_settings = settings
        address, players = mpris_players(sample_start + 1.5)
        if player is not None:
            players = [candidate for candidate in players if candidate[0] == player]
            if not players:
                self.next_sample = 0
                return None
        updated = stamp(datetime.now(timezone.utc))
        status = 'No MPRIS player is available' if address else 'MPRIS session bus is unavailable'
        music = {
            'available': False, 'updatedAt': updated, 'status': status,
            'title': '', 'artist': '', 'album': '', 'isPlaying': False, 'position': 0, 'duration': 0,
        }
        capabilities = {}
        selected = track = None
        if players:
            selected, capabilities, playback, metadata = min(players, key=lambda candidate: (
                ('Playing', 'Paused', 'Stopped').index(candidate[2]), candidate[0] != self.player, candidate[0][2]))
            music = mpris_music(capabilities, playback, metadata, updated)
            track_id = mpris_text(mpris_signal(metadata, 'mpris:trackid', 'o'))
            track = (track_id, music['title'], music['artist'], music['album'], music['duration'])
        # Recheck consent after D-Bus observation and before publication.
        settings = read_music_settings(directory)
        if not settings['enabled']:
            self.player = self.track = self.target = None
            remove_source_file(directory, 'music.json')
            return None
        if settings['allowControls'] and mpris_signal(capabilities, 'CanControl', 'b') is True:
            if self.target is None or (self.player, self.track) != (selected, track):
                self.target = str(uuid.uuid4())
            music['controlID'] = self.target
        else:
            self.target = None
        self.player, self.track = selected, track
        provider_atomic_json(directory, 'music.json', {
            'version': 1, 'generatedAt': updated, 'music': music, 'musicStartup': self.startup,
        })
        return music, capabilities

    def handle_request(self, directory, identity, capabilities):
        processing = identity + '.processing'
        try:
            os.rename(identity + '.request', processing, src_dir_fd=directory, dst_dir_fd=directory)
        except FileNotFoundError:
            return
        try:
            request = private_source_json(processing, 4096, directory)
            status = self.perform_control(directory, identity, request, capabilities)
        finally:
            remove_source_file(directory, processing)
        response = {'version': 1, 'id': identity, 'status': status}
        if status == 'ok' and request['action'] in ('play', 'pause'):
            settings = read_music_settings(directory)
            if settings['enabled'] and settings['allowControls']:
                sample = self.sample(directory, settings, time.monotonic(), player=self.player)
                if sample and request.get('includeObservation') is True:
                    music, _ = sample
                    if music.get('controlID') and music['isPlaying'] == (request['action'] == 'play'):
                        response['music'] = music
        provider_atomic_json(directory, identity + '.response', response)

    def perform_control(self, directory, identity, request, capabilities):
        if not source_version_one(request) or request.get('id') != identity:
            return 'denied'
        action, target, expires = request.get('action'), request.get('target'), request.get('expiresAt')
        if (not isinstance(action, str) or action not in NOW_PLAYING_ACTIONS or not now_playing_uuid(target) or
                type(expires) not in (int, float) or not time.time() < expires <= time.time() + 30 or
                not read_music_settings(directory)['allowControls']):
            return 'denied'
        if self.player is None or self.target is None:
            return 'unavailable'
        if target != self.target:
            return 'denied'
        method, capability = NOW_PLAYING_ACTIONS[action]
        if mpris_signal(capabilities, capability, 'b') is not True:
            return 'unavailable'
        address, daemon_id, name, owner = self.player
        deadline = time.monotonic() + min(1, max(0, expires - time.time()))
        if (mpris_owner(address, deadline, name) != owner or
                mpris_daemon_id(address, deadline) != daemon_id or
                not read_music_settings(directory)['allowControls']):
            return 'unavailable'
        if action in ('next', 'previous'):
            # A second queued skip needs a new observation of the track.
            self.target = None
            self.next_sample = 0
        reply = mpris_call(address, deadline, owner, MPRIS_PATH, MPRIS_PLAYER, method)
        return 'ok' if reply is not None else 'error'


@contextmanager
def music_source_lock(directory, name):
    fd = os.open(name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600, dir_fd=directory)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077:
            raise PermissionError('Unsafe Now Playing lock')
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def systemd_now_playing_unit(home):
    def escape(value):
        value = value.replace('\\', '\\\\').replace('"', '\\"').replace('%', '%%').replace('$', '$$')
        return '"' + value.replace('\n', '\\n').replace('\r', '\\r') + '"'

    interpreter, collector, user_home = map(escape, (sys.executable, str(Path(__file__).resolve()), str(home)))
    return (
        '[Unit]\nDescription=FleetBridge Now Playing\n\n'
        f'[Service]\nType=simple\nExecStart={interpreter} {collector} --home {user_home} now-playing-source run --at-login\n'
        'Restart=on-failure\nRestartSec=2\nUMask=0077\n\n'
        '[Install]\nWantedBy=default.target\n'
    )


def systemctl_now_playing(*arguments):
    try:
        return subprocess.run(['systemctl', '--user', *arguments], timeout=10,
                              stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def manage_now_playing(home, operation, allow_controls=False, at_login=False):
    if platform.system() != 'Linux':
        raise ValueError('Manage this host’s Now Playing sharing with FleetBridge on macOS')
    if operation == 'status':
        try:
            with open_music_sources(home) as directory:
                state = read_music_settings(directory)
        except FileNotFoundError:
            state = {'enabled': False, 'allowControls': False}
        return dict(state, startup='atLogin' if systemctl_now_playing('is-enabled', NOW_PLAYING_UNIT) else 'manual',
                    active=systemctl_now_playing('is-active', NOW_PLAYING_UNIT))
    if operation == 'run':
        with open_music_sources(home) as directory:
            with music_source_lock(directory, '.music-worker.lock'):
                source = LinuxNowPlayingSource(home, 'atLogin' if at_login else 'manual')
                while source.poll():
                    time.sleep(0.2)
        return None
    with open_music_sources(home, create=operation in ('enable', 'disable')) as directory:
        with music_source_lock(directory, '.music-management.lock'):
            previous = read_music_settings(directory)
            unit = home / '.config/systemd/user' / NOW_PLAYING_UNIT
            if operation == 'disable':
                state = {'enabled': False, 'allowControls': False}
                provider_atomic_json(directory, 'music-settings.json', state)
                remove_source_file(directory, 'music.json')
                if os.path.lexists(unit):
                    stopped = systemctl_now_playing('disable', '--now', NOW_PLAYING_UNIT)
                else:
                    stopped = (not systemctl_now_playing('is-active', NOW_PLAYING_UNIT) or
                               systemctl_now_playing('stop', NOW_PLAYING_UNIT))
                if not stopped:
                    raise ValueError('Sharing is disabled, but systemd could not stop the user service')
                return dict(state, startup='manual')
            elif operation == 'restart':
                state = previous
                if not state['enabled']:
                    raise ValueError('Enable Now Playing sharing before restarting the user service')
                if not systemctl_now_playing('restart', NOW_PLAYING_UNIT):
                    raise ValueError('Could not restart the Now Playing systemd user service')
                return dict(state, startup='atLogin' if systemctl_now_playing('is-enabled', NOW_PLAYING_UNIT) else 'manual')
            else:
                if not shutil.which('busctl'):
                    raise ValueError('Now Playing requires busctl from systemd')
                if not safe_home_path(unit, home):
                    raise ValueError('Unsafe systemd user unit path')
                unit.parent.mkdir(parents=True, exist_ok=True)
                content = systemd_now_playing_unit(home.absolute())
                fd, temporary = tempfile.mkstemp(prefix='.fleetbridge-', dir=unit.parent)
                try:
                    with os.fdopen(fd, 'w') as stream:
                        stream.write(content)
                    os.replace(temporary, unit)
                finally:
                    Path(temporary).unlink(missing_ok=True)
                if (not systemctl_now_playing('daemon-reload') or
                        not systemctl_now_playing('enable', NOW_PLAYING_UNIT)):
                    raise ValueError('Could not enable the Now Playing systemd user service')
                state = {'enabled': True, 'allowControls': allow_controls}
                provider_atomic_json(directory, 'music-settings.json', state)
                if not systemctl_now_playing('restart', NOW_PLAYING_UNIT):
                    provider_atomic_json(directory, 'music-settings.json', previous)
                    if not previous['enabled']:
                        remove_source_file(directory, 'music.json')
                        systemctl_now_playing('disable', '--now', NOW_PLAYING_UNIT)
                    raise ValueError('Could not start the Now Playing systemd user service')
    return dict(state, startup='atLogin')


def remote_now_playing(hub, host_id, action):
    if len(hub) > 255 or not re.fullmatch(
            r'(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?(?:[A-Za-z0-9_][A-Za-z0-9_.:-]*|\[[A-Fa-f0-9:]+\])', hub):
        raise ValueError('Use a trusted SSH hostname or configured alias for --hub')
    if (host_id is None) != (action is None):
        raise ValueError('--host-id and --action must be supplied together')
    if host_id is not None and (not host_id or len(host_id.encode('utf-8')) > 720 or
                                re.search(r'[\x00-\x1f\x7f-\x9f]', host_id)):
        raise ValueError('Invalid Now Playing host ID')
    arguments = ['now-playing']
    if action is not None:
        arguments.extend(('--host-id', host_id, '--action', action))
    login_script = (
        'fleetbridge=$(/usr/libexec/PlistBuddy -c \'Print ProgramArguments:0\' '
        '"$HOME/Library/LaunchAgents/dev.fleetbridge.service.plist") && '
        'case "$fleetbridge" in /*) ;; *) exit 126 ;; esac && '
        'exec "$fleetbridge" ' + shlex.join(arguments)
    )
    remote = shlex.join(['/bin/sh', '-c', login_script])
    try:
        result = subprocess.run(['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=5', '--', hub, remote],
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        if result.stderr:
            print(result.stderr.decode('utf-8', errors='replace').rstrip(), file=sys.stderr)
        if len(result.stdout) <= MAX_SHARED_SOURCES_BYTES:
            try:
                return result.returncode, json.loads(result.stdout)
            except (ValueError, RecursionError):
                pass
        return result.returncode or 1, {'status': 'unavailable'}
    except (OSError, subprocess.SubprocessError):
        return 1, {'status': 'unavailable'}


def collector_revision(content):
    # The SSH installer pins a compatible interpreter without changing the code.
    return hashlib.sha256(content.split(b'\n', 1)[-1]).hexdigest()


def read_managed_observer(home):
    if platform.system() != 'Darwin':
        return None
    path = home / 'Library/Application Support/Wokintosh/bin/Wokintosh-status-observer.py'
    for parent in path.relative_to(home).parents:
        if (home / parent).is_symlink():
            raise ValueError('The managed observer folder must not be a symbolic link')
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    except OSError as error:
        raise ValueError('The managed observer could not be read safely') from error
    with os.fdopen(descriptor, 'rb') as stream:
        info = os.fstat(stream.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or
                info.st_mode & 0o022 or not info.st_mode & stat.S_IWUSR or
                not os.access(path, os.W_OK) or info.st_size > MAX_COLLECTOR_BYTES):
            raise ValueError('The managed observer must be a private writable user-owned regular file')
        content = stream.read(MAX_COLLECTOR_BYTES + 1)
    if (len(content) > MAX_COLLECTOR_BYTES or not content.startswith(b'#!') or
            not content.split(b'\n', 1)[-1].startswith(b'"""Wokintosh protocol-v1 collector.') or
            b"MARKER = 'wokintosh-observer'" not in content):
        raise ValueError('The existing observer is not a recognized Wokintosh collector')
    return path, info, content


def collector_metadata(home):
    content = Path(__file__).read_bytes()
    result = {'version': COLLECTOR_VERSION, 'revision': collector_revision(content)}
    try:
        existing = read_managed_observer(home)
        result['observerStatus'] = ('notInstalled' if existing is None else
                                    'current' if collector_revision(existing[2]) == result['revision'] else
                                    'updateAvailable')
    except (OSError, ValueError):
        result['observerStatus'] = 'unavailable'
    return result


def refresh_managed_observer(home):
    """Explicit install operation; never called by a hook or snapshot poll."""
    existing = read_managed_observer(home)
    if existing is None:
        return {'status': 'notInstalled'}
    path, info, previous = existing
    content = Path(__file__).read_bytes()
    if collector_revision(previous) == collector_revision(content):
        return {'status': 'current'}
    backup = path.with_name(path.name + '.wokintosh-backup-' + str(uuid.uuid4()))
    # Back up before replacement; refuse a concurrent change to the destination.
    descriptor = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, 'wb') as stream:
        stream.write(previous)
    descriptor, temporary = tempfile.mkstemp(prefix='.wokintosh-observer-', dir=path.parent)
    try:
        with os.fdopen(descriptor, 'wb') as stream:
            stream.write(content)
            os.fchmod(stream.fileno(), 0o700)
        current = os.lstat(path)
        if (current.st_dev, current.st_ino, current.st_mtime_ns, current.st_size) != (info.st_dev, info.st_ino, info.st_mtime_ns, info.st_size):
            raise ValueError('The managed observer changed during its update; backup retained')
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return {'status': 'updated', 'backupPath': str(backup)}


def merge_helper_background(sessions, now):
    """Hidden helper rows still contribute to their parent's effective lifecycle."""
    children = {}
    for key, child in sessions.items():
        # Guardian transcripts are internal approval reviews, not delegated project work.
        # Their metadata-only records often have no task lifecycle to complete.
        if child['provider'] == 'codex' and child.get('_codexInternalReview') is True:
            continue
        parent = (child['provider'], child.get('parentId'))
        if parent in sessions and parent != key:
            children.setdefault(parent, []).append(key)
    done = set()
    def visit(key, trail):
        if key in done or key in trail or len(trail) >= 16:
            return
        parent = sessions[key]
        background = normalized_background(parent.get('background')) or dict(version=1, foregroundState=parent['state'], foregroundUpdatedAt=parent['updatedAt'], tasks=[])
        for child_key in children.get(key, []):
            visit(child_key, trail | {key})
            child = sessions[child_key]
            child_id = child['id'].removeprefix(parent['id'] + ':')
            if child['provider'] == 'claude':
                child_id = child_id.removeprefix('agent-')
            status = {'working':'running','needsAttention':'needsAttention','blocked':'needsAttention',
                      'finished':'completed','idle':'completed','unknown':'unknown'}[child['state']]
            if child['provider'] in ADDITIONAL_PROVIDERS and child['state'] == 'idle':
                status = 'unknown'
            if child.get('background') and child['state'] == 'idle' and any(task['status'] == 'running' for task in child['background']['tasks']):
                status = 'running'
            observed = max([child['updatedAt']] + [item['observedAt'] for item in (child.get('background') or {}).get('tasks', []) if item['status'] == 'running'], key=lambda value:parse_time(value, now))
            inventory_at = parse_time(background.get('inventoryAt'), None)
            existing = next((task for task in background['tasks'] if task['id'] == child_id), None)
            at = parse_time(child['updatedAt'], now)
            # A complete parent inventory supersedes older helper observations. Do
            # not resurrect an absent task from an old transcript or hook summary.
            if (child['provider'] == 'claude' and status in BACKGROUND_ACTIVE and inventory_at and parse_time(observed, now) < inventory_at and
                    (existing is None or existing['status'] not in BACKGROUND_ACTIVE)):
                status, at = 'ended', inventory_at
            observe_background_task(background, child_id, 'subagent', status, at, child['title'])
            task = next((task for task in background['tasks'] if task['id'] == child_id), None)
            if task:
                task['startedAt'] = child.get('_startedAt', task['startedAt'])
                observations = [task['observedAt']] + [item['observedAt'] for item in (child.get('background') or {}).get('tasks', []) if item['status'] == 'running']
                task['observedAt'] = max(observations, key=lambda value:parse_time(value, now))
        if background['tasks']:
            parent['background'] = background
            finalize(parent, now)
        done.add(key)
    for key in children:
        visit(key, set())


def recent_transcripts(directory, cutoff):
    def files():
        for path in directory.rglob('*.jsonl'):
            try:
                info = path.stat()
            except FileNotFoundError:
                continue
            if stat.S_ISREG(info.st_mode) and info.st_mtime >= cutoff:
                yield path, info
    return heapq.nlargest(256, files(), key=lambda entry: entry[1].st_mtime_ns)


def make_snapshot(home, state_dir, now, host_name=None, diagnostics=False, rex_lookup=None, local_sources=False):
    state_dir.mkdir(parents=True, exist_ok=True)
    if rex_lookup is not None and rex_lookup[0] == 'pi':
        if not rex_osc_enabled(state_dir, home):
            return None
        match = rex_osc_observations(home, {}, {}, now, only_pi=True).get(rex_lookup)
        return match[-1] if match else None
    title_index = {}
    for item in records(home / '.codex/session_index.jsonl'):
        if isinstance(item.get('id'), str):
            title_index[item['id']] = clean(item.get('thread_name') or item.get('title'), 90)
    sessions = {}
    for session in discover_antigravity(home, now):
        key = (session['provider'], session['id'])
        if key not in sessions or session['updatedAt'] > sessions[key]['updatedAt']:
            sessions[key] = dict(session, _statusSource='providerDiscovery')
    transcript_identities = set()
    transcript_paths = {}
    known_rollouts = {}
    bridge_links = {}
    ended_bridge_sessions = set()
    observe_rex = rex_osc_enabled(state_dir, home)
    rex_bindings = {}
    errors = []
    cached = load_parse_cache(state_dir / 'parse-cache.json')
    next_cache = {}
    liveness_budget = 1.0
    cutoff = (now - timedelta(days=7)).timestamp()
    for provider, directory, parser in (
        ('codex', home / '.codex/sessions', lambda p, previous: read_codex(p, now, previous_background=previous)),
        ('claude', home / '.claude/projects', lambda p, previous: read_claude(p, now, previous))):
        if not directory.is_dir():
            continue
        try:
            paths = recent_transcripts(directory, cutoff)
        except OSError:
            errors.append(f'{provider}: session directory unavailable')
            continue
        for path, info in paths:
            try:
                key_hash = hashlib.sha256((provider + '\0' + str(path)).encode()).hexdigest()
                fingerprint = [info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_ino, 'title-overlay-v1']
                if provider == 'codex':
                    # Reparse old helper metadata while retaining cached background evidence.
                    fingerprint.append('helper-purpose-v1')
                else:
                    fingerprint.append('claude-helper-finished-v1')
                    metadata = claude_helper_metadata(path)
                    if metadata:
                        info_meta = metadata[1]
                        fingerprint.extend([info_meta.st_ino, info_meta.st_mtime_ns, info_meta.st_ctime_ns, info_meta.st_size])
                entry = cached.get(key_hash)
                previous_session = valid_session(entry.get('session'), provider) if isinstance(entry, dict) else None
                previous = (previous_session or {}).get('background')
                if isinstance(entry, dict) and 'session' in entry and entry.get('fingerprint') == fingerprint:
                    session = previous_session
                    # A cached null is a deliberate negative parse result.
                    if session is None and entry.get('session') is not None:
                        session = parser(path, previous)
                else:
                    session = parser(path, previous)
                # Fresh parses must satisfy the same protocol contract as cache hits.
                session = valid_session(session, provider)
                next_cache[key_hash] = {'fingerprint': fingerprint, 'session': session}
                session = finalize(dict(session), now) if session else None
                if session:
                    key = (provider, session['id'])
                    transcript_paths[key] = path
                    transcript_identities.add(key)
                    if provider == 'codex':
                        session['title'] = title_index.get(session['id']) or session['title']
                        known_rollouts[str(path)] = None if session.get('isHelper') else session['id']
                    if key not in sessions or session['updatedAt'] > sessions[key]['updatedAt']:
                        sessions[key] = dict(session, _statusSource='providerTranscript')
            except (OSError, ValueError, TypeError, KeyError):
                continue
    for entry in hook_summaries(state_dir):
        try:
            entry = valid_session(entry)
            if entry is None or entry.get('_opencodeDeleted'):
                continue
            provider, identity = entry['provider'], entry['id']
            entry['_statusSource'] = 'providerHook'
            key = (provider, identity)
            binding = entry.get('_rexBinding') if observe_rex else None
            if binding:
                association = (provider, binding['block'], binding['pid'], binding['start'], binding['domain'])
                rex_bindings.setdefault(association, {})[identity] = parse_time(binding['boundAt'], now)
            if provider == 'claude':
                bridge_links[key] = entry.get('_bridgeSessionID')
                lifecycle = [event for event in entry.get('_hookEvents', [])
                             if event.get('hook_event_name') in ('SessionStart', 'SessionEnd', 'UserPromptSubmit',
                                 'PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'PermissionRequest',
                                 'Stop', 'StopFailure', 'Interrupt')]
                if lifecycle and lifecycle[-1].get('hook_event_name') == 'SessionEnd':
                    ended_bridge_sessions.add(identity)
            if key in sessions:
                combined = merge_background(sessions[key].get('background'), entry.get('background'))
                if combined:
                    current = sessions[key]
                    if not current.get('background') and parse_time(current['updatedAt'], now) > parse_time(combined['foregroundUpdatedAt'], now):
                        combined.update(foregroundState=current['state'], foregroundUpdatedAt=current['updatedAt'])
                    current['background'] = combined
            if key not in sessions:
                sessions[key] = finalize(entry, now)
            elif provider in ADDITIONAL_PROVIDERS:
                # A transcript mtime identifies existence, never lifecycle or project metadata.
                sessions[key] = finalize(entry, now)
            elif (provider == 'claude' and entry.get('_hookStateVersion', 0) >= HOOK_STATE_VERSION and
                  entry['state'] in ('working', 'needsAttention', 'finished') and
                  parse_time(entry['updatedAt'], now) >= parse_time(sessions[key]['updatedAt'], now)):
                # Versioned summaries retain true lifecycle evidence after its observation
                # leaves bounded history. A newer transcript still supersedes old hooks.
                current = sessions[key]
                background = merge_background(current.get('background'), entry.get('background'))
                current.update({field: entry[field] for field in ('state', 'activity', 'updatedAt', '_statusSource')})
                if background:
                    if not entry.get('background') and parse_time(entry['updatedAt'], now) > parse_time(background['foregroundUpdatedAt'], now):
                        background.update(foregroundState=entry['state'], foregroundUpdatedAt=entry['updatedAt'])
                    current['background'] = background
                calls, unknown = pending_input_state(entry)
                set_pending_input(current, calls, unknown)
                sessions[key] = finalize(current, now)
            elif entry.get('_hookEvents'):
                # Replay bounded, body-free observations onto transcript state. A later unrelated
                # hook must not erase evidence of a matching input completion between polls.
                current = sessions[key]
                calls, unknown = pending_input_state(current)
                boundary = min(list(calls.values()) + ([unknown] if unknown else []) or [current['updatedAt']])
                for event in entry['_hookEvents']:
                    observed = parse_time(event['_observedAt'], now)
                    if observed >= parse_time(boundary, now):
                        previous_time = current['updatedAt']
                        provenance_fields = ('state', 'activity', 'updatedAt')
                        prior = tuple(current[field] for field in provenance_fields)
                        current = apply_hook_state(current, event, observed)
                        if tuple(current[field] for field in provenance_fields) != prior:
                            current['_statusSource'] = 'providerHook'
                        if parse_time(previous_time, now) > observed:
                            current['updatedAt'] = previous_time
                sessions[key] = finalize(current, now)
            elif parse_time(entry['updatedAt'], now) >= parse_time(sessions[key]['updatedAt'], now):
                # Legacy hook summaries cannot prove that a transcript input wait was answered.
                calls, unknown = pending_input_state(sessions[key])
                if not calls and not unknown:
                    sessions[key].update({field: entry[field] for field in ('state', 'activity', 'updatedAt', '_statusSource')})
                    finalize(sessions[key], now)
        except (OSError, ValueError, KeyError, TypeError):
            continue
    continued_claude = {}
    for key, path in transcript_paths.items():
        source = sessions[key]
        handoff = source.get('_continuedIn')
        if key[0] != 'claude' or not handoff:
            continue
        target_key = ('claude', handoff['id'])
        target_path = transcript_paths.get(target_key)
        if target_path != path.with_name(handoff['id'] + '.jsonl'):
            continue
        later_handoff = sessions[target_key].get('_continuedIn')
        if not later_handoff or parse_time(later_handoff['at'], now) > parse_time(handoff['at'], now):
            continued_claude[key[1]] = handoff['at']
    if rex_lookup is not None:
        # The private on-demand lookup never publishes pane metadata or records
        # observations. Reuse the same complete inventory and provider proof.
        if (not observe_rex or rex_lookup not in sessions or
                (rex_lookup[0] == 'claude' and rex_lookup[1] in continued_claude)):
            return None
        match = rex_osc_observations(home, sessions, rex_bindings, now, known_rollouts).get(rex_lookup)
        return match[-1] if match else None
    for key, path in transcript_paths.items():
        before_liveness = time.monotonic()
        refresh_background_liveness(sessions[key], path, now, before_liveness + max(0, liveness_budget))
        liveness_budget -= time.monotonic() - before_liveness
        finalize(sessions[key], now)
    for entry in next_cache.values():
        parsed = entry.get('session')
        current = sessions.get((parsed['provider'], parsed['id'])) if parsed else None
        if current and current.get('background'):
            parsed['background'] = copy.deepcopy(current['background'])
    save_parse_cache(state_dir / 'parse-cache.json', next_cache, cached)
    merge_helper_background(sessions, now)
    for key, path in transcript_paths.items():
        if key[0] == 'claude':
            finish_uncertain_claude_helpers(sessions[key], path, now)
            finalize(sessions[key], now)
    goal_identities = merge_goal_markers(sessions, state_dir, home, transcript_identities)
    if goal_identities is None:
        errors.append('Goal status unavailable')
    for identity in continued_claude:
        sessions.pop(('claude', identity))
    if observe_rex:
        reconcile_rex_osc(home, state_dir, sessions, rex_bindings, now, known_rollouts)
    additional_links = additional_provider_links(state_dir)
    missing_bridges = {identity for (provider, identity), session in sessions.items()
                       if provider == 'claude' and not session.get('isHelper') and not session.get('parentId') and
                       not bridge_links.get((provider, identity)) and identity not in ended_bridge_sessions}
    live_bridges = live_claude_bridge_links(home, missing_bridges)
    for key, session in sessions.items():
        finalize(session, now)
        session['goalBlocked'] = key in goal_identities if goal_identities is not None else (True if session.get('goalBlocked') is True else None)
        if session['goalBlocked'] and session['state'] == 'blocked':
            session['_statusSource'] = 'goalMarker'
        if session['provider'] == 'claude':
            bridge = bridge_links.get(key) or live_bridges.get(session['id'])
            if bridge:
                session['_bridgeSessionID'] = bridge
        targets = session_open_urls(session)
        if session['provider'] in ADDITIONAL_PROVIDERS and not session.get('isHelper') and not session.get('parentId'):
            targets = additional_links.get(key)
        if targets:
            session['openURLs'] = targets
        else:
            session.pop('openURLs', None)
    recent = [{field: s[field] for field in SESSION_FIELDS if field in s and (field != 'goalBlocked' or s[field] is not None)}
              for s in sessions.values()
              if (goal_identities is not None and (s['provider'], s['id']) in goal_identities) or
                 s.get('goalBlocked') is True or s['state'] == 'blocked' or
                 (now-parse_time(s['updatedAt'], now)).total_seconds() < 7*86400]
    apply_antigravity_titles(home, recent)
    snapshot = {'schemaVersion': 1, 'host': {'id': host_identity(state_dir), 'name': clean(host_name or socket.gethostname().split('.')[0]), 'platform': 'macos' if platform.system() == 'Darwin' else platform.system().lower()},
                'generatedAt': stamp(now), 'sessions': recent, 'system': system_stats(home, state_dir), 'errors': errors,
                'collector': collector_metadata(home)}
    if continued_claude:
        snapshot['continuedClaudeSessions'] = continued_claude
    shared_sources = read_shared_sources(home, now, local_sources=local_sources)
    if shared_sources is not None:
        snapshot['sharedSources'] = shared_sources
    if diagnostics:
        snapshot['diagnostics'] = {'rexEnabled': observe_rex, 'sessions': [
            dict(provider=row['provider'], id=row['id'],
                 statusSource=sessions[(row['provider'], row['id'])].get('_statusSource', 'unknown'),
                 **sessions[(row['provider'], row['id'])].get('_rexDiagnostic', {}))
            for row in recent]}
    return snapshot


HOOK_LABELS = {
    'SessionStart': 'Started', 'UserPromptSubmit': 'Working', 'PreToolUse': 'Working',
    'PostToolUse': 'Working', 'PermissionRequest': 'Needs permission', 'Stop': 'Done',
    'SubagentStart': 'Helper started', 'SubagentStop': 'Helper done', 'Interrupt': 'Interrupted',
    'Notification': 'Needs input', 'SessionEnd': 'Session ended', 'StopFailure': 'Agent error',
    'PostToolUseFailure': 'Tool error'}


def hook_status_message(provider, name):
    label = 'Checking permission' if provider == 'codex' and name == 'PermissionRequest' else HOOK_LABELS.get(name, name)
    return 'Wokintosh · ' + label


def observer_handler(handler):
    return isinstance(handler, dict) and handler.get('type') == 'command' and MARKER in str(handler.get('command', ''))


def hook_install_config(provider, command, existing, installed_events=()):
    result = copy.deepcopy(existing)
    hooks = result.setdefault('hooks', {})
    if not isinstance(hooks, dict):
        raise ValueError('Existing hooks must be an object')
    if provider == 'codex':
        result.setdefault('description', 'Wokintosh status observer hooks')
    observer_command = command + ' # Wokintosh status observer; ' + MARKER
    for name, entries in hooks.items():
        if not isinstance(entries, list):
            continue  # Non-event metadata, including Codex hooks.state, is not an event array.
        for entry in entries:
            handlers = entry.get('hooks', [])
            retained = []
            for handler in handlers:
                if observer_handler(handler):
                    handler.update(command=observer_command,
                                   statusMessage=hook_status_message(provider, name))
                    if handler in retained:
                        continue  # Equivalent handlers in this group only; matchers remain independent.
                retained.append(handler)
            entry['hooks'] = retained
    names = ['SessionStart', 'UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PermissionRequest',
             'Stop', 'SubagentStart', 'SubagentStop']
    names += ['Notification', 'SessionEnd', 'StopFailure', 'PostToolUseFailure'] if provider == 'claude' else ['Interrupt']
    for name in names:
        if name in installed_events:
            continue  # Existing TOML observers already cover this event; retain migrated groups as they are.
        entries = hooks.setdefault(name, [])
        if not isinstance(entries, list):
            raise ValueError('Existing hook event must be an array: ' + name)
        if not any(observer_handler(h) for e in entries for h in e.get('hooks', [])):
            entries.append({'hooks': [{'type': 'command', 'command': observer_command,
                                      'statusMessage': hook_status_message(provider, name), 'timeout': 3}]})
    return result


def toml_statements(text):
    """Find complete TOML statements without interpreting or rewriting unrelated values.

    Quote/depth tracking prevents apparent headers or comments inside multiline strings
    and arrays from being treated as configuration. Python 3.10 needs no TOML dependency.
    """
    start = index = 0
    quote = None
    depth = 0
    code_end = 0
    while index < len(text):
        char = text[index]
        if quote:
            if quote[0] == '"' and char == '\\':
                index += 2
                code_end = index
                continue
            if text.startswith(quote, index):
                index += len(quote)
                code_end = index
                quote = None
                continue
            index += 1
            code_end = index
            continue
        if char in ('"', "'"):
            quote = char * 3 if text.startswith(char * 3, index) else char
            index += len(quote)
            code_end = index
            continue
        if char == '#':
            newline = text.find('\n', index)
            index = len(text) if newline == -1 else newline
            continue
        if char in '[{':
            depth += 1
        elif char in ']}':
            depth -= 1
            if depth < 0:
                raise ValueError('Malformed TOML configuration; settings were not changed')
        if char == '\n' and depth == 0:
            yield start, index + 1, code_end
            start = index + 1
            code_end = start
        elif not char.isspace():
            code_end = index + 1
        index += 1
    if quote or depth:
        raise ValueError('Incomplete TOML configuration; settings were not changed')
    if start < len(text):
        yield start, len(text), code_end


def toml_string(value):
    value = value.strip()
    if value.startswith("'''") and value.endswith("'''"):
        return value[3:-3].lstrip('\n')
    if value.startswith("'") and value.endswith("'"):
        return value[1:-1]
    if value.startswith('"') and not value.startswith('"""'):
        try:
            return json.loads(value)
        except ValueError:
            pass
    return None


def toml_key_path(value):
    path = []
    pattern = re.compile(r"""\s*("(?:[^"\\]|\\.)*"|'[^']*'|[A-Za-z_0-9-]+)\s*(\.|$)""")
    index = 0
    while index < len(value):
        match = pattern.match(value, index)
        if not match:
            return ()
        raw = match.group(1)
        component = toml_string(raw) if raw[0] in ('"', "'") else raw
        if component is None:
            raise ValueError('Unsupported TOML key escape; settings were not changed')
        path.append(component)
        index = match.end()
        if not match.group(2):
            break
    return tuple(path)


def toml_hook_sections(text):
    sections = []
    current = {'path': (), 'start': 0, 'fields': {}}
    inline = False
    for start, end, code_end in toml_statements(text):
        code = text[start:code_end].strip()
        if not code:
            continue
        if code.startswith('['):
            current['end'] = start
            sections.append(current)
            # Only simple hook header components are edited; trust keys stay opaque.
            brackets = 2 if code.startswith('[[') else 1
            path = toml_key_path(code[brackets:-brackets].strip())
            if path[:1] == ('hooks',):
                inline = True
            current = {'path': path, 'array': brackets == 2, 'start': start, 'headerEnd': end, 'fields': {}}
        else:
            if not current['path'] and re.match(r'''\s*(?:hooks|"hooks"|'hooks')\s*\.''', code):
                raise ValueError('Dotted inline-value TOML hooks need manual migration; settings were not changed')
            match = re.match(r'''\s*("(?:[^"\\]|\\.)*"|'[^']*'|[A-Za-z_][A-Za-z_0-9]*)\s*=\s*''', text[start:code_end])
            if not match:
                # Unknown/dotted keys remain opaque, but must prohibit deleting this section.
                current['unparsed'] = True
                key_match = re.match(r"""\s*((?:"(?:[^"\\]|\\.)*"|'[^']*'|[A-Za-z_0-9-]+)(?:\s*\.\s*(?:"(?:[^"\\]|\\.)*"|'[^']*'|[A-Za-z_0-9-]+))*)\s*=""", text[start:code_end])
                current.setdefault('opaque_keys', []).append(toml_key_path(key_match.group(1)) if key_match else ())
                continue
            raw_key = match.group(1)
            key = toml_string(raw_key) if raw_key[0] in ('"', "'") else raw_key
            if key is None:
                raise ValueError('Unsupported TOML key escape; settings were not changed')
            if (not current['path'] and (key == 'hooks' or code.startswith('hooks.'))) or (current['path'] == ('hooks',) and key in HOOK_LABELS):
                raise ValueError('Inline-value TOML hooks need manual migration to [[hooks.Event]] tables; settings were not changed')
            value_start = start + match.end()
            current['fields'][key] = (value_start, code_end, text[value_start:code_end])
            if (current['path'][:1] == ('hooks',) and len(current['path']) <= 2 and key == 'hooks' and
                    not (len(current['path']) == 2 and text[value_start:code_end].strip() == '[]')):
                raise ValueError('Inline-value TOML hook handlers need [[hooks.Event.hooks]] tables; settings were not changed')
    current['end'] = len(text)
    sections.append(current)
    return inline, sections


def toml_value(value):
    error = 'Unsupported hook metadata cannot safely migrate to TOML; settings were not changed'
    if isinstance(value, str):
        if any(0xD800 <= ord(char) <= 0xDFFF for char in value):
            raise ValueError(error)
        return json.dumps(value, ensure_ascii=False).replace('\x7f', '\\u007f')
    if isinstance(value, bool):
        return 'true' if value else 'false'
    if isinstance(value, int):
        if not -(2 ** 63) <= value < 2 ** 63:
            raise ValueError(error)
        return str(value)
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError(error)
        return json.dumps(value)
    if isinstance(value, list):
        return '[' + ', '.join(toml_value(x) for x in value) + ']'
    if isinstance(value, dict):
        if not all(isinstance(key, str) for key in value):
            raise ValueError(error)
        return '{ ' + ', '.join(toml_value(k) + ' = ' + toml_value(v) for k, v in value.items()) + ' }'
    raise ValueError(error)


def hook_json_summary(existing):
    """Describe retained JSON without displaying commands, matchers, or metadata values."""
    metadata = set(existing) - {'hooks'}
    hooks = existing.get('hooks', {})
    if not isinstance(hooks, dict):
        raise ValueError('Existing hooks must be an object; settings were not changed')
    count = 0
    for name, groups in hooks.items():
        if name == 'state' or not isinstance(groups, list):
            metadata.add('hooks.' + name)
            continue
        for group in groups:
            if not isinstance(group, dict) or not isinstance(group.get('hooks', []), list):
                raise ValueError('Existing hook event groups must contain a hooks array; settings were not changed')
            if not all(isinstance(handler, dict) for handler in group.get('hooks', [])):
                raise ValueError('Existing hook handlers must be objects; settings were not changed')
            count += len(group.get('hooks', []))
    return count, metadata


def codex_consolidation_config(existing):
    """Only event arrays migrate; description is known archival metadata, not TOML config."""
    _, metadata = hook_json_summary(existing)
    unknown = metadata - {'description'}
    if unknown:
        raise ValueError('Cannot consolidate unknown active hooks.json metadata keys: ' +
                         ', '.join(json.dumps(key) for key in sorted(unknown)) +
                         '; settings were not changed')
    if 'description' in existing and not isinstance(existing['description'], str):
        raise ValueError('Cannot archive non-string hooks.json description metadata; settings were not changed')
    hooks = copy.deepcopy(existing.get('hooks', {}))
    toml_value(hooks)  # Validate every key/value before backups or either active source is changed.
    return {'hooks': hooks}


def split_owned_hooks(existing):
    """Separate only our marked command handlers; leave all other JSON data intact."""
    hook_json_summary(existing)
    remaining = copy.deepcopy(existing)
    owned = {'hooks': {}}
    for name, entries in list(remaining.get('hooks', {}).items()):
        if name == 'state' or not isinstance(entries, list):
            continue
        retained = []
        for entry in entries:
            own = [h for h in entry.get('hooks', []) if observer_handler(h)]
            other = [h for h in entry.get('hooks', []) if not observer_handler(h)]
            if own:
                group = copy.deepcopy(entry)
                group['hooks'] = own
                owned['hooks'].setdefault(name, []).append(group)
            if other or not own:
                entry['hooks'] = other
                retained.append(entry)
        if retained:
            remaining['hooks'][name] = retained
        else:
            del remaining['hooks'][name]
    if remaining.get('description') == 'Wokintosh status observer hooks':
        remaining.pop('description')
    if not remaining.get('hooks'):
        remaining.pop('hooks', None)
    return owned, remaining


def hook_install_toml(text, command, migrated):
    inline, sections = toml_hook_sections(text)
    if not inline:
        return None
    event_names = set(HOOK_LABELS) | set(migrated.get('hooks', {}))
    declared_events = set()
    for section in sections:
        path = section['path']
        if ((path == ('hooks',) and section.get('array')) or
                (path == ('hooks',) and (event_names.intersection(section['fields']) or
                 any(not key or key[0] in event_names for key in section.get('opaque_keys', []))))):
            raise ValueError('Unsupported TOML hook table or inline event value; settings were not changed')
        if len(path) < 2 or path[0] != 'hooks' or path[1] not in event_names:
            continue
        if len(path) == 2 and section.get('array'):
            declared_events.add(path[1])
        elif (path[1] not in declared_events or len(path) == 2 or
                (len(path) == 3 and path[2] == 'hooks' and not section.get('array'))):
            raise ValueError('Unsupported TOML hook event/handler tables need [[hooks.Event]] arrays; settings were not changed')
    edits = []
    own_events = set()
    group_ids = {}
    own_groups = {}
    observer_command = command + ' # Wokintosh status observer; ' + MARKER
    for index, section in enumerate(sections):
        path = section['path']
        if len(path) == 2 and path[0] == 'hooks':
            group_ids[path[1]] = section['start']
        if len(path) != 3 or path[0] != 'hooks' or path[2] != 'hooks':
            continue
        fields = section['fields']
        raw_command = fields.get('command', (0, 0, ''))[2]
        value = toml_string(raw_command)
        if value is None and MARKER in raw_command:
            raise ValueError('Unsupported marked TOML command string; settings were not changed')
        if value is None or MARKER not in value or toml_string(fields.get('type', (0, 0, ''))[2]) != 'command':
            continue
        name = path[1]
        group_key = (name, group_ids.get(name))
        previous_handlers = own_groups.setdefault(group_key, [])
        next_path = sections[index + 1]['path'] if index + 1 < len(sections) else ()
        opaque_metadata = bool(section.get('unparsed') or (len(next_path) > 3 and next_path[:3] == path))
        signature = {key: field[2].strip() for key, field in fields.items()
                     if key not in ('command', 'statusMessage')}
        if previous_handlers and (opaque_metadata or any(item[1] for item in previous_handlers)):
            raise ValueError('Duplicate marked TOML hooks with extra metadata need manual consolidation; settings were not changed')
        if any(item[0] == signature for item in previous_handlers):
            # Only equivalent marked handlers in the same matcher group can be removed.
            comments = ''.join(line for line in text[section['start']:section['end']].splitlines(True)
                               if line.lstrip().startswith('#'))
            edits.append((section['start'], section['end'], comments))
            continue
        previous_handlers.append((signature, opaque_metadata))
        own_events.add(name)
        for key, value in (('command', observer_command), ('statusMessage', hook_status_message('codex', name))):
            if key in fields:
                start, end, _ = fields[key]
                edits.append((start, end, toml_value(value)))
            else:
                edits.append((section['headerEnd'], section['headerEnd'], key + ' = ' + toml_value(value) + '\n'))
    pending = hook_install_config('codex', command, migrated, installed_events=own_events)['hooks']
    additions = []
    for name, groups in pending.items():
        if not isinstance(groups, list):
            continue
        event_key = name if re.fullmatch(r'[A-Za-z0-9_-]+', name) else toml_value(name)
        for group in groups:
            additions.append('[[hooks.' + event_key + ']]\n')
            for key, value in group.items():
                if key != 'hooks' or not value:
                    additions.append(toml_value(key) + ' = ' + toml_value(value) + '\n')
            for handler in group.get('hooks', []):
                additions.append('[[hooks.' + event_key + '.hooks]]\n')
                additions.extend(toml_value(key) + ' = ' + toml_value(value) + '\n' for key, value in handler.items())
            additions.append('\n')
    for start, end, value in sorted(edits, reverse=True):
        text = text[:start] + value + text[end:]
    if additions:
        text += ('\n' if text and not text.endswith('\n') else '') + '\n# Wokintosh observational hooks\n' + ''.join(additions)
    return text


def install_hooks(provider, home, state_dir, command, dry_run=False, consolidate_sources=False):
    if provider in ADDITIONAL_PROVIDERS and not consolidate_sources:
        return install_additional_hooks(provider, home, state_dir, command, dry_run)
    if consolidate_sources and provider != 'codex':
        raise ValueError('--consolidate-sources is only supported for Codex; settings were not changed')
    json_path = home / ('.claude/settings.json' if provider == 'claude' else '.codex/hooks.json')
    existing = json.loads(json_path.read_text()) if json_path.exists() else {}
    if not isinstance(existing, dict):
        raise ValueError('Existing hook settings must be a JSON object')
    changes = {}
    warnings = []
    primary = json_path
    toml_path = home / '.codex/config.toml'
    if provider == 'codex' and toml_path.exists():
        text = toml_path.read_text()
        inline, _ = toml_hook_sections(text)
        if inline and consolidate_sources:
            migrated = codex_consolidation_config(existing)
            remaining = {}
        else:
            migrated, remaining = split_owned_hooks(existing)
        updated = hook_install_toml(text, command, migrated)
        if updated is not None:
            primary = toml_path
            changes[toml_path] = updated
            if json_path.exists():
                changes[json_path] = json.dumps(remaining, indent=2, ensure_ascii=False) + '\n' if remaining else None
                if remaining:
                    count, metadata = hook_json_summary(remaining)
                    keys = ', '.join(json.dumps(key) for key in sorted(metadata)) or 'none'
                    warnings.append(f'Both config.toml and hooks.json remain: hooks.json contains {count} event handlers; '
                                    f'metadata keys: {keys}. Unrelated JSON entries were retained. To consolidate supported '
                                    'sources with backups, run: wokintosh-agent install-hooks --provider codex --consolidate-sources')
    if primary == json_path:
        changes[json_path] = json.dumps(hook_install_config(provider, command, existing), indent=2, ensure_ascii=False) + '\n'
    backups = {path: path.with_name(path.name + '.wokintosh-backup-' + str(time.time_ns()))
               for path, content in changes.items()
               if path.exists() and (content is None or path.read_text() != content)}
    if consolidate_sources and primary == toml_path and json_path.exists() and 'description' in existing:
        warnings.append('Top-level hooks.json description metadata ' + ('will be archived' if dry_run else 'was archived') +
                        ' in the full original JSON backup ' + str(backups[json_path]) + '; event groups are preserved in config.toml.')
    if dry_run:
        print(changes[primary])
        for path, content in changes.items():
            action = 'Remove' if content is None else 'Update' if not path.exists() or path.read_text() != content else 'Keep unchanged'
            print(f'Wokintosh dry run: {action} {path}', file=sys.stderr)
            if path in backups:
                print(f'Wokintosh dry run: Back up {path} to {backups[path]} before changing either source', file=sys.stderr)
    else:
        # Prepare every new file first. Parser/serialization errors cannot cause partial migrations.
        for path, backup in backups.items():
            shutil.copy2(path, backup)
        for path, content in changes.items():
            if content is not None and (not path.exists() or path.read_text() != content):
                path.parent.mkdir(parents=True, exist_ok=True)
                fd, temporary = tempfile.mkstemp(prefix='.wokintosh-', dir=path.parent)
                try:
                    with os.fdopen(fd, 'w') as stream:
                        stream.write(content)
                    os.replace(temporary, path)
                finally:
                    if os.path.exists(temporary):
                        os.unlink(temporary)
        # Never remove an active source until all backups and replacement writes succeeded.
        for path, content in changes.items():
            if content is None:
                path.unlink()
        print(f'Installed observational hooks in {primary}. Existing entries preserved. Restart sessions and review changed hooks normally in /hooks.')
    for warning in warnings:
        print('Wokintosh: ' + warning, file=sys.stderr if dry_run else sys.stdout)


def ingest_hook(provider, event, home, state_dir, now):
    if provider in ADDITIONAL_PROVIDERS:
        return ingest_additional_hook(provider, event, home, state_dir, now)
    target = hook_identity(provider, event)
    if target is None:
        return
    identity, parent = target
    key = hashlib.sha256((provider+'\0'+identity).encode()).hexdigest()
    path = state_dir / 'hooks' / (key+'.json')
    try:
        session = valid_session(json.loads(path.read_text()), provider)
    except (OSError, ValueError):
        session = None
    if session is None:
        session = base_session(identity, provider, event.get('cwd', ''), now, event.get('session_title'), parent)
    # Codex explicitly sends null for nonpersistent runs (for example its
    # ambient suggestions and safety checks). An omitted field is unknown, not
    # proof of a helper. Persist only this classification, never a transcript path.
    if provider == 'codex' and 'transcript_path' in event and event['transcript_path'] is None:
        session['isHelper'] = True
    observation = {key: event[key] for key in HOOK_EVENT_FIELDS
                   if key in event and isinstance(event[key], str) and len(event[key]) <= 180}
    observation['_observedAt'] = stamp(now)
    result = apply_hook_state(session, event, now)
    if provider == 'claude':
        bridge = valid_bridge_id(os.environ.get('CLAUDE_CODE_BRIDGE_SESSION_ID'))
        if event.get('hook_event_name') == 'SessionEnd':
            result.pop('_bridgeSessionID', None)
        elif bridge and not result.get('isHelper') and not result.get('parentId'):
            result['_bridgeSessionID'] = bridge
    result['_hookStateVersion'] = HOOK_STATE_VERSION
    result['_hookEvents'] = (session.get('_hookEvents', []) + [observation])[-MAX_HOOK_EVENTS:]
    if event.get('hook_event_name') == 'SessionEnd' or result.get('isHelper') or result.get('parentId'):
        result.pop('_rexBinding', None)
    elif binding := rex_hook_binding(provider, state_dir):
        prior = session.get('_rexBinding') or {}
        same_process = rex_binding(prior) == binding
        if not same_process or event.get('hook_event_name') == 'SessionStart':
            result['_rexBinding'] = dict(binding, boundAt=stamp(now))
        else:
            result['_rexBinding'] = prior
    atomic_json(path, result)
    goal_status = structured_goal_status(provider, event)
    if goal_status is not None:
        set_goal_status(state_dir, provider, identity, goal_status, now,
                        title=session.get('title'), project=session.get('project'), source='codex')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--home', type=Path, default=Path.home())
    parser.add_argument('--state-dir', type=Path)
    sub = parser.add_subparsers(dest='command', required=True)
    snapshot = sub.add_parser('snapshot', help='Print protocol-v1 JSON snapshot')
    snapshot.add_argument('--json', action='store_true', help='Compatibility; JSON is always emitted')
    snapshot.add_argument('--host-name')
    snapshot.add_argument('--local-sources', action='store_true', help=argparse.SUPPRESS)
    snapshot.add_argument('--diagnostics', action='store_true', help='Include local session status provenance')
    rex_target = sub.add_parser('rex-target', help='Look up one verified live pane for local navigation')
    rex_target.add_argument('--provider', choices=tuple(REX_APPS.values()), required=True)
    rex_target.add_argument('--session-id', required=True)
    rex_target.add_argument('--tab-on-host', help='Return only a verified single-pane tab on this collector host')
    rex_unread = sub.add_parser('rex-unread', help='Set the unread flag on a verified Rex pane')
    rex_unread.add_argument('--provider', choices=tuple(REX_APPS.values()), required=True)
    rex_unread.add_argument('--session-id', required=True)
    rex_unread.add_argument('--tab-on-host', required=True)
    rex_unread.add_argument('--client-label', required=True)
    rex_unread.add_argument('--unread', choices=('true', 'false'), required=True)
    hook = sub.add_parser('hook', help='Observe a lifecycle hook from stdin; always return neutral JSON')
    hook.add_argument('--provider', choices=PROVIDERS, required=True)
    hook.add_argument('--event', choices=ANTIGRAVITY_EVENTS, help='Antigravity event name supplied by the installed observer')
    goal = sub.add_parser('goal-status', help='Publish or clear a persistent unfinished-goal status')
    goal.add_argument('--provider', choices=PROVIDERS, required=True)
    goal.add_argument('--session-id', required=True)
    goal.add_argument('--status', choices=['blocked', 'stalled', 'active', 'complete'], required=True)
    goal.add_argument('--title', help='Optional short dashboard title; no goal body')
    goal.add_argument('--project', help='Optional short project name')
    install = sub.add_parser('install-hooks', help='Explicitly merge observational hooks, backing up settings')
    install.add_argument('--provider', choices=PROVIDERS, required=True)
    install.add_argument('--dry-run', action='store_true')
    install.add_argument('--consolidate-sources', action='store_true',
                         help='Explicitly consolidate Codex hooks.json into existing TOML hook tables, with full backups')
    refresh = sub.add_parser('refresh-observer', help='Explicitly update an existing managed observer copy with a backup')
    refresh.add_argument('--json', action='store_true')
    control = sub.add_parser('now-playing-control', help='Request an opted-in action on this host’s current player')
    control.add_argument('action')
    control.add_argument('control_id')
    control.add_argument('--local-sources', action='store_true', help=argparse.SUPPRESS)
    usage = sub.add_parser('usage-source', help='Opt in to reporting subscription quotas from CodexBar')
    usage.add_argument('operation', choices=('enable', 'disable', 'snapshot'))
    source = sub.add_parser('now-playing-source', help='Manage this Linux user’s MPRIS sharing')
    source_commands = source.add_subparsers(dest='operation', required=True)
    enable = source_commands.add_parser('enable', help='Enable Now Playing with the systemd user service')
    enable.add_argument('--allow-controls', action='store_true', help='Also opt into trusted playback controls')
    source_commands.add_parser('disable', help='Disable sharing and stop the user service')
    source_commands.add_parser('restart', help='Restart the enabled user service')
    source_commands.add_parser('status', help='Show local sharing consent and user service status')
    run = source_commands.add_parser('run', help='Run the opted-in source helper in the foreground')
    run.add_argument('--at-login', action='store_true', help=argparse.SUPPRESS)
    remote = sub.add_parser('now-playing', help='List or control FleetBridge Now Playing sources over trusted SSH')
    remote.add_argument('--hub', required=True)
    remote.add_argument('--host-id')
    remote.add_argument('--action', choices=tuple(NOW_PLAYING_ACTIONS))
    args = parser.parse_args(argv)
    state_dir = args.state_dir or state_directory(args.home)
    now = datetime.now(timezone.utc)
    if args.command == 'snapshot':
        print(json.dumps(make_snapshot(args.home, state_dir, now, args.host_name, diagnostics=args.diagnostics, local_sources=args.local_sources), separators=(',', ':')))
    elif args.command == 'rex-target':
        identity = canonical_thread_id(args.session_id)
        if args.tab_on_host is not None:
            window = mobile_rex_tab(args.home, state_dir, now, args.provider, identity, args.tab_on_host)
            print(json.dumps({'windowID': window} if window else None))
        else:
            print(json.dumps(make_snapshot(args.home, state_dir, now, rex_lookup=(args.provider, identity)) if identity else None))
    elif args.command == 'rex-unread':
        applied = set_rex_unread(args.home, state_dir, now, args.provider, canonical_thread_id(args.session_id),
                                 args.tab_on_host, args.client_label, args.unread == 'true')
        return 0 if applied else 1
    elif args.command == 'refresh-observer':
        try:
            print(json.dumps(refresh_managed_observer(args.home)))
        except (OSError, ValueError) as error:
            parser.error(str(error))
    elif args.command == 'now-playing-control':
        result = now_playing_control(args.home, args.action, args.control_id, local_sources=args.local_sources)
        print(json.dumps(result, ensure_ascii=False))
        return 0 if result['status'] == 'ok' else 1
    elif args.command == 'usage-source':
        if args.operation == 'snapshot':
            print(json.dumps(codexbar_usage(args.home, state_dir, now)))
        else:
            if state_dir.is_symlink():
                parser.error('The collector state directory cannot be a symlink')
            atomic_json(state_dir / 'codexbar-usage.json', {'enabled': args.operation == 'enable'})
    elif args.command == 'now-playing-source':
        try:
            status = manage_now_playing(args.home, args.operation, getattr(args, 'allow_controls', False),
                                        getattr(args, 'at_login', False))
        except (OSError, ValueError) as error:
            parser.error(str(error))
        if status is not None:
            print(json.dumps(status))
        return 0
    elif args.command == 'now-playing':
        try:
            code, result = remote_now_playing(args.hub, args.host_id, args.action)
        except (ValueError, UnicodeError) as error:
            parser.error(str(error))
        print(json.dumps(result))
        return code
    elif args.command == 'goal-status':
        try:
            set_goal_status(state_dir, args.provider, args.session_id, args.status, now, args.title, args.project)
        except (OSError, ValueError, TypeError) as error:
            parser.error(str(error))
        print('{}')
    elif args.command == 'hook':
        try:
            raw = sys.stdin.buffer.read(1024*1024 + 1)
            event = json.loads(raw) if len(raw) <= 1024*1024 else None
            if isinstance(event, dict):
                if args.provider == 'antigravity' and args.event:
                    event['hook_event_name'] = args.event
                ingest_hook(args.provider, event, args.home, state_dir, now)
        except (OSError, ValueError, TypeError, RecursionError) as error:
            print(f'Wokintosh observer: {type(error).__name__}', file=sys.stderr)
        # Antigravity requires a decision. 'allow' delegates to later hooks/default policy;
        # it neither auto-approves execution nor injects a continuation.
        neutral = {'decision': 'allow'} if args.provider == 'antigravity' and args.event in ('PreToolUse', 'Stop') else {}
        print(json.dumps(neutral))
    else:
        command = shlex.join([sys.executable, str(Path(__file__).resolve()), '--home', str(args.home),
                              '--state-dir', str(state_dir), 'hook', '--provider', args.provider])
        try:
            install_hooks(args.provider, args.home, state_dir, command, args.dry_run, args.consolidate_sources)
        except (OSError, ValueError, TypeError, KeyError) as error:
            parser.error(str(error))



if __name__ == '__main__':
    sys.exit(main())
