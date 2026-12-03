"""服务端统一控制四类资料入口；分类独立于文件格式和 Calibre 原件。"""
from __future__ import annotations

import sqlite3
from collections.abc import Callable
from contextlib import closing
from dataclasses import asdict, dataclass
from enum import Enum
from pathlib import Path

from flask import Blueprint, Response, abort, current_app, jsonify, redirect, request, url_for
from flask_wtf.csrf import generate_csrf


class Category(str, Enum):
    """稳定分类标识；书库始终启用，其余三类初始关闭。"""
    BOOKS = 'books'
    SCORES = 'scores'
    COMICS = 'comics'
    DOCUMENTS = 'documents'

    @property
    def title(self) -> str:
        """返回 Web 显示名称，原生客户端使用同一标识本地化。"""
        return {self.BOOKS:'书库', self.SCORES:'曲谱', self.COMICS:'漫画', self.DOCUMENTS:'文档'}[self]


@dataclass(frozen=True)
class CategoryAccess:
    """当前请求的权限快照；分类变更共享于书库，编辑权限沿用原账号。"""
    viewer: bool
    editor: bool
    administrator: bool


@dataclass(frozen=True)
class CategoryBook:
    """分页接口的固定书目摘要，不包含服务端路径或账号凭据。"""
    id: int
    uuid: str
    title: str
    authors: str
    series: str | None
    series_index: str | None


@dataclass(frozen=True)
class CategoryPage:
    """先分类和权限过滤再分页，total 与搜索结果保持一致。"""
    total: int
    totalNotFiltered: int
    rows: tuple[CategoryBook, ...]


class CategoryStore:
    """单独 SQLite 保存全局开关和资料分类，不修改 metadata.db。"""
    def __init__(self, path: Path) -> None:
        """初始化 path 的表结构；未写入的可选分类保持关闭。"""
        self.path = path
        with closing(sqlite3.connect(path, timeout=10)) as connection:
            with connection:
                connection.execute('CREATE TABLE IF NOT EXISTS category_settings (category TEXT PRIMARY KEY, enabled INTEGER NOT NULL)')
                connection.execute('CREATE TABLE IF NOT EXISTS book_categories (library TEXT NOT NULL, book TEXT NOT NULL, category TEXT NOT NULL, PRIMARY KEY(library,book))')

    def enabled(self) -> tuple[Category, ...]:
        """返回启用的固定分类，书库始终第一项。"""
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            active = {Category(row[0]) for row in connection.execute('SELECT category FROM category_settings WHERE enabled=1')}
        return tuple(category for category in Category if category == Category.BOOKS or category in active)

    def set_enabled(self, categories: tuple[Category, ...]) -> None:
        """原子设置 categories 可选开关；关闭入口不删除分类或电子书。"""
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            with connection:
                connection.executemany('INSERT OR REPLACE INTO category_settings VALUES(?,?)',
                    [(category.value, int(category in categories)) for category in Category if category != Category.BOOKS])

    def assignments(self, library: str) -> dict[str, Category]:
        """读取 library 下的显式分类；未分类的 UUID 隐式属于书库。"""
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            return {row[0]:Category(row[1]) for row in connection.execute('SELECT book,category FROM book_categories WHERE library=?', (library,))}

    def assign(self, library: str, book: str, category: Category) -> None:
        """把 library 中的 book UUID 归入 category；书库使用隐式默认值。"""
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            with connection:
                if category == Category.BOOKS:
                    connection.execute('DELETE FROM book_categories WHERE library=? AND book=?', (library,book))
                else:
                    connection.execute('INSERT OR REPLACE INTO book_categories VALUES(?,?,?)', (library,book,category.value))


def build_blueprint(access: Callable[[], CategoryAccess], resolve: Callable[[int], str | None],
                    listing: Callable[[Category, str, int, int], CategoryPage],
                    database: Callable[[], Path], library: Callable[[], str],
                    on_move: Callable[[int], None] | None = None) -> Blueprint:
    """构造权限受控 API；回调提供权限、可见书目、分页、存储及身份，on_move 在归类后清理跨域关联。"""
    api = Blueprint('library_categories', __name__)

    @api.after_request
    def private(response: Response) -> Response:
        """将 response 标为账号私有，避免跨账号缓存目录和开关权限。"""
        response.headers['Cache-Control'] = 'private, no-store'
        return response

    @api.route('/api/mobile/v1/libraries', methods=['GET','PUT'])
    def configuration() -> Response | tuple[Response, int]:
        """读取全平台能力；仅管理员可修改可选分类，返回已持久化后的配置。"""
        permission = access()
        if not permission.viewer:
            return jsonify(error='authentication_required'), 401
        store = CategoryStore(database())
        if request.method == 'PUT':
            if not permission.administrator:
                return jsonify(error='administrator_required'), 403
            payload = request.get_json(silent=True)
            if not isinstance(payload, dict) or set(payload) != {'enabled'} or not isinstance(payload['enabled'], list):
                return jsonify(error='invalid_categories'), 400
            try:
                selected = tuple(Category(value) for value in payload['enabled'])
                if len(set(selected)) != len(selected):
                    raise ValueError('Duplicate categories')
            except (ValueError, TypeError):
                return jsonify(error='invalid_categories'), 400
            store.set_enabled(selected)
        return jsonify(categories=[dict(id=category.value, title=category.title,
                            count=listing(category, '', 0, 1).total) for category in store.enabled()],
                       can_edit=permission.editor, can_admin=permission.administrator,
                       csrf_token=generate_csrf() if 'csrf' in current_app.extensions else None)

    @api.get('/api/mobile/v1/libraries/<category>/books')
    def books(category: str) -> Response | tuple[Response, int]:
        """按 category 读取当前账号可见的一页资料；关闭或未知类别返回 404。"""
        if not access().viewer:
            return jsonify(error='authentication_required'), 401
        try:
            selected = Category(category)
            offset, limit = int(request.args.get('offset',0)), int(request.args.get('limit',30))
            if offset < 0 or not 1 <= limit <= 100:
                raise ValueError('Invalid pagination')
        except ValueError:
            return jsonify(error='invalid_category_or_pagination'), 400
        if selected not in CategoryStore(database()).enabled():
            return jsonify(error='category_disabled'), 404
        return jsonify(asdict(listing(selected, request.args.get('search','').strip(), offset, limit)))

    @api.route('/api/mobile/v1/books/<int:book_id>/category', methods=['GET','PUT'])
    def assignment(book_id: int) -> Response | tuple[Response, int]:
        """读取或修改 book_id 的共享分类；先核对原书库可见性，写入还需编辑权限。"""
        permission = access()
        if not permission.viewer:
            return jsonify(error='authentication_required'), 401
        book = resolve(book_id)
        if book is None:
            return jsonify(error='book_not_found'), 404
        store, scope = CategoryStore(database()), library()
        if request.method == 'PUT':
            if not permission.editor:
                return jsonify(error='editor_required'), 403
            payload = request.get_json(silent=True)
            try:
                if not isinstance(payload, dict) or set(payload) != {'category'}:
                    raise ValueError('Invalid category')
                selected = Category(payload['category'])
            except (ValueError, TypeError):
                return jsonify(error='invalid_category'), 400
            if selected not in store.enabled():
                return jsonify(error='category_disabled'), 409
            store.assign(scope, book, selected)
            if on_move is not None:
                on_move(book_id)
        return jsonify(book_id=book_id, category=store.assignments(scope).get(book,Category.BOOKS).value,
                       can_edit=permission.editor)

    return api


def create_blueprint(on_move: Callable[[int], None] | None = None) -> Blueprint:
    """接入正式 Calibre；on_move 可替换跨域关联清理，默认使用真实书架清理路径。"""
    from . import calibre_db, config, db, ub
    from .cw_login import current_user
    from .render_template import render_title_template
    from sqlalchemy import or_

    def database() -> Path:
        """返回应用配置目录里的分类数据库，不使用正式 metadata.db。"""
        return Path(ub.app_DB_path).parent / 'library-categories-v1.sqlite'

    def library() -> str:
        """以当前书库规范路径隔离不同 Calibre 库的分类。"""
        return str(Path(config.config_calibre_dir).resolve())

    def access() -> CategoryAccess:
        """读取当前账号既有权限，禁用匿名用户的分类管理接口。"""
        authenticated = bool(current_user.is_authenticated)
        return CategoryAccess(authenticated and current_user.role_viewer(),
                              authenticated and (current_user.role_edit() or current_user.role_admin()),
                              authenticated and current_user.role_admin())

    def listing(category: Category, search: str, offset: int, limit: int) -> CategoryPage:
        """按 category、search 和账号权限过滤，按请求排序（默认最近阅读）返回 offset/limit 分页。"""
        from .book_access import recent_read_order
        assignments = CategoryStore(database()).assignments(library())
        query = calibre_db.session.query(db.Books).filter(calibre_db.common_filters())
        ids = [book for book, value in assignments.items() if value == category]
        query = query.filter(~db.Books.uuid.in_(tuple(assignments)) if category == Category.BOOKS else db.Books.uuid.in_(ids))
        total = query.count()
        if search:
            pattern = '%' + search.replace('\\','\\\\').replace('%','\\%').replace('_','\\_') + '%'
            query = query.filter(or_(db.Books.title.ilike(pattern,escape='\\'), db.Books.authors.any(db.Authors.name.ilike(pattern,escape='\\'))))
        count = query.count()
        ordering = request.args.get('sort', 'recentread')
        order = ([db.Books.sort, db.Books.id] if ordering == 'title' else
                 [db.Books.timestamp.desc(), db.Books.id.desc()] if ordering == 'new' else recent_read_order())
        rows = query.order_by(*order).offset(offset).limit(limit).all()
        return CategoryPage(count,total,tuple(CategoryBook(book.id,book.uuid,book.title,
            ', '.join(author.name.replace('|',',') for author in book.authors),
            book.series[0].name if book.series else None,str(book.series_index) if book.series_index is not None else None) for book in rows))

    from .library_domains import invalidate_shelves
    api = build_blueprint(access, lambda book_id:getattr(calibre_db.get_filtered_book(book_id),'uuid',None), listing,database,library,on_move or invalidate_shelves)

    @api.app_context_processor
    def navigation() -> dict[str, tuple[Category, ...]]:
        """向所有 Web 页面注入已启用分类；不向匿名页面暴露资料计数。"""
        return {'library_categories':CategoryStore(database()).enabled() if access().viewer else ()}

    @api.before_app_request
    def home() -> Response | None:
        """认证用户的书库首页使用分类入口；其余既有路由保持可用。"""
        if request.endpoint == 'web.index' and access().viewer:
            from .library_domains import current_domain
            return redirect(url_for('library_categories.page',category=current_domain().value))
        return None

    @api.get('/libraries/<category>')
    def page(category: str) -> str:
        """展示 category 的搜索分页；后台关闭的分类无法通过直接 URL 打开。"""
        if not access().viewer:
            abort(401)
        try:
            selected = Category(category)
        except ValueError:
            abort(404)
        if selected not in CategoryStore(database()).enabled():
            abort(404)
        return render_title_template('library_categories.html',title=selected.title,page='library_categories',
                                     category=selected,category_admin=access().administrator)

    return api
