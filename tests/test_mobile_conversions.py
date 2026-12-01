import importlib.util
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from uuid import uuid4

import pytest
from flask import Flask

spec = importlib.util.spec_from_file_location('mobile_conversions', Path(__file__).parents[1] / 'cps/mobile_conversions.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


@pytest.fixture
def setup(tmp_path):
    store = module.ConversionStore(tmp_path/'jobs.sqlite', epoch='test-epoch')
    user = dict(id='1', name='reader', can_edit=True)
    book = dict(id=1, uuid='original-book', title='Real title', formats={'EPUB':'/not/exposed.epub'}, converter_ready=True)
    submitted = []
    app = Flask(__name__)
    app.register_blueprint(module.build_blueprint(store, lambda:user if user else None,
                           lambda value:book if value == 1 and book else None,
                           lambda job,book,user:submitted.append(job), lambda:({},{'queued':len(submitted),'running':0}), {'PDF','MOBI'}))
    return app.test_client(), store, user, book, submitted


def payload(**changes):
    result = dict(request_id=str(uuid4()), source='EPUB', target='PDF', make_primary=True)
    result.update(changes)
    return result


def test_post_is_async_and_replay_is_idempotent(setup):
    client, store, _, _, submitted = setup
    body = payload()
    first = client.post('/api/mobile/v1/books/1/conversions', json=body)
    assert first.status_code == 202 and first.json['status'] == 'queued'
    replay = client.post('/api/mobile/v1/books/1/conversions', json=body)
    assert replay.json['id'] == first.json['id'] and len(submitted) == 1
    assert 'owner' not in first.json and 'epoch' not in first.json and 'file_path' not in first.json


def test_deduplicate_different_request_ids_and_concurrent_submissions(setup):
    _, store, user, book, _ = setup
    def reserve(_):
        return store.reserve(user['id'], book, payload())
    with ThreadPoolExecutor(max_workers=8) as executor:
        results = list(executor.map(reserve, range(12)))
    assert len({row[0]['id'] for row in results}) == 1
    assert sum(row[1] for row in results) == 1


def test_request_id_cannot_change_intent(setup):
    client, _, _, _, _ = setup
    body = payload()
    client.post('/api/mobile/v1/books/1/conversions', json=body)
    body['target'] = 'MOBI'; body['make_primary'] = False
    response = client.post('/api/mobile/v1/books/1/conversions', json=body)
    assert response.status_code == 409 and response.json['error'] == 'request_id_reused'


def test_existing_pdf_never_submitted_and_pdf_is_primary(setup):
    client, store, _, book, submitted = setup
    book['formats']['PDF'] = '/existing-original.pdf'
    response = client.post('/api/mobile/v1/books/1/conversions', json=payload())
    assert response.status_code == 202 and response.json['status'] == 'completed'
    assert not submitted
    assert client.get('/api/mobile/v1/books/1/conversion').json['preferred_format'] == 'PDF'


def test_preference_only_published_after_success(setup):
    client, store, user, book, _ = setup
    response = client.post('/api/mobile/v1/books/1/conversions', json=payload())
    assert store.preferred(user['id'], book['uuid']) is None
    store.update(response.json['id'], 'failed', 'conversion_failed')
    assert store.preferred(user['id'], book['uuid']) is None
    second = client.post('/api/mobile/v1/books/1/conversions', json=payload())
    store.update(second.json['id'], 'completed')
    assert store.preferred(user['id'], book['uuid']) == 'PDF'
    # A removed/replaced format cannot remain a usable preference.
    assert client.get('/api/mobile/v1/books/1/conversion').json['preferred_format'] is None


def test_owner_isolation_and_library_access_rechecked(setup):
    client, _, user, book, submitted = setup
    response = client.post('/api/mobile/v1/books/1/conversions', json=payload())
    job_id = response.json['id']
    user['id'] = '2'
    assert client.get('/api/mobile/v1/conversions').json['jobs'] == []
    assert client.get('/api/mobile/v1/conversions/'+job_id).status_code == 404
    assert client.post('/api/mobile/v1/books/1/conversions', json=payload()).status_code == 409
    user['id'] = '1'; book['uuid'] = 'replaced-book'
    assert client.get('/api/mobile/v1/conversions').json['jobs'] == []
    assert client.get('/api/mobile/v1/conversions/'+job_id).status_code == 404
    assert len(submitted) == 1


def test_permission_and_anonymous_access(setup):
    client, _, user, _, submitted = setup
    user['can_edit'] = False
    assert not client.get('/api/mobile/v1/books/1/conversion').json['can_convert']
    assert client.post('/api/mobile/v1/books/1/conversions', json=payload()).status_code == 403
    user.clear()
    assert client.get('/api/mobile/v1/conversions').status_code == 401
    assert client.get('/api/mobile/v1/books/1/conversion').status_code == 401
    assert not submitted


@pytest.mark.parametrize('changes', [dict(request_id='bad'), dict(source='../EPUB'),dict(target='../PDF'),dict(target='EXE'),dict(make_primary='true'),dict(target='MOBI',make_primary=True)])
def test_untrusted_payload_rejected(setup, changes):
    client, _, _, _, submitted = setup
    assert client.post('/api/mobile/v1/books/1/conversions', json=payload(**changes)).status_code == 400
    assert not submitted


def test_restart_keeps_request_identity_and_marks_incomplete_job_failed(setup):
    client, store, user, book, _ = setup
    body = payload(); first = client.post('/api/mobile/v1/books/1/conversions', json=body).json
    restarted = module.ConversionStore(store.path, epoch='after-restart')
    job, fresh = restarted.reserve(user['id'], book, body)
    assert not fresh and job['id'] == first['id'] and job['error'] == 'server_restarted'


def test_unavailable_converter_and_error_response_are_private(setup):
    client, _, _, book, submitted = setup
    book['converter_ready'] = False
    response = client.post('/api/mobile/v1/books/1/conversions', json=payload())
    assert response.status_code == 503 and response.headers['Cache-Control'] == 'private, no-store'
    assert not submitted
