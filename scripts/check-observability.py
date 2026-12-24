#!/usr/bin/env python3
"""Verify live application signals written by the Minikube end-to-end smoke."""

import argparse
import ipaddress
import json
import os
import re
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

SERVICES = {'auth', 'submission', 'moderation', 'media', 'catalog', 'search', 'antifraud'}
TRACE_ID = re.compile(r'[a-f0-9]{32}')
FORGED_ID = '1' * 32
JWKS = '/.well-known/jwks.json'
SEARCH = '/api/v1/search/places'


def endpoint(name, port):
    url = os.environ.get(name, f'http://127.0.0.1:{port}').rstrip('/')
    hostname = urllib.parse.urlsplit(url).hostname
    if hostname != 'localhost' and not ipaddress.ip_address(hostname).is_loopback:
        raise ValueError(f'{name} must be a loopback port-forward')
    return url


WEB = endpoint('WEB_URL', 5173)
PROM = endpoint('PROMETHEUS_URL', 19090)
LOKI = endpoint('LOKI_URL', 13100)
TEMPO = endpoint('TEMPO_URL', 13200)


def get(base, path, *, query=None, headers=None, status=200):
    if query is not None:
        path += '?' + urllib.parse.urlencode(query)
    request = urllib.request.Request(base + path, headers=headers or {})
    try:
        response = urllib.request.urlopen(request, timeout=4)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        if response.status != status:
            raise AssertionError(f'{urllib.parse.urlsplit(path).path}: HTTP {response.status}, expected {status}')
        return response.headers, response.read()


def api(base, path, **kwargs):
    return json.loads(get(base, path, **kwargs)[1])


def eventually(message, check, duration=120):
    deadline = time.monotonic() + duration
    last = None
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                print(f'PASS: {message}', flush=True)
                return result
        except (AssertionError, OSError) as exc:
            last = exc
        time.sleep(2)
    raise AssertionError(f'{message} not observed in {duration}s' + (f' ({last})' if last else ''))


def attributes(items):
    return {entry['key']: next(iter(entry['value'].values()), None) for entry in items or []}


def spans(trace):
    for batch in trace.get('batches', trace.get('resourceSpans', [])):
        resource = attributes(batch.get('resource', {}).get('attributes'))
        for scope in batch.get('scopeSpans', []):
            for span in scope.get('spans', []):
                yield resource.get('service.name'), span, attributes(span.get('attributes'))


def trace_by_id(trace_id):
    return api(TEMPO, '/api/traces/' + trace_id)


def search_traces(query, start):
    response = api(TEMPO, '/api/search', query={
        'q': query, 'start': start, 'end': int(time.time()) + 1, 'limit': 30,
    })
    return [trace_by_id(trace['traceID']) for trace in response.get('traces', [])]


def ancestry(items, parent, child):
    by_id = {span['spanId']: span for _, span, _ in items}
    cursor = child.get('parentSpanId')
    seen = set()
    while cursor not in seen and cursor in by_id:
        if cursor == parent['spanId']:
            return True
        seen.add(cursor)
        cursor = by_id[cursor].get('parentSpanId')
    return False


def http_path(items, upstream, downstream):
    return any(ancestry(items, parent, child)
               for name, parent, _ in items if name == upstream
               for name, child, attrs in items if name == downstream and attrs.get('http.route'))


def catalog_delivery(start):
    all_traces = search_traces('{ span.messaging.destination.name = "catalog.search.events" }', start)
    def role(span, expected):
        return span.get('kind') in (('SPAN_KIND_PRODUCER', 4) if expected == 'producer' else ('SPAN_KIND_CONSUMER', 5))
    producers = []
    consumers = []
    for trace in all_traces:
        for name, span, attrs in spans(trace):
            if attrs.get('messaging.destination.name', attrs.get('messaging.destination')) != 'catalog.search.events':
                continue
            if name == 'catalog' and role(span, 'producer'):
                producers.append(span)
            if name == 'search' and role(span, 'consumer'):
                consumers.append(span)
    return any((producer['traceId'] == consumer['traceId']) or any(
        link.get('traceId') == producer['traceId'] and link.get('spanId') == producer['spanId']
        for link in consumer.get('links', [])) for producer in producers for consumer in consumers)


def series(expr):
    response = api(PROM, '/api/v1/query', query={'query': expr})
    assert response.get('status') == 'success', 'Prometheus rejected query'
    return response['data']['result']


def logs(expr, start):
    response = api(LOKI, '/loki/api/v1/query_range', query={
        'query': expr, 'start': start * 10**9, 'end': (int(time.time()) + 1) * 10**9, 'limit': 20,
    })
    return response['data']['result']


def exercise_outage(context):
    if context != 'sd-monitoring-check':
        raise AssertionError('The outage scenario is restricted to the disposable sd-monitoring-check context')
    command = ['kubectl', '--context', context, '-n', 'sd-first']
    subprocess.run(command + ['scale', 'deployment/otel-collector', '--replicas=0'], check=True, timeout=10)
    try:
        subprocess.run(command + ['rollout', 'status', 'deployment/otel-collector', '--timeout=45s'], check=True, timeout=50)
        get(WEB, JWKS)
        get(WEB, SEARCH, query={'q': 'sd-collector-outage'})
        print('PASS: JWKS and Search served during collector outage', flush=True)
    finally:
        subprocess.run(command + ['scale', 'deployment/otel-collector', '--replicas=1'], check=True, timeout=10)
        subprocess.run(command + ['rollout', 'status', 'deployment/otel-collector', '--timeout=90s'], check=True, timeout=95)
    # Generate one trace after readiness; wait for its export, not repeated traffic.
    trace_id = get(WEB, JWKS)[0].get('X-Trace-ID', '')
    assert TRACE_ID.fullmatch(trace_id), 'Gateway did not respond with a trace reference after recovery'
    eventually('New JWKS trace exported after collector recovery', lambda: list(spans(trace_by_id(trace_id))))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--outage-context', help='Run an outage against the disposable verification context only')
    args = parser.parse_args()
    start = int(os.environ['SD_E2E_STARTED_AT'])
    assert 0 < time.time() - start < 3600, 'Use the start timestamp of the just-completed real E2E run'

    headers, _ = get(WEB, JWKS, headers={
        'X-Correlation-ID': 'sd-observability-smoke',
        'traceparent': f'00-{FORGED_ID}-2222222222222222-01',
    })
    trace_id = headers.get('X-Trace-ID', '')
    assert TRACE_ID.fullmatch(trace_id) and trace_id not in {FORGED_ID, '0' * 32}, 'Expected a fresh gateway trace ID'
    assert headers.get('X-Correlation-ID') == 'sd-observability-smoke', 'Application correlation echo changed'
    eventually('Fresh Gateway → Auth JWKS trace; forged context ignored',
               lambda: http_path(list(spans(trace_by_id(trace_id))), 'gateway', 'auth'))
    eventually('Web access log links to that same server trace', lambda: logs(
        '{service_name="web"} | location_class="jwks" | trace_id="' + trace_id + '"', start))
    eventually('Catalog Kafka production and Search consumption share trace context', lambda: catalog_delivery(start))
    eventually('Submission client span reaches the real Media HTTP endpoint', lambda: any(
        http_path(list(spans(trace)), 'submission', 'media') for trace in search_traces(
            '{ resource.service.name = "media" && kind = server }', start)))
    eventually('Actual HTTP metrics from all six Java services', lambda: {
        row['metric']['service_name'] for row in series('sum by (service_name) (http_server_requests_seconds_count) > 0')
        if 'service_name' in row['metric']
    } >= SERVICES)
    for expr, name in (
        ('sum(kong_http_requests_total) > 0', 'Kong request series'),
        ('nginx_up{job="web"} == 1', 'Nginx exporter scrapes stub_status'),
        ('submission_outbox_pending', 'Submission outbox metric'),
        ('moderation_queue_pending', 'Moderation queue metric'),
        ('media_jobs_pending', 'Media jobs metric'),
    ):
        eventually(name, lambda: series(expr))

    sentinel = 'sd-privacy-' + uuid.uuid4().hex
    headers, _ = get(WEB, SEARCH, query={'q': sentinel})
    trace_id = headers.get('X-Trace-ID', '')
    assert TRACE_ID.fullmatch(trace_id), 'Expected a sampled search trace reference'
    trace = eventually('Search trace for the privacy check', lambda: trace_by_id(trace_id))
    assert sentinel not in json.dumps(trace), 'Unexpected query string in stored spans'
    eventually('Search access record reached Loki', lambda: logs(
        '{service_name="web"} | location_class="api" | trace_id="' + trace_id + '"', start))
    assert not logs('{service_name=~".+"} |= "' + sentinel + '"', start), 'Unexpected query string in central logs'
    print('PASS: Query privacy sentinel absent in traces and logs', flush=True)

    for path in ('/actuator/prometheus', '/internal', '/metrics', '/v1/traces', '/v1/logs', '/v1/metrics'):
        get(WEB, path, status=404)
    print('PASS: Management and raw ingestion paths are not public', flush=True)
    if args.outage_context:
        exercise_outage(args.outage_context)


if __name__ == '__main__':
    main()
