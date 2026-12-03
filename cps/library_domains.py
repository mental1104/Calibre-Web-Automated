"""四类资料的请求域、书架归属与查询边界；原始格式仍由同一 Calibre 存储维护。"""
from __future__ import annotations

from pathlib import Path
from flask import Blueprint, abort, g, has_request_context, request
from sqlalchemy import true
from sqlalchemy.engine import Engine
from sqlalchemy.sql.elements import ColumnElement

from .library_categories import Category, CategoryStore


def migrate_shelf_domains(engine: Engine) -> None:
    """在 engine 的应用库原子迁移书架域；已有记录归属 books，保留所有主键和关联。

    旧魔法书架唯一约束不含域，必须重建该表才能允许四域使用相同名称。
    迁移只在 SQLite 外键检查关闭的既有应用连接上执行，否则拒绝继续。
    """
    with engine.begin() as connection:
        # SQLite 的 DDL 不会自行开启事务；显式开始以保证重建中途失败可以完整回滚。
        connection.exec_driver_sql('BEGIN IMMEDIATE')
        for table in ('shelf', 'magic_shelf'):
            columns={row[1] for row in connection.exec_driver_sql('PRAGMA table_info('+table+')')}
            if 'library_domain' not in columns:
                connection.exec_driver_sql('ALTER TABLE '+table+" ADD COLUMN library_domain VARCHAR NOT NULL DEFAULT 'books'")
        definition=connection.exec_driver_sql("SELECT sql FROM sqlite_master WHERE type='table' AND name='magic_shelf'").scalar()
        if definition and 'unique_user_system_shelf_name' in definition:
            if connection.exec_driver_sql('PRAGMA foreign_keys').scalar():
                raise RuntimeError('Shelf migration requires an offline connection with foreign keys disabled')
            connection.exec_driver_sql('''CREATE TABLE magic_shelf_domain_migration (
                id INTEGER NOT NULL PRIMARY KEY, uuid VARCHAR, name VARCHAR,
                is_public INTEGER, is_system BOOLEAN, user_id INTEGER REFERENCES user(id),
                icon VARCHAR, rules JSON, kobo_sync BOOLEAN, created DATETIME, last_modified DATETIME,
                library_domain VARCHAR NOT NULL DEFAULT 'books',
                CONSTRAINT unique_user_domain_system_shelf_name UNIQUE(user_id, library_domain, name, is_system))''')
            names='id,uuid,name,is_public,is_system,user_id,icon,rules,kobo_sync,created,last_modified,library_domain'
            connection.exec_driver_sql('INSERT INTO magic_shelf_domain_migration ('+names+') SELECT '+names+' FROM magic_shelf')
            connection.exec_driver_sql('DROP TABLE magic_shelf')
            connection.exec_driver_sql('ALTER TABLE magic_shelf_domain_migration RENAME TO magic_shelf')
            # 旧缓存没有域边界；首次运行必须重新计算，关联书架 ID 保持不变。
            connection.exec_driver_sql('DELETE FROM magic_shelf_cache')


def assignments() -> dict[str, Category]:
    """返回当前物理书库的 UUID 域映射；未记录的资料隐式属于 books。"""
    from . import config, ub
    store=CategoryStore(Path(ub.app_DB_path).parent/'library-categories-v1.sqlite')
    return store.assignments(str(Path(config.config_calibre_dir).resolve()))


def book_domain(identifier: int) -> Category:
    """返回 identifier 的真实域；不存在的书由调用方按原权限路径处理。"""
    from . import calibre_db, db
    book=calibre_db.session.query(db.Books.uuid).filter(db.Books.id==identifier).first()
    return assignments().get(book[0],Category.BOOKS) if book else Category.BOOKS


def current_domain() -> Category:
    """从显式 library 参数／请求头或目标实体推导域；不使用会串扰多标签页的会话状态。"""
    if not has_request_context():
        return Category.BOOKS
    explicit=request.args.get('library') or request.headers.get('X-Library-Domain')
    if explicit:
        try:
            return Category(explicit)
        except ValueError:
            abort(400)
    values=request.view_args or {}
    if 'category' in values and request.blueprint=='library_categories':
        try:
            return Category(values['category'])
        except ValueError:
            abort(404)
    if 'shelf_id' in values:
        from . import ub
        model=ub.Shelf if request.blueprint=='shelf' else ub.MagicShelf
        shelf=ub.session.query(model).filter(model.id==values['shelf_id']).first()
        if shelf:
            return Category(shelf.library_domain)
    if request.endpoint=='opds.feed_shelf' and 'book_id' in values:
        from . import ub
        shelf=ub.session.query(ub.Shelf).filter(ub.Shelf.id==values['book_id']).first()
        return Category(shelf.library_domain) if shelf else Category.BOOKS
    # books_list 的 book_id 是作者、标签等聚合项 ID，不代表某一本资料。
    if 'book_id' in values and request.endpoint!='web.books_list' and str(values['book_id']).isdigit() and int(values['book_id'])>0:
        return book_domain(int(values['book_id']))
    return Category.BOOKS


def book_filter(domain: Category | None = None) -> ColumnElement[bool]:
    """生成 domain 的 UUID 条件；默认使用请求域，非请求后台工作保持原有全库行为。"""
    from . import db
    if domain is None and not has_request_context():
        return true()
    selected=domain if domain is not None else current_domain()
    mapped=assignments()
    return (~db.Books.uuid.in_(tuple(mapped)) if selected==Category.BOOKS else
            db.Books.uuid.in_(tuple(book for book,value in mapped.items() if value==selected)))


def invalidate_shelves(identifier: int) -> None:
    """资料 identifier 跨域后清理不兼容普通书架关联与魔法缓存，不改变阅读或批注数据。"""
    from . import ub
    from flask import session
    domain=book_domain(identifier).value
    foreign=[row.id for row in ub.session.query(ub.Shelf.id).filter(ub.Shelf.library_domain!=domain)]
    if foreign:
        ub.session.query(ub.BookShelf).filter(ub.BookShelf.book_id==identifier,ub.BookShelf.shelf.in_(foreign)).delete(synchronize_session=False)
    ub.session.query(ub.MagicShelfCache).delete()
    ub.session.commit()
    session.pop('magic_shelf_counts',None)


def create_blueprint() -> Blueprint:
    """注册域校验、模板上下文及链接传播；权限校验仍由各业务入口执行。"""
    from . import ub
    api=Blueprint('library_domains',__name__)

    @api.before_app_request
    def boundary() -> None:
        """拒绝显式域与书架实体不一致的访问，避免用直接 URL 绕过侧栏分域。"""
        if request.endpoint is None or request.endpoint=='static':
            return
        domain=current_domain()
        from . import ub
        if domain not in CategoryStore(Path(ub.app_DB_path).parent/'library-categories-v1.sqlite').enabled():
            abort(404)
        g.library_domain=domain
        values=request.view_args or {}
        if 'shelf_id' in values and (request.blueprint=='shelf' or request.endpoint.startswith(('web.','opds.')) and 'magic_shelf' in request.endpoint):
            model=ub.Shelf if request.blueprint=='shelf' else ub.MagicShelf
            shelf=ub.session.query(model).filter(model.id==values['shelf_id']).first()
            if shelf and shelf.library_domain!=domain.value:
                abort(404)

    @api.app_context_processor
    def navigation() -> dict[str, Category]:
        """按当前域过滤魔法书架侧栏；普通书架在自身查询处过滤。"""
        domain=current_domain()
        g.magic_shelves_access=[shelf for shelf in getattr(g,'magic_shelves_access',()) if shelf.library_domain==domain.value]
        from .magic_shelf import get_book_count_for_magic_shelf
        for shelf in g.magic_shelves_access:
            shelf.book_count=get_book_count_for_magic_shelf(shelf.id)
        return {'active_library':domain}

    @api.app_url_defaults
    def links(endpoint: str, values: dict[str, object]) -> None:
        """为 endpoint 的 values 传播显式域，独立栏目和实体书籍链接仍自行确定目标域。"""
        if not has_request_context() or 'library' in values:
            return
        if endpoint.startswith(('shelf.','favorites.','search.','opds.')) or endpoint.startswith('web.') and endpoint not in ('web.login','web.logout'):
            # 书籍可以跨栏目移动；实体 URL 由实际归属确定，避免模板占位 ID=0 造成错误域。
            if 'book_id' in values and endpoint!='web.books_list':
                return
            values['library']=current_domain().value

    return api
