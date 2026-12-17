#!/usr/bin/env python3
"""Exercise the first Minikube integration through Kong and the web proxy.

Requires the sd-first deployment, localhost port-forwards and the dedicated
SD_E2E_SENIOR_EMAIL / SD_E2E_SENIOR_PASSWORD credentials. Leaves test data in
place. Browser login and the profile check are separate from this HTTP smoke.
"""

import json
import os
import re
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zlib
from dataclasses import dataclass
from email.message import Message

GATEWAY = os.environ.get('GATEWAY_URL', 'http://localhost:8000').rstrip('/')
WEB = os.environ.get('WEB_URL', 'http://localhost:5173').rstrip('/')
KUBE_CONTEXT = os.environ.get('SD_MINIKUBE_PROFILE', 'sd-first')
RUN_ID = uuid.uuid4().hex
POLL_TIMEOUT = 60
REQUEST_TIMEOUT = 10
ROLLOUT_TIMEOUT = 240
JWKS = '/.well-known/jwks.json'
SUBMISSIONS = '/api/v1/submissions'
MEDIA = '/api/v1/media-assets'
QUEUE = '/api/v1/moderation/queue'
CONDITIONS = '10% student discount with a student ID'
SOURCE_URL = 'https://example.com/student-discount'
PRIVATE_NOTE = 'Private proof note ' + RUN_ID
TIMEZONE = 'Europe/Moscow'
PNG_SIGNATURE = b'\x89PNG\r\n\x1a\n'


class SmokeError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise SmokeError(message)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


HTTP = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())


@dataclass
class Response:
    operation: str
    status: int
    headers: Message
    body: bytes

    def json(self, kind=dict):
        content_type = self.headers.get_content_type()
        require(content_type == 'application/json' or content_type.endswith('+json'),
                f'{self.operation}: expected a JSON response')
        try:
            value = json.loads(self.body)
        except (ValueError, UnicodeError):
            raise SmokeError(f'{self.operation}: invalid JSON response') from None
        require(isinstance(value, kind), f'{self.operation}: expected JSON {kind.__name__}')
        return value

    def etag(self):
        value = self.headers.get('ETag')
        require(value and re.fullmatch(r'"[0-9]+"', value),
                f'{self.operation}: missing or invalid ETag')
        return value


def request(path, *, method='GET', token=None, body=None, headers=None, expected=(200,),
            base=GATEWAY, timeout=REQUEST_TIMEOUT):
    sent = {'X-Correlation-ID': 'e2e-' + RUN_ID}
    if token:
        sent['Authorization'] = 'Bearer ' + token
    if body is not None and not isinstance(body, bytes):
        body = json.dumps(body).encode('utf-8')
        sent['Content-Type'] = 'application/json'
    sent.update(headers or {})
    operation = f'{method} {path}'
    req = urllib.request.Request(base + path, data=body, headers=sent, method=method)
    try:
        try:
            response = HTTP.open(req, timeout=timeout)
        except urllib.error.HTTPError as error:
            response = error
        with response:
            require(response.status in expected,
                    f'{operation}: expected HTTP {" or ".join(map(str, expected))}, got {response.status}')
            return Response(operation, response.status, response.headers, response.read())
    except OSError as error:
        raise SmokeError(f'{operation}: HTTP transport failed ({type(error).__name__})') from None


def eventually(description, action, ready):
    deadline = time.monotonic() + POLL_TIMEOUT
    while (remaining := deadline - time.monotonic()) > 0:
        value = action(min(REQUEST_TIMEOUT, remaining))
        if ready(value):
            return value
        time.sleep(max(0, min(0.5, deadline - time.monotonic())))
    raise SmokeError(f'Timed out waiting for {description}')


def auth_post(action, body, expected=(200,)):
    # Kong rate-limits registration and login; only retry an explicit 429.
    path = '/api/v1/auth/' + action
    deadline = time.monotonic() + POLL_TIMEOUT
    while (remaining := deadline - time.monotonic()) > 0:
        response = request(path, method='POST', body=body, expected=(*expected, 429),
                           timeout=min(REQUEST_TIMEOUT, remaining))
        if response.status != 429:
            return response
        retry_after = response.headers.get('Retry-After', '1')
        delay = max(1, int(retry_after)) if retry_after.isascii() and retry_after.isdecimal() else 1
        if delay >= deadline - time.monotonic():
            break
        time.sleep(delay)
    raise SmokeError(f'{path}: Kong rate limit did not clear within {POLL_TIMEOUT} seconds')


def credentials(email, password):
    return {'email': email, 'password': password}


def login(account):
    return auth_post('login', account).json()


def refresh(tokens):
    return auth_post('refresh', {'refreshToken': tokens['refreshToken']}).json()


def public_id(value, description):
    try:
        return str(uuid.UUID(value))
    except (ValueError, TypeError, AttributeError):
        raise SmokeError(f'{description}: expected a UUID') from None


def new_user(name):
    account = credentials(f'e2e-{RUN_ID}-{name}@example.com', 'E2e-' + uuid.uuid4().hex)
    user = auth_post('register', {**account, 'displayName': f'E2E {name}'}, (201,)).json()
    return public_id(user['id'], f'{name} account'), login(account)


def kubectl(*args):
    try:
        result = subprocess.run(['kubectl', '--context', KUBE_CONTEXT, '-n', 'sd-first', *args],
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=ROLLOUT_TIMEOUT + 5)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SmokeError(f'kubectl {" ".join(args)}: {type(error).__name__}') from None
    require(result.returncode == 0, f'kubectl {" ".join(args)}: exit {result.returncode}')


def bootstrap_senior(account):
    registered = auth_post('register', {**account, 'displayName': 'E2E Senior Moderator'}, (201, 409))
    if registered.status == 409:
        require(registered.json().get('code') == 'email_already_registered',
                'Senior registration did not return the duplicate-email error')
        # Accept a rerun only with the original credentials, before restarting Auth.
        login(account)
    kubectl('rollout', 'restart', 'deployment/auth')
    kubectl('rollout', 'status', 'deployment/auth', f'--timeout={ROLLOUT_TIMEOUT}s')
    eventually('Kong to reach the restarted Auth',
               lambda timeout: request(JWKS, expected=(200, 502, 503, 504), timeout=timeout),
               lambda response: response.status == 200)
    token = login(account)['accessToken']
    profile = request('/api/v1/me', token=token).json()
    require(profile.get('email') == account['email'].strip().lower()
            and 'SENIOR_MODERATOR' in profile.get('roles', []),
            'Auth did not bootstrap the dedicated senior moderator')
    return token


def public_jwks(base=GATEWAY):
    jwks = request(JWKS, base=base).json()
    keys = jwks.get('keys')
    require(isinstance(keys, list) and any(
        isinstance(key, dict) and key.get('kty') == 'RSA' and key.get('n') and key.get('e')
        and not any(field in key for field in ('d', 'p', 'q', 'dp', 'dq', 'qi', 'oth'))
        for key in keys), 'JWKS did not contain an RSA public key')
    return jwks


def png():
    def chunk(kind, data):
        return struct.pack('!I', len(data)) + kind + data + struct.pack('!I', zlib.crc32(kind + data))

    return (PNG_SIGNATURE + chunk(b'IHDR', struct.pack('!2I5B', 2, 2, 8, 2, 0, 0, 0))
            + chunk(b'IDAT', zlib.compress(b'\x00\xff\x00\x00\x00\xff\x00' * 2))
            + chunk(b'IEND', b''))


def mutation_headers(step, etag=None):
    headers = {'Idempotency-Key': f'{RUN_ID}-{step}'}
    if etag is not None:
        headers['If-Match'] = etag
    return headers


def clean_proof(author, other):
    boundary = 'proof-' + RUN_ID
    upload = (f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="proof.png"\r\n'
              'Content-Type: image/png\r\n\r\n').encode() + png() + f'\r\n--{boundary}--\r\n'.encode()
    headers = {**mutation_headers('upload'), 'Content-Type': f'multipart/form-data; boundary={boundary}'}
    created = request(MEDIA, method='POST', token=author, body=upload, headers=headers, expected=(202,)).json()
    asset_id = public_id(created['id'], 'Uploaded proof')
    path = f'{MEDIA}/{asset_id}'
    eventually('uploaded proof to become CLEAN',
               lambda timeout: request(path, token=author, timeout=timeout).json(),
               lambda asset: asset.get('id') == asset_id and asset.get('status') == 'CLEAN')
    preview = request(path + '/preview', token=author)
    require(preview.headers.get_content_type() == 'image/png' and preview.body.startswith(PNG_SIGNATURE),
            'Owner media preview is not a PNG')
    request(path + '/preview', token=other, expected=(404,))
    return asset_id


def new_place(name, asset_id):
    return {
        'type': 'NEW_PLACE',
        'payload': {
            'place': {'name': name, 'city': 'Санкт-Петербург', 'addressLine': 'Кронверкский пр., 49',
                      'categoryCode': 'cafe', 'location': {'lat': 59.9571, 'lon': 30.3083}},
            'offers': [{'conditions': CONDITIONS, 'discountType': 'PERCENT', 'discountValue': 10,
                        'source': {'type': 'WEBSITE', 'url': SOURCE_URL, 'note': PRIVATE_NOTE}}],
            'attachments': [{'mediaAssetId': asset_id, 'purpose': 'PROOF', 'offerIndex': 0}],
        },
    }


def submit_draft(draft, author, other):
    step = draft['type'].lower()
    created = request(SUBMISSIONS, method='POST', token=author, body=draft,
                      headers=mutation_headers(step + '-create'), expected=(201,))
    row = created.json()
    require(row.get('status') == 'DRAFT', f'{step}: created submission was not a draft')
    submission_id = public_id(row['id'], 'Created draft')
    path = f'{SUBMISSIONS}/{submission_id}'
    request(path, token=other, expected=(404,))
    submitted = request(path + '/submit', method='POST', token=author,
                        headers=mutation_headers(step + '-submit', created.etag()), expected=(202,)).json()
    version_id = public_id(submitted['versionId'], 'Submitted version')
    version_no = submitted['versionNo']
    require(submitted.get('submissionId') == submission_id and type(version_no) is int and version_no > 0,
            f'{step}: submit receipt does not identify the submitted version')
    eventually(f'{step} to reach PENDING_REVIEW',
               lambda timeout: request(path, token=author, timeout=timeout).json(),
               lambda current: current.get('status') == 'PENDING_REVIEW')
    return submission_id, {'versionId': version_id, 'versionNo': version_no}


def review_and_publish(submission_id, version, author, reviewer, step):
    review_path = '/api/v1/moderation/reviews/' + submission_id
    pending = eventually(f'{step} to appear in Moderation',
                         lambda timeout: request(review_path, token=reviewer, expected=(200, 404), timeout=timeout),
                         lambda response: response.status == 200 and response.json().get('status') == 'PENDING_REVIEW')

    def command(action, review):
        row = review.json()
        require(row.get('submissionId') == submission_id and all(row.get(k) == v for k, v in version.items()),
                f'{step}: moderation version does not match the submitted version')
        request(review_path + '/commands', method='POST', token=reviewer, body={'action': action, **version},
                headers=mutation_headers(step + '-' + action.lower(), review.etag()), expected=(202,))

    command('CLAIM', pending)

    def claimed(response):
        row = response.json()
        return row.get('status') == 'IN_REVIEW' and 'pendingCommandId' in row and row['pendingCommandId'] is None

    confirmed = eventually(f'{step} claim confirmation',
                           lambda timeout: request(review_path, token=reviewer, timeout=timeout), claimed)
    require(confirmed.etag() != pending.etag(), f'{step}: claim did not advance the review ETag')
    command('APPROVE', confirmed)

    path = f'{SUBMISSIONS}/{submission_id}'

    def reviewed_history(timeout):
        items = request(path + '/history', token=author, timeout=timeout).json()['items']
        # Submission history is newest first; approval can race with any snapshot poll.
        return [item['toStatus'] for item in reversed(items) if item.get('versionId') == version['versionId']]

    history = eventually(f'{step} publication in author history', reviewed_history,
                         lambda statuses: 'PUBLISHED' in statuses)
    publication_states = [status for status in history if status in ('APPROVED', 'PUBLISHED')]
    require(publication_states == ['APPROVED', 'PUBLISHED'],
            f'{step}: reviewed version did not transition from APPROVED to PUBLISHED in order')
    row = request(path, token=author).json()
    current = row.get('currentVersion') or {}
    require(row.get('status') == 'PUBLISHED' and current.get('id') == version['versionId']
            and current.get('versionNo') == version['versionNo'],
            f'{step}: published snapshot does not match the reviewed version')
    offers = row.get('publishedOfferIds')
    require(isinstance(offers, list) and len(offers) == 1, f'{step}: expected one confirmed published offer')
    return public_id(offers[0], 'Confirmed published offer')


def search_path(name):
    return '/api/v1/search/places?' + urllib.parse.urlencode({'q': name})


def check_unpublished(name):
    require(request(search_path(name)).json(list) == [], f'Search exposed {name} before approval')


def published_search(name, offer_id, expected_place_id=None):
    results = eventually(f'{name} to reach Search',
                         lambda timeout: request(search_path(name), timeout=timeout).json(list), bool)
    require(len(results) == 1 and results[0].get('name') == name, 'Search did not return the exact published place')
    place = results[0]
    place_id = public_id(place['placeId'], 'Search place')
    require(expected_place_id is None or place_id == expected_place_id, 'CHANGE replaced the Search place ID')
    offers = place.get('offers')
    require(isinstance(offers, list) and len(offers) == 1 and offers[0].get('offerId') == offer_id,
            'Search offer ID does not match the offer confirmed by Submission')
    return place_id, results


def catalog_place(place_id):
    return request(f'/api/v1/catalog/places/{place_id}').json()


def check_catalog(name, place_id, offer_id, asset_id):
    card = catalog_place(place_id)
    require(card.get('id') == place_id and card.get('name') == name and card.get('timezone') == TIMEZONE,
            'Catalog place ID, name or resolved timezone differs from the publication')
    offers = card.get('offers')
    require(isinstance(offers, list) and len(offers) == 1, 'Catalog did not return exactly one offer')
    offer = offers[0]
    require(offer.get('id') == offer_id and offer.get('conditions') == CONDITIONS
            and offer.get('discountType') == 'PERCENT' and offer.get('discountValue') == 10,
            'Catalog offer ID or terms differ from the publication')
    require(offer.get('source') == {'type': 'WEBSITE', 'url': SOURCE_URL},
            'Catalog did not return only the public source type and URL')
    public_data = json.dumps(card, ensure_ascii=False)
    require(asset_id not in public_data and PRIVATE_NOTE not in public_data,
            'Catalog leaked the private proof ID or source note')


def check_unrouted(path):
    response = request(path, expected=(404,)).json()
    require('no Route matched' in response.get('message', ''), f'{path}: expected Kong to reject the route')


def check_web(jwks, name, gateway_results):
    spa = request('/', base=WEB)
    require(spa.headers.get_content_type() == 'text/html' and b'<div id="root"></div>' in spa.body
            and re.search(rb'<script\b[^>]*\bsrc="/assets/[^"\s]+\.js"', spa.body),
            'Web did not serve the built SPA')
    require(public_jwks(WEB) == jwks, 'Web proxy returned different JWKS than Kong')
    require(request(search_path(name), base=WEB).json(list) == gateway_results,
            'Web proxy returned different Search results than Kong')


def main():
    email = os.environ.get('SD_E2E_SENIOR_EMAIL')
    password = os.environ.get('SD_E2E_SENIOR_PASSWORD')
    require(email and password, 'Set SD_E2E_SENIOR_EMAIL and SD_E2E_SENIOR_PASSWORD')
    senior = bootstrap_senior(credentials(email, password))
    jwks = public_jwks()

    _, author_tokens = new_user('author')
    _, other_tokens = new_user('other')
    reviewer_id, reviewer_tokens = new_user('reviewer')
    author, other = author_tokens['accessToken'], other_tokens['accessToken']
    for path in (SUBMISSIONS, QUEUE, MEDIA + '/' + str(uuid.uuid4())):
        request(path, expected=(401,))
    request(QUEUE, token=author, expected=(403,))
    request(f'/api/v1/users/{reviewer_id}/roles/MODERATOR', method='PUT', token=senior, expected=(204,))
    reviewer_tokens = refresh(reviewer_tokens)
    reviewer = reviewer_tokens['accessToken']
    request(QUEUE, token=reviewer).json(list)
    print('OK: Auth bootstrap, route authentication and reviewer role grant')

    asset_id = clean_proof(author, other)
    check_unrouted(f'/media/v1/assets/{asset_id}')
    check_unrouted('/actuator/health')
    print('OK: CLEAN media, private PNG preview and closed internal routes')

    name = 'E2E Cafe ' + RUN_ID
    submission_id, version = submit_draft(new_place(name, asset_id), author, other)
    check_unpublished(name)
    offer_id = review_and_publish(submission_id, version, author, reviewer, 'new-place')
    place_id, _ = published_search(name, offer_id)
    check_catalog(name, place_id, offer_id, asset_id)
    check_unrouted(f'/catalog/v1/offers/{offer_id}')
    print('OK: NEW_PLACE approved, published and visible in Catalog and Search')

    # Access tokens are short-lived; start the second workflow with a fresh pair for each actor.
    author = refresh(author_tokens)['accessToken']
    other = refresh(other_tokens)['accessToken']
    reviewer = refresh(reviewer_tokens)['accessToken']
    renamed = 'E2E Renamed Cafe ' + RUN_ID
    change = {'type': 'CHANGE', 'targetPlaceId': place_id, 'targetOfferId': offer_id,
              'payload': {'place': {'name': renamed}}}
    submission_id, version = submit_draft(change, author, other)
    require(catalog_place(place_id).get('name') == name, 'Catalog applied the rename before approval')
    check_unpublished(renamed)
    updated_offer_id = review_and_publish(submission_id, version, author, reviewer, 'change')
    require(updated_offer_id == offer_id, 'CHANGE replaced the published offer ID')
    _, results = published_search(renamed, offer_id, place_id)
    check_catalog(renamed, place_id, offer_id, asset_id)
    print('OK: CHANGE renamed the same place and offer in Catalog and Search')

    check_web(jwks, renamed, results)
    print('PASS: built web SPA and Kong APIs through the web proxy')


if __name__ == '__main__':
    try:
        main()
    except SmokeError as error:
        print(f'FAIL: {error}', file=sys.stderr)
        sys.exit(1)
    except (AttributeError, KeyError, TypeError, ValueError) as error:
        # Do not print server-controlled fields or response data, including tokens.
        print(f'FAIL: invalid API response or configuration ({type(error).__name__})', file=sys.stderr)
        sys.exit(1)
