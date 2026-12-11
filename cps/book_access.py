"""记录书籍访问，并为书库查询提供按用户隔离的最近阅读排序。"""
from datetime import datetime, timezone
from pathlib import Path

from sqlalchemy import func, select
from sqlalchemy.dialects.sqlite import insert
from sqlalchemy.sql.elements import ColumnElement

from . import config, db, ub
from .cw_login import current_user


def record_access(book_uuid: str) -> None:
    """为当前登录用户提交 book_uuid 的服务端 UTC 访问时间；匿名访问不写入。"""
    if not current_user.is_authenticated:
        return
    statement = insert(ub.BookAccess).values(
        user_id=int(current_user.id), library=str(Path(config.config_calibre_dir).resolve()),
        book_uuid=book_uuid, accessed_at=datetime.now(timezone.utc))
    # 原子更新避免多个标签页首次访问同一本书时产生重复记录。
    statement = statement.on_conflict_do_update(
        index_elements=['user_id', 'library', 'book_uuid'],
        set_={'accessed_at': statement.excluded.accessed_at})
    with ub.session.get_bind().begin() as connection:
        connection.execute(statement)


def last_access(book_uuid: str) -> float | None:
    """读取当前账号对 book_uuid 的访问时间，返回 UTC 秒数；从未访问时返回 None。"""
    timestamp = (ub.session.query(ub.BookAccess.accessed_at)
                 .filter(ub.BookAccess.user_id == int(current_user.id),
                         ub.BookAccess.library == str(Path(config.config_calibre_dir).resolve()),
                         ub.BookAccess.book_uuid == book_uuid).scalar())
    return timestamp.replace(tzinfo=timezone.utc).timestamp() if timestamp is not None else None


def recent_read_order() -> list[ColumnElement]:
    """返回当前账号的最近阅读降序；未访问资料置后，再按入库时间和 ID 稳定排序。"""
    latest = (select(ub.BookAccess.accessed_at)
              .where(ub.BookAccess.user_id == int(current_user.id),
                     ub.BookAccess.library == str(Path(config.config_calibre_dir).resolve()),
                     ub.BookAccess.book_uuid == db.Books.uuid)
              .correlate(db.Books).scalar_subquery())
    return [latest.desc(), db.Books.timestamp.desc(), db.Books.id.desc()]


def access_revision() -> str | None:
    """返回当前账号和书库的最新访问版本；未访问时为 None，供各设备检测排序变化。"""
    latest = (ub.session.query(func.max(ub.BookAccess.accessed_at))
              .filter(ub.BookAccess.user_id == int(current_user.id),
                      ub.BookAccess.library == str(Path(config.config_calibre_dir).resolve())).scalar())
    return latest.isoformat() if latest is not None else None
