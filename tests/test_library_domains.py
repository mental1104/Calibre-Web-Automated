"""对实际 SQLite 迁移验证既有书架关联、跨域同名和失败回滚。"""
from pathlib import Path
import sys
import types

import pytest
from sqlalchemy import create_engine
from sqlalchemy.engine import Engine
from sqlalchemy.exc import IntegrityError

package=types.ModuleType('domain_contract_cps')
package.__path__=[str(Path(__file__).resolve().parents[1]/'cps')]
sys.modules[package.__name__]=package
from domain_contract_cps.library_domains import migrate_shelf_domains


def legacy_database(path: Path) -> Engine:
    """在 path 建立旧版最小关系库，返回保留真实唯一约束和关联数据的引擎。"""
    engine=create_engine('sqlite:///'+str(path))
    with engine.begin() as connection:
        connection.exec_driver_sql('CREATE TABLE user (id INTEGER PRIMARY KEY)')
        connection.exec_driver_sql('INSERT INTO user VALUES (1)')
        connection.exec_driver_sql('CREATE TABLE shelf (id INTEGER PRIMARY KEY, name VARCHAR)')
        connection.exec_driver_sql("INSERT INTO shelf VALUES (9,'Original')")
        connection.exec_driver_sql('CREATE TABLE book_shelf (shelf INTEGER, book_id INTEGER)')
        connection.exec_driver_sql('INSERT INTO book_shelf VALUES (9,42)')
        connection.exec_driver_sql('''CREATE TABLE magic_shelf (
            id INTEGER PRIMARY KEY,uuid VARCHAR,name VARCHAR,is_public INTEGER,is_system BOOLEAN,
            user_id INTEGER REFERENCES user(id),icon VARCHAR,rules JSON,kobo_sync BOOLEAN,created DATETIME,last_modified DATETIME,
            CONSTRAINT unique_user_system_shelf_name UNIQUE(user_id,name,is_system))''')
        connection.exec_driver_sql("INSERT INTO magic_shelf VALUES (7,'stable-uuid','Reading',0,0,1,'star','{}',0,NULL,NULL)")
        connection.exec_driver_sql('CREATE TABLE magic_shelf_cache (shelf_id INTEGER)')
        connection.exec_driver_sql('INSERT INTO magic_shelf_cache VALUES (7)')
        connection.exec_driver_sql('CREATE TABLE hidden_magic_shelf_templates (shelf_id INTEGER)')
        connection.exec_driver_sql('INSERT INTO hidden_magic_shelf_templates VALUES (7)')
    return engine


class TestShelfDomainMigration:
    """迁移可重复执行，旧主键与关系不变，任何失败都不能留下半迁移表。"""

    def test_preserves_identity_and_allows_names_per_domain(self, tmp_path: Path) -> None:
        """旧数据默认归入 books；跨域同名合法，同域重复仍由数据库拒绝。"""
        engine=legacy_database(tmp_path/'app.db')
        try:
            migrate_shelf_domains(engine)
            with engine.begin() as connection:
                assert tuple(connection.exec_driver_sql('SELECT id,uuid,library_domain FROM magic_shelf').one())==(7,'stable-uuid','books')
                assert tuple(connection.exec_driver_sql('SELECT id,library_domain FROM shelf').one())==(9,'books')
                assert tuple(connection.exec_driver_sql('SELECT * FROM book_shelf').one())==(9,42)
                assert connection.exec_driver_sql('SELECT shelf_id FROM hidden_magic_shelf_templates').scalar()==7
                assert connection.exec_driver_sql('SELECT COUNT(*) FROM magic_shelf_cache').scalar()==0
                connection.exec_driver_sql("INSERT INTO magic_shelf (id,name,user_id,is_system,library_domain) VALUES (8,'Reading',1,0,'scores')")
            with pytest.raises(IntegrityError), engine.begin() as connection:
                connection.exec_driver_sql("INSERT INTO magic_shelf (id,name,user_id,is_system,library_domain) VALUES (10,'Reading',1,0,'scores')")
            migrate_shelf_domains(engine)
            with engine.connect() as connection:
                assert connection.exec_driver_sql('SELECT COUNT(*) FROM magic_shelf').scalar()==2
        finally:
            engine.dispose()

    def test_rejected_rebuild_rolls_back_added_columns(self, tmp_path: Path) -> None:
        """外键开关不满足离线迁移条件时，新增列和表重建一并回滚。"""
        engine=legacy_database(tmp_path/'rollback.db')
        try:
            with engine.connect() as connection:
                connection.exec_driver_sql('PRAGMA foreign_keys=ON')
            with pytest.raises(RuntimeError,match='offline connection'):
                migrate_shelf_domains(engine)
            with engine.connect() as connection:
                assert 'library_domain' not in {row[1] for row in connection.exec_driver_sql('PRAGMA table_info(shelf)')}
                assert 'library_domain' not in {row[1] for row in connection.exec_driver_sql('PRAGMA table_info(magic_shelf)')}
                assert connection.exec_driver_sql('SELECT uuid FROM magic_shelf WHERE id=7').scalar()=='stable-uuid'
        finally:
            engine.dispose()
