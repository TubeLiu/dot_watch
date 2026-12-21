import json
import unittest
from edge_voice_timing import summarize, timestamp


def entry(path, second, host='chatgpt.com'):
    return {'request': {'url': 'https://' + host + path + '?key=private', 'method': 'POST',
                        'headers': [{'name': 'Authorization', 'value': 'private'}], 'postData': {'text': 'private'}},
            'response': {'status': 201, 'content': {'text': 'private'}}, 'time': 600,
            'timings': {'wait': 500}, 'startedDateTime': f'2026-01-01T00:00:{second:02d}Z'}


class EdgeTimingTests(unittest.TestCase):
    def test_preparation_crossing_click_and_post_click(self):
        records = [entry('/backend-api/tbo/private/voice/calls/private/stop', 30),
                   entry('/realtime/v1/voice/connections/private', 10),
                   entry('/realtime/v1/voice/connections', 8),
                   entry('/backend-api/messaging/rooms/private/aeon/prepare', 2)]
        result = summarize(records, timestamp('2026-01-01T08:00:10.250+08:00'))
        self.assertEqual([r['request'] for r in result['requests']], ['prepare', 'connections', 'connection_child', 'stop'])
        self.assertEqual([r['end_ms'] for r in result['requests']], [-7650, -1650, 350, 20350])
        self.assertNotIn('private', json.dumps(result))

    def test_connection_refresh_and_stop_match_without_exporting_identifiers(self):
        url = '/realtime/v1/voice/connections'
        items = [entry(url, 1), entry(url + '/private-a', 2), entry(url + '/private-a', 7),
                 entry('/backend-api/tbo/private/voice/calls/private-call/stop', 22)]
        for item in items[:3]:
            item['response']['content']['text'] = json.dumps({'id': 'private-a', 'call_id': 'private-call',
                                                              'transport': {'sdp': 'private'}})
        items[1]['response']['status'] = 200
        items[2]['response']['content']['text'] = json.dumps({'id': 'private-b', 'call_id': 'private-next'})
        result = summarize(items, timestamp('2026-01-01T00:00:02.25Z'), timestamp('2026-01-01T00:00:21.50Z'))
        first, second, third, stop = result['requests']
        self.assertEqual(first['phase'], 'before_click')
        self.assertEqual(second['phase'], 'crosses_click')
        self.assertTrue(second['same_connection_returned'])
        self.assertEqual(first['connection_group'], second['target_group'])
        self.assertTrue(third['same_child_as_previous'])
        self.assertFalse(third['same_connection_returned'])
        self.assertNotEqual(third['call_group'], first['call_group'])
        self.assertEqual(stop['matched_call_group'], first['call_group'])
        self.assertEqual(stop['from_hangup_ms'], 500)
        self.assertEqual(stop['reply_from_hangup_ms'], 1100)
        self.assertNotIn('private', json.dumps(result))

    def test_missing_body_or_unsuccessful_response_does_not_establish_reuse(self):
        url = '/realtime/v1/voice/connections'
        items = [entry(url, 1), entry(url + '/private', 2), entry('/backend-api/tbo/a/voice/calls/private/stop', 5)]
        items[0]['response']['status'] = 403
        items[0]['response']['content']['text'] = json.dumps({'id': 'private', 'call_id': 'private'})
        items[1]['response'].pop('content')
        first, child, stop = summarize(items)['requests']
        self.assertNotIn('connection_group', first)
        self.assertNotIn('target_group', child)
        self.assertNotIn('matched_call_group', stop)
        self.assertNotIn('reply_from_hangup_ms', stop)
        self.assertRaises(ValueError, summarize, items, timestamp('2026-01-01T00:00:20Z'), timestamp('2026-01-01T00:00:10Z'))

    def test_no_click_is_not_inferred(self):
        path = '/backend-api/tbo/private/voice/calls'
        result = summarize([entry(path, 1), entry(path + '/private/attach', 3)])
        self.assertEqual(result['origin'], 'first_matching_request')
        self.assertEqual([r['start_ms'] for r in result['requests']], [0, 2000])
        self.assertRaises(ValueError, timestamp, '2026-01-01T01:00:00')

    def test_unknown_data_and_origins_do_not_reach_output(self):
        path = '/realtime/v1/voice/connections'
        invalid = entry(path, 2)
        invalid['request']['method'] = invalid['response']['status'] = 'private'
        invalid['time'] = invalid['timings']['wait'] = -1
        records = [None, {}, entry(path, 1, 'chatgpt.com.example.org'), entry(path + '/a/b', 1), invalid]
        result = summarize(records)
        self.assertEqual(len(result['requests']), 1)
        self.assertNotIn('private', json.dumps(result))
        self.assertNotIn('end_ms', result['requests'][0])
        self.assertIsNone(result['requests'][0]['wait_ms'])


if __name__ == '__main__':
    unittest.main()
