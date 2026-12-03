"""完整应用管理验收使用的合成账号与普通书架，不读取或修改正式账号库。"""
from sqlalchemy.orm import Session
from contextlib import closing
from pathlib import Path
from uuid import UUID
import sqlite3
from flask import Response, jsonify, request


def prepare_accounts(session: Session) -> None:
    """在已核对的隔离 session 中创建只读、编辑及删除专用账号，并准备可见性边界。"""
    from werkzeug.security import generate_password_hash
    from cps import ub, constants

    for name,role in [('management-viewer',constants.ROLE_VIEWER|constants.ROLE_DOWNLOAD),
                      ('management-editor',constants.ROLE_VIEWER|constants.ROLE_EDIT|constants.ROLE_DOWNLOAD),
                      ('management-deleter',constants.ROLE_VIEWER|constants.ROLE_DELETE_BOOKS)]:
        if session.query(ub.User).filter_by(name=name).first() is None:
            session.add(ub.User(name=name,email=name+'@example.invalid',password=generate_password_hash('fixture-password'),
                                role=role,denied_tags='Hidden' if name=='management-viewer' else ''))
    session.commit()
    from cps import app
    from cps.cw_login import current_user

    @app.post('/fixture/favorite-fault')
    def favorite_fault() -> Response | tuple[Response,int]:
        """仅允许合成管理员注入一项收藏写入故障，验证真实部分成功与恢复。"""
        if not current_user.is_authenticated or current_user.name != 'category-smoke-admin':
            return jsonify(error='fixture_admin_required'),403
        payload=request.get_json()
        with closing(sqlite3.connect(Path('/config/favorites-v1.sqlite'))) as connection:
            with connection:
                connection.execute('DROP TRIGGER IF EXISTS fixture_favorite_failure')
                if payload.get('book'):
                    identity=str(UUID(payload['book']))
                    connection.execute("CREATE TRIGGER fixture_favorite_failure BEFORE INSERT ON favorites WHEN NEW.book='"+identity+"' BEGIN SELECT RAISE(FAIL,'Fixture favorite failure'); END")
        return jsonify(ready=True)
    admin=session.query(ub.User).filter_by(name='category-smoke-admin').one()
    viewer=session.query(ub.User).filter_by(name='management-viewer').one()
    editor=session.query(ub.User).filter_by(name='management-editor').one()
    for name,owner,public in [('Fixture shelf',admin.id,0),('Viewer shelf',viewer.id,0),('Editor private',editor.id,0),('Public shared',admin.id,1)]:
        if session.query(ub.Shelf).filter_by(name=name).first() is None:
            session.add(ub.Shelf(name=name,user_id=owner,is_public=public))
    session.commit()
