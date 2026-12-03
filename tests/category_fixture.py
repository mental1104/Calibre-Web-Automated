"""四类资料验收环境：真实 SQLAlchemy 查询、Flask 权限和 CSRF，完全隔离正式书库。"""
from __future__ import annotations

import sys
import types
from dataclasses import dataclass
from pathlib import Path

from flask import Flask, render_template
from jinja2 import ChoiceLoader, DictLoader
from flask_wtf import CSRFProtect
from sqlalchemy import Column, ForeignKey, Integer, String, create_engine
from sqlalchemy.orm import Session, declarative_base, relationship
from sqlalchemy.pool import StaticPool

REPOSITORY = Path(__file__).resolve().parents[1]
package = types.ModuleType('category_fixture_cps')
package.__path__ = [str(REPOSITORY/'cps')]
sys.modules[package.__name__] = package
from category_fixture_cps.library_categories import create_blueprint

Base = declarative_base()


class BookRow(Base):
    """合成 Calibre 书目表，只保留生产查询实际使用的字段。"""
    __tablename__ = 'books'
    id = Column(Integer, primary_key=True)
    uuid = Column(String)
    title = Column(String)
    sort = Column(String)
    series_index = Column(String, nullable=True)
    authors = relationship('AuthorRow')
    series: tuple[()] = ()


class AuthorRow(Base):
    """合成作者关系，允许正式查询执行 authors.any 和分页。"""
    __tablename__ = 'authors'
    id = Column(Integer, primary_key=True)
    book = Column(Integer, ForeignKey('books.id'))
    name = Column(String)


@dataclass
class FixtureUser:
    """可变的合成账号权限，由测试显式切换，不接触真实账号。"""
    is_authenticated: bool = True
    editor: bool = True
    administrator: bool = True

    def role_viewer(self) -> bool:
        """返回当前合成账号是否允许浏览。"""
        return self.is_authenticated

    def role_edit(self) -> bool:
        """返回当前合成账号的编辑授权。"""
        return self.editor

    def role_admin(self) -> bool:
        """返回当前合成账号的管理员授权。"""
        return self.administrator


@dataclass
class CategoryEnvironment:
    """测试拥有的应用、账号和 SQL 会话；调用方结束后关闭 session。"""
    app: Flask
    user: FixtureUser
    session: Session


def make_environment(root: Path) -> CategoryEnvironment:
    """在 root 构造合成书库，返回可运行 HTTP 的真实分类模块环境。"""
    root.mkdir(parents=True,exist_ok=True)
    engine=create_engine('sqlite://',poolclass=StaticPool,connect_args={'check_same_thread':False})
    Base.metadata.create_all(engine)
    session=Session(engine)
    for index,title in enumerate(['Ordinary book','Piano score','Comic volume','Project document','Private hidden book'],1):
        session.add(BookRow(id=index,uuid=f'11111111-1111-4111-8111-{index:012d}',title=title,sort=title,
                            authors=[AuthorRow(name='Fixture author')]))
    session.commit()
    user=FixtureUser()
    package.config=types.SimpleNamespace(config_calibre_dir=str(root/'library'))
    package.ub=types.SimpleNamespace(app_DB_path=str(root/'app.db'))
    package.db=types.SimpleNamespace(Books=BookRow,Authors=AuthorRow)
    package.calibre_db=types.SimpleNamespace(session=session,common_filters=lambda:BookRow.id < 5,
        get_filtered_book=lambda identifier:session.query(BookRow).filter(BookRow.id==identifier,BookRow.id<5).first())
    login=types.ModuleType(package.__name__+'.cw_login');login.current_user=user;sys.modules[login.__name__]=login
    templates=types.ModuleType(package.__name__+'.render_template');templates.render_title_template=render_template;sys.modules[templates.__name__]=templates
    app=Flask(__name__,static_folder=str(REPOSITORY/'cps/static'),template_folder=str(REPOSITORY/'cps/templates'))
    app.secret_key='category-fixture-only';CSRFProtect(app)
    app.jinja_loader=ChoiceLoader([DictLoader({'layout.html':'''<!doctype html><html lang="zh"><head><meta name="viewport" content="width=device-width,initial-scale=1"></head><body><nav aria-label="资料分类">{% for item in library_categories %}<a href="{{url_for('library_categories.page',category=item.value)}}">{{item.title}}</a> {% endfor %}</nav>{% block body %}{% endblock %}<script src="{{url_for('static',filename='js/library-categories.js')}}"></script></body></html>'''}),app.jinja_loader])

    @app.get('/',endpoint='web.index')
    def index() -> str:
        """合成首页用于验证生产模块的分类首页重定向。"""
        return 'Original homepage'

    @app.get('/book/<int:book_id>',endpoint='web.show_book')
    def detail(book_id: int) -> str:
        """显示 book_id 的真实分类脚本控件，供浏览器修改分类。"""
        return render_template('fixture_detail.html',book_id=book_id)

    @app.get('/cover/<int:book_id>',endpoint='web.get_cover')
    def cover(book_id: int) -> str:
        """返回合成占位图；book_id 不对应真实电子书封面。"""
        return ''

    app.jinja_loader.loaders[0].mapping['fixture_detail.html']='''{% extends 'layout.html' %}{% block body %}<input type="hidden" name="csrf_token" value="{{csrf_token()}}"><div data-category-book="{{url_for('library_categories.assignment',book_id=book_id)}}" data-category-config="{{url_for('library_categories.configuration')}}"><label>资料类别 <select disabled></select></label><p role="status"></p></div>{% endblock %}'''
    def no_shelf_membership(identifier: int) -> None:
        """本夹具没有书架表；identifier 的跨域关联由完整应用验收覆盖。"""
        return None

    app.register_blueprint(create_blueprint(on_move=no_shelf_membership))
    return CategoryEnvironment(app,user,session)


if __name__ == '__main__':
    make_environment(Path('/proof/category-fixture')).app.run(host='0.0.0.0',port=8080)
