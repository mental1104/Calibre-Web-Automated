"""验证正式分类查询、全局开关、权限、原件身份隔离及持久恢复。"""
from pathlib import Path

import pytest
from category_fixture import BookRow, CategoryEnvironment, make_environment


@pytest.fixture
def environment(tmp_path: Path):
    """为每个场景提供独立数据库与权限，结束时关闭 SQL 会话。"""
    value=make_environment(tmp_path)
    yield value
    value.session.close()


class TestLibraryCategories:
    """从真实 HTTP 契约验证四类资料管理，不直接代替 API 写入分类。"""
    def test_reused_book_id_does_not_inherit_category(self, environment: CategoryEnvironment) -> None:
        """复用数字 ID 的新资料拥有新 UUID，不会继承旧原件的归类。"""
        client=environment.app.test_client();headers={'X-CSRFToken':client.get('/api/mobile/v1/libraries').json['csrf_token']}
        client.put('/api/mobile/v1/libraries',json={'enabled':['scores']},headers=headers)
        client.put('/api/mobile/v1/books/1/category',json={'category':'scores'},headers=headers)
        book=environment.session.get(BookRow,1)
        assert book is not None
        book.uuid='22222222-2222-4222-8222-222222222222';environment.session.commit()
        assert client.get('/api/mobile/v1/books/1/category').json['category'] == 'books'
        assert client.get('/api/mobile/v1/libraries/scores/books').json['total'] == 0
        assert client.get('/api/mobile/v1/libraries/books/books').json['total'] == 4

    def test_defaults_global_settings_and_disabled_routes(self, environment: CategoryEnvironment) -> None:
        """默认只启用书库；管理员开关持久化，关闭类别不能用直链绕过。"""
        client=environment.app.test_client()
        first=client.get('/api/mobile/v1/libraries').json
        assert [row['id'] for row in first['categories']] == ['books']
        assert first['categories'][0]['count'] == 4
        assert client.get('/libraries/scores').status_code == 404
        assert client.get('/api/mobile/v1/libraries/scores/books').status_code == 404
        token=first['csrf_token']
        assert client.put('/api/mobile/v1/libraries',json={'enabled':['scores','comics','documents']}).status_code == 400
        result=client.put('/api/mobile/v1/libraries',json={'enabled':['scores','comics','documents']},headers={'X-CSRFToken':token})
        assert result.status_code == 200 and len(result.json['categories']) == 4
        another=environment.app.test_client()
        assert len(another.get('/api/mobile/v1/libraries').json['categories']) == 4
        assert client.get('/').location.endswith('/libraries/books')
        assert client.get('/libraries/scores').status_code == 200

    def test_classification_pagination_search_and_preserved_assignments(self, environment: CategoryEnvironment) -> None:
        """实际 SQL 在分类和权限过滤后计数分页；关闭再开启保留原归类。"""
        client=environment.app.test_client();token=client.get('/api/mobile/v1/libraries').json['csrf_token'];headers={'X-CSRFToken':token}
        client.put('/api/mobile/v1/libraries',json={'enabled':['scores','comics','documents']},headers=headers)
        for book,category in [(2,'scores'),(3,'comics'),(4,'documents')]:
            url=f'/api/mobile/v1/books/{book}/category'
            assert client.put(url,json={'category':category},headers=headers).json['category'] == category
            assert client.put(url,json={'category':category},headers=headers).status_code == 200
        assert client.get('/api/mobile/v1/libraries/books/books').json['total'] == 1
        scores=client.get('/api/mobile/v1/libraries/scores/books?search=Piano&limit=1').json
        assert scores['total'] == 1 and scores['rows'][0]['id'] == 2
        assert client.get('/api/mobile/v1/libraries/scores/books?offset=1').json['rows'] == []
        assert client.get('/api/mobile/v1/libraries/scores/books?search=Comic').json['total'] == 0
        client.put('/api/mobile/v1/libraries',json={'enabled':[]},headers=headers)
        assert client.get('/api/mobile/v1/books/2/category').json['category'] == 'scores'
        assert client.put('/api/mobile/v1/books/1/category',json={'category':'scores'},headers=headers).status_code == 409
        client.put('/api/mobile/v1/libraries',json={'enabled':['scores']},headers=headers)
        assert client.get('/api/mobile/v1/libraries/scores/books').json['total'] == 1
        client.put('/api/mobile/v1/books/2/category',json={'category':'books'},headers=headers)
        assert client.get('/api/mobile/v1/libraries/books/books').json['total'] == 2

    def test_authorization_and_invalid_writes(self, environment: CategoryEnvironment) -> None:
        """只读账号不能归类，编辑者不能修改全局开关，隐藏书目不可见。"""
        client=environment.app.test_client();headers={'X-CSRFToken':client.get('/api/mobile/v1/libraries').json['csrf_token']}
        environment.user.administrator=False;environment.user.editor=False
        assert client.put('/api/mobile/v1/libraries',json={'enabled':['scores']},headers=headers).status_code == 403
        assert client.put('/api/mobile/v1/books/1/category',json={'category':'books'},headers=headers).status_code == 403
        environment.user.editor=True
        assert client.get('/api/mobile/v1/books/5/category').status_code == 404
        for payload in [{},{'category':'unknown'},{'category':'books','owner':2},{'category':True}]:
            assert client.put('/api/mobile/v1/books/1/category',json=payload,headers=headers).status_code == 400
        environment.user.administrator=True
        for payload in [{'enabled':['books','books']},{'enabled':['unknown']},{'enabled':True}]:
            assert client.put('/api/mobile/v1/libraries',json=payload,headers=headers).status_code == 400
        for query in ['offset=-1','offset=invalid','limit=0','limit=101']:
            assert client.get('/api/mobile/v1/libraries/books/books?'+query).status_code == 400
        environment.user.is_authenticated=False
        assert client.get('/api/mobile/v1/libraries').status_code == 401
        assert client.get('/api/mobile/v1/books/1/category').status_code == 401
