"""Exercise the real Flask contract and durable per-account storage."""
import sys
import types
from pathlib import Path
from flask import Flask
import pytest

pkg = types.ModuleType('favorites_test_cps')
pkg.__path__ = [str(Path(__file__).parents[1] / 'cps')]
sys.modules[pkg.__name__] = pkg
from favorites_test_cps.favorites import build_blueprint, FavoriteStore

@pytest.fixture
def setup(tmp_path):
    user = ['1']; library = ['library-a']; books = {1: 'uuid-a', 2: 'uuid-b'}
    app = Flask(__name__)
    def listing(ids, search, offset, limit):
        rows = [dict(id=k, uuid=v, title=v, authors='Author', series=None, series_index=None)
                for k, v in books.items() if v in ids and search in v]
        return dict(total=len(rows), totalNotFiltered=len(ids), rows=rows[offset:offset+limit])
    path = tmp_path / 'favorites.sqlite'
    app.register_blueprint(build_blueprint(lambda: user[0], books.get, listing, lambda: path, lambda: library[0]))
    return app.test_client(), user, library, books, path


def test_add_retry_remove_persistence_and_pagination(setup):
    client, _, _, _, path = setup
    url = '/api/mobile/v1/books/1/favorite'
    assert client.get(url).json['favorite'] is False
    for _ in range(2):
        assert client.put(url, json={'favorite': True}).json['favorite'] is True
    assert FavoriteStore(path).books('1', 'library-a') == ['uuid-a']
    client.put('/api/mobile/v1/books/2/favorite', json={'favorite': True})
    page = client.get('/api/mobile/v1/favorites?offset=1&limit=1').json
    assert page['total'] == 2 and page['rows'][0]['id'] == 2
    assert client.get('/api/mobile/v1/favorites?search=uuid-a').json['total'] == 1
    assert client.get(url).headers['Cache-Control'] == 'private, no-store'
    for _ in range(2):
        assert client.put(url, json={'favorite': False}).json['favorite'] is False


def test_account_library_visibility_and_reused_book_id(setup):
    client, user, library, books, _ = setup
    url = '/api/mobile/v1/books/1/favorite'
    client.put(url, json={'favorite': True})
    user[0] = '2'; assert client.get(url).json['favorite'] is False
    user[0] = '1'; library[0] = 'library-b'; assert client.get(url).json['favorite'] is False
    library[0] = 'library-a'; books[1] = 'replacement-uuid'
    assert client.get(url).json['favorite'] is False
    assert client.get('/api/mobile/v1/favorites').json['rows'] == []
    del books[1]; assert client.put(url, json={'favorite': True}).status_code == 404
    user[0] = None
    assert client.get(url).status_code == 401
    assert client.get('/api/mobile/v1/favorites').status_code == 401


def test_offline_write_cannot_target_a_reused_numeric_id(setup):
    client,_,_,books,path=setup
    url='/api/mobile/v1/books/1/favorite'
    assert client.put(url,json={'favorite':True,'book_uuid':'uuid-a'}).status_code==200
    books[1]='replacement'
    assert client.put(url,json={'favorite':True,'book_uuid':'uuid-a'}).status_code==409
    assert client.get(url).json['favorite'] is False


@pytest.mark.parametrize('body', [None, {}, {'favorite': 'true'}, {'favorite': 1}, {'favorite': True, 'owner': 2}])
def test_invalid_write_does_not_change_state(setup, body):
    client, *_ = setup
    url = '/api/mobile/v1/books/1/favorite'
    assert client.put(url, json=body).status_code == 400
    assert client.get(url).json['favorite'] is False


@pytest.mark.parametrize('query', ['offset=-1', 'limit=0', 'limit=101', 'offset=bad'])
def test_invalid_pagination(setup, query):
    assert setup[0].get('/api/mobile/v1/favorites?' + query).status_code == 400


def test_global_csrf_protection_rejects_missing_token(tmp_path):
    from flask_wtf import CSRFProtect
    from flask_wtf.csrf import generate_csrf
    app = Flask(__name__); app.secret_key = 'fixture-only'
    CSRFProtect(app)
    app.register_blueprint(build_blueprint(lambda: '1', lambda _: 'uuid', lambda *args: {}, lambda: tmp_path/'csrf.sqlite', lambda: 'lib'))
    @app.get('/token')
    def token():
        return generate_csrf()
    client = app.test_client(); url = '/api/mobile/v1/books/1/favorite'
    assert client.put(url, json={'favorite': True}).status_code == 400
    token = client.get('/token').text
    assert client.put(url, json={'favorite': True}, headers={'X-CSRFToken': token}).status_code == 200
