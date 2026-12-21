#!/usr/bin/env python3
"""Reduce a local Edge HAR to fixed Dot route labels and relative timings only."""
import argparse
import datetime as dt
import json
import math
from pathlib import Path
import re
from urllib.parse import urlsplit


ROUTES = {
    'prepare': r'/backend-api/messaging/rooms/[^/]+/aeon/prepare',
    'connections': r'/realtime/v1/voice/connections',
    'connection_child': r'/realtime/v1/voice/connections/[^/]+',
    'create': r'/backend-api/tbo/[^/]+/voice/calls',
    'attach': r'/backend-api/tbo/[^/]+/voice/calls/[^/]+/attach',
    'stop': r'/backend-api/tbo/[^/]+/voice/calls/[^/]+/stop',
}


def timestamp(text):
    if not isinstance(text, str):
        raise ValueError
    time = dt.datetime.fromisoformat(text.replace('Z', '+00:00'))
    if time.tzinfo is None:
        raise ValueError
    return time


def duration(value):
    if type(value) in (int, float) and 0 <= value <= 86400000 and math.isfinite(value):
        return round(value, 1)
    return None


def connection_ids(response):
    # Local comparisons only. Missing or stripped response bodies are common.
    content = response.get('content')
    if not isinstance(content, dict) or content.get('encoding'):
        return None, None
    raw = content.get('text')
    if not isinstance(raw, str) or len(raw) > 131072:
        return None, None
    try:
        fields = json.loads(raw)
    except (ValueError, RecursionError):
        return None, None
    if not isinstance(fields, dict):
        return None, None

    def identifier(value):
        return value if isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9_~-]{1,128}', value) else None
    return identifier(fields.get('id')), identifier(fields.get('call_id'))


def summarize(entries, click=None, end=None):
    if click and end and end < click:
        raise ValueError
    rows = []
    for entry in entries:
        try:
            request = entry['request']
            url = urlsplit(request['url'])
            if url.scheme != 'https' or url.netloc.lower() not in ('chatgpt.com', 'chatgpt.com:443'):
                continue
            name = next((k for k, p in ROUTES.items() if re.fullmatch(p, url.path.rstrip('/'))), None)
            if not name:
                continue
            method = request.get('method')
            status = entry['response'].get('status')
            start = timestamp(entry['startedDateTime'])
            elapsed = duration(entry.get('time'))
            row = {'request': name, 'method': method if method in ('GET', 'POST', 'DELETE', 'OPTIONS', 'PATCH') else 'other',
                   'status': status if type(status) is int and 0 <= status <= 599 else None,
                   'elapsed_ms': elapsed, 'wait_ms': duration((entry.get('timings') or {}).get('wait'))}
            resource = url.path.rstrip('/').split('/')
            child = resource[-1] if name == 'connection_child' else None
            stop = resource[-2] if name == 'stop' else None
            ids = (None, None)
            if name in ('connections', 'connection_child') and method == 'POST' and row['status'] in (200, 201):
                ids = connection_ids(entry['response'])
            rows.append((start, row, child, stop, ids))
        except (TypeError, AttributeError, ValueError, KeyError, OverflowError):
            continue
    rows.sort(key=lambda pair: pair[0])
    connections, calls = {}, {}
    last_child = None
    for start, row, child, stop, (connection, call) in rows:
        offset = (start - (click or rows[0][0])).total_seconds() * 1000
        row['start_ms'] = round(offset, 1)
        if row['elapsed_ms'] is not None:
            row['end_ms'] = round(offset + row['elapsed_ms'], 1)
        if click:
            row['phase'] = ('after_click' if start >= click else
                            'unknown_end' if 'end_ms' not in row else
                            'before_click' if row['end_ms'] <= 0 else 'crosses_click')
        if child and row['method'] == 'POST':
            row['same_child_as_previous'] = child == last_child if last_child else None
            last_child = child
            if child in connections:
                row['target_group'] = connections[child]
            if connection:
                row['same_connection_returned'] = child == connection
        if connection:
            row['connection_group'] = connections.setdefault(connection, len(connections) + 1)
        if call:
            row['call_group'] = calls.setdefault(call, len(calls) + 1)
        if stop and row['method'] == 'POST':
            if stop in calls:
                row['matched_call_group'] = calls[stop]
            if end:
                row['from_hangup_ms'] = round((start - end).total_seconds() * 1000, 1)
                if row['elapsed_ms'] is not None:
                    row['reply_from_hangup_ms'] = round(row['from_hangup_ms'] + row['elapsed_ms'], 1)
    return {'origin': 'click' if click else 'first_matching_request', 'requests': [entry[1] for entry in rows]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('har', type=Path)
    parser.add_argument('--click-at', help='Independently measured ISO 8601 timestamp with zone')
    parser.add_argument('--end-at', help='Independently measured hangup timestamp with zone')
    args = parser.parse_args()
    try:
        click = timestamp(args.click_at) if args.click_at is not None else None
        end = timestamp(args.end_at) if args.end_at is not None else None
        with args.har.open(encoding='utf-8-sig') as file:
            entries = json.load(file)['log']['entries']
        if not isinstance(entries, list):
            raise ValueError
        print(json.dumps(summarize(entries, click, end), indent=2))
    except (OSError, ValueError, TypeError, KeyError, RecursionError, OverflowError):
        parser.exit(1, 'Cannot read local HAR or timestamp. Check file format and time zone.\n')


if __name__ == '__main__':
    main()
