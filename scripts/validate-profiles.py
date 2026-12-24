#!/usr/bin/env python3
"""Validate rendered deployment invariants and pinned operator CRD schemas."""

import json
from pathlib import Path
import re
import sys

import jsonschema
import yaml


root, dashboard_dir = map(Path, sys.argv[1:])
WORKLOADS = {'auth', 'submission', 'moderation', 'media', 'catalog', 'search', 'antifraud', 'gateway', 'web'}
STORES = {'antifraud-valkey'}
ROLLING = {'auth', 'search', 'gateway', 'web'}


def documents(file):
    with file.open() as stream:
        return [doc for doc in yaml.safe_load_all(stream) if doc]


def kind(docs, name):
    return {doc['metadata']['name']: doc for doc in docs if doc['kind'] == name}


def by_name(docs, name, obj):
    return kind(docs, name)[obj]


def deployment(docs, app):
    return by_name(docs, 'Deployment', app)['spec']


def externally_exposed(docs):
    return sorted(name for name, obj in kind(docs, 'Service').items()
                  if obj['spec'].get('type') not in (None, 'ClusterIP') or obj['spec'].get('externalIPs'))


def cpu(value):
    return float(value[:-1]) if isinstance(value, str) and value.endswith('m') else 1000 * float(value)


def memory(value):
    match = re.fullmatch(r'(\d+)(Mi|Gi)', value)
    assert match, f'Use bounded Mi or Gi resource quantities, not {value!r}'
    return int(match[1]) * (1024 if match[2] == 'Gi' else 1)


def resources(pods):
    total_cpu, total_mem = 0, 0
    for replica_count, spec in pods:
        for container in spec['containers']:
            request, limit = (container['resources'][key] for key in ('requests', 'limits'))
            c, m = cpu(request['cpu']), memory(request['memory'])
            assert 0 < c <= cpu(limit['cpu']) and 0 < m <= memory(limit['memory']), f'Invalid bounds: {container["name"]}'
            total_cpu += replica_count * c
            total_mem += replica_count * m
    return total_cpu, total_mem


app_off = documents(root / 'app-off.yml')
app_dev = documents(root / 'app-dev.yml')
app_prod = documents(root / 'app-prod.yml')
obs_dev = documents(root / 'obs-dev.yml')
obs_prod = documents(root / 'obs-prod.yml')
data = documents(root / 'vk-data.yaml')
operators = [doc for name in ('cert-manager', 'cloudnative-pg', 'plugin-barman-cloud', 'strimzi-kafka-operator')
             for doc in documents(root / f'{name}.yaml')]

for release in (app_off, app_dev, app_prod, obs_dev, obs_prod, data):
    for spec in kind(release, 'Deployment').values():
        pod = spec['spec']['template']['spec']
        for container in pod['containers'] + pod.get('initContainers', []):
            for entry in container.get('env', []):
                assert isinstance(entry.get('value', ''), str), f'Non-string EnvVar {entry["name"]}'

for enabled, profile in ((False, app_off), (True, app_dev)):
    assert not externally_exposed(profile), 'Development must not require public services'
    nginx = by_name(profile, 'ConfigMap', 'web-nginx')['data']['default.conf']
    assert ('proxy_pass http://otel-browser.' in nginx) == enabled
    assert ('stub_status;' in nginx) == enabled
    assert 'return 404;' in nginx
    for service in WORKLOADS:
        spec = deployment(profile, service)
        assert spec['replicas'] == 1, f'Development scaled {service}'
        containers = spec['template']['spec']['containers']
        if service == 'search':
            assert any(entry == {'name': 'SPRING_DATASOURCE_URL', 'value': 'jdbc:postgresql://search-db:5432/search'}
                       for entry in containers[0]['env'])
        if service == 'web':
            assert ('nginx-exporter' in {c['name'] for c in containers}) == enabled
        if service not in {'web', 'gateway'}:
            env = {e['name']: e.get('value') for e in containers[0]['env']}
            assert ('-javaagent:' in env['JAVA_TOOL_OPTIONS']) == enabled
            assert ('OTEL_EXPORTER_OTLP_ENDPOINT' in env) == enabled
    assert 'alertmanager' not in kind(obs_dev, 'Deployment')
assert not externally_exposed(obs_dev)
assert not kind(obs_dev, 'PersistentVolumeClaim')

services = kind(app_prod, 'Service')
assert externally_exposed(app_prod + obs_prod + data) == ['web-public']
assert set(services) == WORKLOADS | STORES | {'web-public'}, 'Development service leaked into production'
edge = services['web-public']
assert edge['metadata']['annotations']['loadbalancer.openstack.org/proxy-protocol'] == 'true'
assert {(p['port'], p['targetPort']) for p in edge['spec']['ports']} == {(80, 'http'), (443, 'https')}
assert all(p['port'] not in {8100, 9113, 4318, 4319} for svc in services.values() for p in svc['spec']['ports'])
assert set(kind(app_prod, 'PodDisruptionBudget')) == ROLLING
assert not kind(app_prod, 'PersistentVolumeClaim')
for service in WORKLOADS:
    spec = deployment(app_prod, service)
    assert spec['replicas'] == (2 if service in ROLLING else 1)
    pod = spec['template']['spec']
    assert not pod.get('initContainers'), 'Production app still waits for development dependencies'
    assert all('@sha256:' in c['image'] for c in pod['containers']), f'Mutable image for {service}'
    if service in ROLLING:
        assert spec['strategy']['rollingUpdate'] == {'maxSurge': 1, 'maxUnavailable': 0}
        [spread] = pod['topologySpreadConstraints']
        assert spread['minDomains'] == 2 and spread['whenUnsatisfiable'] == 'DoNotSchedule'
    if service not in {'gateway', 'web'}:
        env = {e['name']: e.get('value', e.get('valueFrom')) for e in pod['containers'][0]['env']}
        assert env['OTEL_SERVICE_NAME'] == service and env['OTEL_TRACES_SAMPLER_ARG'] == '0.1'
        db = env.get('SPRING_DATASOURCE_URL') or next(value for key, value in env.items() if key.endswith('_DB_URL'))
        assert f'/{service}?sslmode=verify-full' in db
        assert all('localhost' not in str(value) and 'geo-fixture' not in str(value) for value in env.values())
        assert 'postgres-ca' in {v['name'] for v in pod['volumes']}
        if service != 'auth':
            assert env['SPRING_KAFKA_SECURITY_PROTOCOL'] == 'SSL' and env['SPRING_KAFKA_SSL_KEY_STORE_TYPE'] == 'PKCS12'

# Validate CR instances against the OpenAPI schemas from the downloaded, locked
# Helm packages. CRDs use Kubernetes OpenAPI's nullable extension.
crds = {}
for crd in kind(operators, 'CustomResourceDefinition').values():
    spec = crd['spec']
    for version in spec['versions']:
        if version.get('served'):
            crds[spec['group'] + '/' + version['name'], spec['names']['kind']] = version['schema']['openAPIV3Schema']


def nullable(schema):
    if isinstance(schema, list):
        return [nullable(entry) for entry in schema]
    if not isinstance(schema, dict):
        return schema
    fixed = {key: nullable(value) for key, value in schema.items()}
    if fixed.get('nullable'):
        return {'anyOf': [fixed, {'type': 'null'}]}
    return fixed


validated = set()
for doc in data:
    group, _, _ = doc['apiVersion'].partition('/')
    if group not in {'postgresql.cnpg.io', 'barmancloud.cnpg.io', 'kafka.strimzi.io'}:
        continue
    schema = crds[doc['apiVersion'], doc['kind']]
    jsonschema.Draft7Validator(nullable(schema)).validate(doc)
    validated.add(doc['kind'])
assert {'Cluster', 'Database', 'ScheduledBackup', 'ObjectStore', 'Kafka', 'KafkaNodePool', 'KafkaTopic', 'KafkaUser'} <= validated

postgres = by_name(data, 'Cluster', 'sd-postgres')['spec']
[kafka_pool] = kind(data, 'KafkaNodePool').values()
kafka_pool = kafka_pool['spec']
assert postgres['instances'] == kafka_pool['replicas'] == 3
assert postgres['storage']['size'] == kafka_pool['storage']['size'] == '24Gi'
pvc = by_name(obs_prod, 'PersistentVolumeClaim', 'prometheus-data')['spec']
assert pvc['resources']['requests']['storage'] == '20Gi' and pvc['storageClassName'].endswith('-retain')
assert not kind(data, 'PersistentVolumeClaim'), 'Unexpected additional data PVC'
assert len(kind(obs_prod, 'PersistentVolumeClaim')) == 1
assert 7 + postgres['instances'] + kafka_pool['replicas'] + 1 <= 16
assert 7 * 24 + 3 * 24 + 3 * 24 + 20 == 332
assert deployment(obs_prod, 'otel-collector')['replicas'] == 2
assert len(kind(data, 'KafkaTopic')) == 9
for topic in kind(data, 'KafkaTopic').values():
    assert topic['spec']['partitions'] == 1 and topic['spec']['replicas'] == 3

pods = [(d['spec']['replicas'], d['spec']['template']['spec']) for d in kind(app_prod + obs_prod + data, 'Deployment').values()]
pods += [(postgres['instances'], {'containers': [{'name': 'postgres', 'resources': postgres['resources']}]})]
pods += [(kafka_pool['replicas'], {'containers': [{'name': 'kafka', 'resources': kafka_pool['resources']}]})]
requested_cpu, requested_mem = resources(pods)
# Leave the remaining part of the 10 vCPU / 20 GiB budget for control operators and cluster add-ons.
assert requested_cpu < 9000 and requested_mem < 18 * 1024, (requested_cpu, requested_mem)

sources = yaml.safe_load(by_name(obs_prod, 'ConfigMap', 'grafana-provisioning')['data']['datasources.yaml'])['datasources']
assert {s['uid'] for s in sources} == {'sd-prometheus', 'sd-loki', 'sd-tempo'}
loki = next(s for s in sources if s['uid'] == 'sd-loki')
tempo = next(s for s in sources if s['uid'] == 'sd-tempo')
assert any(d['datasourceUid'] == 'sd-tempo' for d in loki['jsonData']['derivedFields'])
assert tempo['jsonData']['tracesToLogsV2']['datasourceUid'] == 'sd-loki'
files = [json.loads(p.read_text()) for p in dashboard_dir.glob('*.json')]
assert {d['uid'] for d in files} == {'sd-overview', 'sd-service', 'sd-workflow', 'sd-kubernetes', 'sd-traces'}
assert 'backend.trace_id' in (dashboard_dir / 'traces.json').read_text()
assert '/explore?schemaVersion=1&panes=' in (dashboard_dir / 'traces.json').read_text()
assert by_name(obs_dev, 'ConfigMap', 'grafana-dashboards')['data'] == by_name(obs_prod, 'ConfigMap', 'grafana-dashboards')['data']
print(f'PASS: exact replicas/PVCs, {requested_cpu:.0f}m/{requested_mem}Mi application/data/telemetry requests, locked CRDs and dashboards')
