"""卡片管理 API：冻结 UUID、复核原权限并逐本返回结果，复用现有书库业务能力。"""
from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime, timezone
from enum import Enum
from pathlib import Path
from uuid import UUID

from flask import Blueprint, Response, current_app, jsonify, request, url_for
from flask_wtf.csrf import generate_csrf


class BookAction(str, Enum):
    """有限的明确目标操作；收藏、阅读和归档均设置目标值，不使用翻转语义。"""
    FAVORITE='favorite'
    UNFAVORITE='unfavorite'
    CATEGORY='category'
    READ='read'
    UNREAD='unread'
    ARCHIVE='archive'
    UNARCHIVE='unarchive'
    SHELF_ADD='shelf_add'
    SHELF_REMOVE='shelf_remove'
    DELETE='delete'


@dataclass(frozen=True)
class BookTarget:
    """用户确认时的书籍身份；复用数字 ID 的新 UUID 不允许继承操作。"""
    id: int
    uuid: UUID


@dataclass(frozen=True)
class BookOperation:
    """边界验证后的批量命令，category 与 shelf_id 只用于对应操作。"""
    action: BookAction
    books: tuple[BookTarget, ...]
    category: str | None = None
    shelf_id: int | None = None

    @classmethod
    def parse(cls, payload: object) -> BookOperation:
        """将外部 payload 转为明确命令；拒绝混合参数、重复 ID 和未确认的删除。"""
        if not isinstance(payload, dict) or not {'action','books'} <= payload.keys():
            raise ValueError('Invalid operation')
        action=BookAction(payload['action'])
        extra={'category'} if action==BookAction.CATEGORY else {'shelf_id'} if action in (BookAction.SHELF_ADD,BookAction.SHELF_REMOVE) else {'confirm_delete'} if action==BookAction.DELETE else set()
        if set(payload) != {'action','books'} | extra:
            raise ValueError('Invalid operation fields')
        values=payload['books']
        if not isinstance(values,list) or not 1 <= len(values) <= 200:
            raise ValueError('Invalid selection size')
        books=[]
        for value in values:
            if not isinstance(value,dict) or set(value) != {'id','uuid'} or type(value['id']) is not int or value['id'] <= 0 or not isinstance(value['uuid'],str):
                raise ValueError('Invalid book identity')
            books.append(BookTarget(value['id'],UUID(value['uuid'])))
        if len({book.id for book in books}) != len(books):
            raise ValueError('Duplicate book identity')
        category=payload.get('category')
        shelf_id=payload.get('shelf_id')
        if action==BookAction.CATEGORY and not isinstance(category,str):
            raise ValueError('Invalid category')
        if action in (BookAction.SHELF_ADD,BookAction.SHELF_REMOVE) and (type(shelf_id) is not int or shelf_id <= 0):
            raise ValueError('Invalid shelf')
        if action==BookAction.DELETE and payload.get('confirm_delete') is not True:
            raise ValueError('Deletion requires confirmation')
        return cls(action,tuple(books),category,shelf_id)


def create_blueprint() -> Blueprint:
    """将卡片管理接入真实账号、Calibre 可见性和既有编辑/阅读/删除实现。"""
    from . import calibre_db, config, db, ub, helper, logger, kobo_sync_status
    from .cw_login import current_user
    from .favorites import FavoriteStore
    from .library_categories import Category, CategoryStore
    from .shelf import check_shelf_edit_permissions, add_to_shelf, remove_from_shelf
    from .editbooks import delete_book_from_table, _queue_duplicate_scan_after_change
    from sqlalchemy import or_

    api=Blueprint('book_management',__name__,url_prefix='/api/mobile/v1/book-management')
    log=logger.create()

    def directory() -> Path:
        """返回现有应用数据库的目录，沿用正式 ub.app_DB_path。"""
        return Path(ub.app_DB_path).parent

    def library() -> str:
        """返回当前书库规范路径，隔离分类和收藏的 UUID 命名空间。"""
        return str(Path(config.config_calibre_dir).resolve())

    def editable() -> bool:
        """判断是否可修改共享元数据；个人收藏与归档不依赖此权限。"""
        return bool(current_user.role_edit() or current_user.role_admin())

    def read_state(identifier: int) -> bool:
        """读取 identifier 的真实阅读状态，同时兼容原有自定义阅读列。"""
        if config.config_read_column:
            book=calibre_db.get_filtered_book(identifier,allow_show_archived=True)
            values=getattr(book,'custom_column_'+str(config.config_read_column),())
            return bool(values and values[0].value)
        row=ub.session.query(ub.ReadBook).filter_by(user_id=current_user.id,book_id=identifier).first()
        return row is not None and row.read_status==ub.ReadBook.STATUS_FINISHED

    @api.app_context_processor
    def available() -> dict[str,bool]:
        """只向具有浏览权限的登录账号提供卡片管理入口。"""
        return {'book_management_available':bool(current_user.is_authenticated and current_user.role_viewer()),
                'book_management_read_state':not config.config_read_column or editable()}

    @api.before_request
    def authenticated() -> tuple[Response,int] | None:
        """所有入口要求真实登录且具有书库浏览权限，匿名请求不泄露书目。"""
        if not current_user.is_authenticated or not current_user.role_viewer():
            return jsonify(error='authentication_required'),401
        return None

    @api.after_request
    def private(response: Response) -> Response:
        """禁止 response 中的账号权限、书架和书籍快照被共享缓存。"""
        response.headers['Cache-Control']='private, no-store'
        return response

    @api.get('')
    def capabilities() -> Response:
        """返回当前可用动作、可编辑普通书架及启用类别，提供新 CSRF 令牌。"""
        from .library_domains import current_domain
        shelves=ub.session.query(ub.Shelf).filter(ub.Shelf.library_domain==current_domain().value).filter(or_((ub.Shelf.is_public==0) & (ub.Shelf.user_id==int(current_user.id)),
            (ub.Shelf.is_public==1) & bool(current_user.role_edit_shelfs()))).order_by(ub.Shelf.name,ub.Shelf.id).all()
        return jsonify(can_edit=editable(),can_delete=bool(current_user.role_delete_books()),
            can_download=bool(current_user.role_download()),can_read_state=not config.config_read_column or editable(),
            categories=[dict(id=value.value,title=value.title) for value in CategoryStore(directory()/'library-categories-v1.sqlite').enabled()],
            shelves=[dict(id=shelf.id,title=shelf.name) for shelf in shelves],
            csrf_token=generate_csrf() if 'csrf' in current_app.extensions else None)

    @api.post('/preview')
    def preview() -> Response | tuple[Response,int]:
        """读取当前已加载书籍的可见快照与实际阅读/下载入口，不修改书库。"""
        payload=request.get_json(silent=True)
        if not isinstance(payload,dict) or set(payload) != {'ids'}:
            return jsonify(error='invalid_selection'),400
        ids=payload['ids']
        if not isinstance(ids,list) or not 1 <= len(ids) <= 200 or any(type(value) is not int or value <= 0 for value in ids) or len(set(ids)) != len(ids):
            return jsonify(error='invalid_selection'),400
        books=[];missing=[]
        favorites=set(FavoriteStore(directory()/'favorites-v1.sqlite').books(current_user.id,library()))
        for identifier in ids:
            book=calibre_db.get_filtered_book(identifier,allow_show_archived=True)
            if book is None:
                missing.append(identifier);continue
            readable=set(helper.check_read_formats(book))
            archived=ub.session.query(ub.ArchivedBook).filter_by(user_id=current_user.id,book_id=book.id).first()
            books.append(dict(id=book.id,uuid=book.uuid,title=book.title,favorite=book.uuid in favorites,
                read=read_state(book.id),archived=bool(archived and archived.is_archived),
                detail_url=url_for('web.show_book',book_id=book.id),
                edit_url=url_for('edit-book.show_edit_book',book_id=book.id) if editable() else None,
                formats=[dict(name=value.format,
                    read_url=url_for('web.read_book',book_id=book.id,book_format=value.format.lower()) if value.format.lower() in readable else None,
                    download_url=url_for('web.download_link',book_id=book.id,book_format=value.format.lower()) if current_user.role_download() else None) for value in book.data]))
        return jsonify(books=books,missing=missing)

    def apply_one(operation: BookOperation, target: BookTarget) -> str | None:
        """对已复核的 target 执行 operation；返回错误码，成功返回 None。"""
        action=operation.action
        if action in (BookAction.FAVORITE,BookAction.UNFAVORITE):
            FavoriteStore(directory()/'favorites-v1.sqlite').set(current_user.id,library(),str(target.uuid),action==BookAction.FAVORITE)
        elif action==BookAction.CATEGORY:
            CategoryStore(directory()/'library-categories-v1.sqlite').assign(library(),str(target.uuid),Category(operation.category))
            from .library_domains import invalidate_shelves
            invalidate_shelves(target.id)
        elif action in (BookAction.READ,BookAction.UNREAD):
            # 原 helper 新建记录时默认已读；先建未读基线，使首次设为未读也正确且可重试。
            if not config.config_read_column and ub.session.query(ub.ReadBook).filter_by(user_id=current_user.id,book_id=target.id).first() is None:
                ub.session.add(ub.ReadBook(user_id=current_user.id,book_id=target.id,read_status=ub.ReadBook.STATUS_UNREAD));ub.session.flush()
            if helper.edit_book_read_status(target.id,action==BookAction.READ):
                return 'read_state_failed'
            if read_state(target.id) != (action==BookAction.READ):
                return 'read_state_failed'
        elif action in (BookAction.ARCHIVE,BookAction.UNARCHIVE):
            # 原翻转入口不能幂等取消归档；这里明确设置状态，继续执行原 Kobo 清理。
            row=ub.session.query(ub.ArchivedBook).filter_by(user_id=current_user.id,book_id=target.id).first()
            if row is None:
                row=ub.ArchivedBook(user_id=current_user.id,book_id=target.id)
            row.is_archived=action==BookAction.ARCHIVE;row.last_modified=datetime.now(timezone.utc)
            ub.session.merge(row);ub.session.commit()
            if row.is_archived:
                kobo_sync_status.remove_synced_book(target.id)
        elif action in (BookAction.SHELF_ADD,BookAction.SHELF_REMOVE):
            exists=ub.session.query(ub.BookShelf).filter_by(shelf=operation.shelf_id,book_id=target.id).first() is not None
            desired=action==BookAction.SHELF_ADD
            if exists != desired:
                (add_to_shelf if desired else remove_from_shelf)(operation.shelf_id,target.id)
            actual=ub.session.query(ub.BookShelf).filter_by(shelf=operation.shelf_id,book_id=target.id).first() is not None
            if actual != desired:
                return 'shelf_update_failed'
        elif action==BookAction.DELETE:
            delete_book_from_table(target.id,'',True)
            if calibre_db.get_book(target.id) is not None:
                return 'delete_not_confirmed'
        return None

    @api.post('/execute')
    def execute() -> Response | tuple[Response,int]:
        """先复核全组选中身份及权限，再逐本执行；结果不明的删除停止后续处理。"""
        try:
            operation=BookOperation.parse(request.get_json(silent=True))
        except (ValueError,TypeError,AttributeError):
            return jsonify(error='invalid_operation'),400
        action=operation.action
        if action==BookAction.CATEGORY and not editable():
            return jsonify(error='edit_permission_required'),403
        if action in (BookAction.READ,BookAction.UNREAD) and config.config_read_column and not editable():
            return jsonify(error='edit_permission_required'),403
        if action==BookAction.DELETE and not current_user.role_delete_books():
            return jsonify(error='delete_permission_required'),403
        if action==BookAction.CATEGORY:
            try:
                category=Category(operation.category)
            except ValueError:
                return jsonify(error='invalid_category'),400
            if category not in CategoryStore(directory()/'library-categories-v1.sqlite').enabled():
                return jsonify(error='category_disabled'),409
        if action in (BookAction.SHELF_ADD,BookAction.SHELF_REMOVE):
            shelf=ub.session.query(ub.Shelf).filter(ub.Shelf.id==operation.shelf_id).first()
            from .library_domains import current_domain
            if shelf is None or shelf.library_domain != current_domain().value or not check_shelf_edit_permissions(shelf):
                return jsonify(error='shelf_permission_required'),403
        for target in operation.books:
            book=calibre_db.get_filtered_book(target.id,allow_show_archived=True)
            if book is None or UUID(book.uuid) != target.uuid:
                return jsonify(error='selection_changed',book_id=target.id),409
        results=[];deleted=[];stopped=False
        for target in operation.books:
            error='not_attempted' if stopped else None
            if not stopped:
                try:
                    error=apply_one(operation,target)
                except Exception:
                    ub.session.rollback();calibre_db.session.rollback()
                    log.exception('Book management operation failed: action=%s book_id=%s',action.value,target.id)
                    error='operation_unconfirmed'
            results.append(dict(id=target.id,uuid=str(target.uuid),success=error is None,error=error))
            if action==BookAction.DELETE:
                if error is None:deleted.append(target.id)
                else:stopped=True
        if deleted:
            _queue_duplicate_scan_after_change(deleted)
        return jsonify(results=results)

    return api
