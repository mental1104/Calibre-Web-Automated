"""隔离 HTTP 验收服务：使用真实阅读器模板、批注 API、SQLite 和合成电子书。"""
from __future__ import annotations

import hashlib
import sys
import types
from pathlib import Path
from types import SimpleNamespace
from zipfile import ZipFile, ZIP_STORED
from uuid import uuid4

from flask import Blueprint, Flask, Response, g, render_template, send_file, session
from flask_wtf import CSRFProtect
from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

REPOSITORY = Path(__file__).resolve().parents[1]
package = types.ModuleType('fixture_cps')
package.__path__ = [str(REPOSITORY / 'cps')]
sys.modules[package.__name__] = package
from fixture_cps.pdf_annotations import build_blueprint as pdf_api
from fixture_cps.epub_annotations import build_blueprint as epub_api
from fixture_cps.reading_progress import build_blueprint as reading_api


def create_books(root: Path) -> tuple[Path, Path]:
    """在 root 中创建测试 PDF 与 EPUB，返回文件路径；不读取正式书库。"""
    pdf, epub = root / 'sample.pdf', root / 'sample.epub'
    writer = PdfWriter()
    page = writer.add_blank_page(width=612, height=792)
    font = DictionaryObject({NameObject('/Type'):NameObject('/Font'),NameObject('/Subtype'):NameObject('/Type1'),NameObject('/BaseFont'):NameObject('/Helvetica')})
    page[NameObject('/Resources')] = DictionaryObject({NameObject('/Font'):DictionaryObject({NameObject('/F1'):writer._add_object(font)})})
    content = DecodedStreamObject();content.set_data(b'BT /F1 18 Tf 80 640 Td (Annotation browser acceptance) Tj ET')
    page[NameObject('/Contents')] = writer._add_object(content);writer.write(pdf)
    with ZipFile(epub, 'w') as archive:
        archive.writestr('mimetype','application/epub+zip',compress_type=ZIP_STORED)
        archive.writestr('META-INF/container.xml','<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
        archive.writestr('content.opf','<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="uid">annotation-fixture</dc:identifier><dc:title>Annotation fixture</dc:title><dc:language>en</dc:language></metadata><manifest><item id="chapter" href="chapter.xhtml" media-type="application/xhtml+xml"/><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/></manifest><spine><itemref idref="chapter"/></spine></package>')
        archive.writestr('chapter.xhtml','<html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title></head><body><h1>Annotation fixture</h1><p>First highlight text for the browser acceptance.</p><p>Second highlight text survives leaving the reader offline.</p></body></html>')
        archive.writestr('nav.xhtml','<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Contents</title></head><body><nav epub:type="toc"><ol><li><a href="chapter.xhtml">Chapter</a></li></ol></nav></body></html>')
    return pdf, epub


def create_app(root: Path) -> Flask:
    """构造只访问 root 的真实 HTTP 应用；以固定合成账号测试 CSRF 与账号切换。"""
    root.mkdir(parents=True,exist_ok=True)
    pdf, epub = create_books(root)
    app = Flask(__name__,static_folder=str(REPOSITORY/'cps/static'),template_folder=str(REPOSITORY/'cps/templates'))
    app.secret_key = 'isolated-annotation-browser-fixture'
    csrf=CSRFProtect(app)
    run_id=uuid4().hex

    @app.post('/fixture/reset')
    @csrf.exempt
    def reset_fixture() -> Response:
        """为下一轮验收切换全新 SQLite 名称，保留旧产物且不删除任何文件。"""
        nonlocal run_id
        run_id=uuid4().hex
        return Response('{"ready":true}',mimetype='application/json')

    def identity() -> str:
        """返回当前合成账号 ID，只用于此隔离服务。"""
        return str(session.get('owner','1'))

    def resolve_pdf(book_id: int) -> tuple[Path,str] | None:
        """book_id 等于一时返回合成 PDF 身份，其他书目不可访问。"""
        return (pdf,'annotation-fixture') if book_id == 1 else None

    def resolve_epub(book_id: int) -> tuple[Path,str] | None:
        """book_id 等于一时返回合成 EPUB 身份，其他书目不可访问。"""
        return (epub,'annotation-fixture') if book_id == 1 else None

    def resolve_reading(book_id: int, fmt: str) -> tuple[str,str] | None:
        """返回 book_id、fmt 的真实字节版本，供阅读进度 API 使用。"""
        if book_id != 1:return None
        path=pdf if fmt == 'PDF' else epub
        return 'annotation-fixture',hashlib.sha256(path.read_bytes()).hexdigest()

    app.register_blueprint(pdf_api(resolve_pdf,identity,lambda:str(root/(run_id+'-pdf.sqlite'))))
    app.register_blueprint(epub_api(resolve_epub,identity,lambda:str(root/(run_id+'-epub.sqlite'))))
    app.register_blueprint(reading_api(identity,resolve_reading,lambda:root/(run_id+'-reading.sqlite'),lambda:'fixture-library'))
    web=Blueprint('web',__name__)

    @app.before_request
    def globals_for_reader() -> None:
        """填充原始阅读器模板所需的只读全局变量。"""
        g.google_site_verification=''

    @app.context_processor
    def reader_context() -> dict[str, object]:
        """返回模板边界变量；测试账号不启用原件下载工具栏。"""
        return {'current_user':SimpleNamespace(id=identity(),is_authenticated=True,role_download=lambda:False),'_':lambda value:value}

    @web.get('/')
    def index() -> str:
        """提供书籍回执与后台补传入口，复用正式状态脚本。"""
        return '<a href="/reader/pdf">PDF</a> <a href="/reader/epub">EPUB</a><p data-annotation-book="1" role="status"></p><script src="/static/js/annotation-sync.js"></script><script data-annotation-status data-owner="'+identity()+'" src="/static/js/annotation-status.js"></script>'

    @web.get('/serve/<int:book_id>/<book_format>')
    def serve_book(book_id: int, book_format: str) -> Response:
        """通过正常 HTTP 将 book_id 的合成 book_format 文件交给 PDF.js 或 EPUB.js。"""
        return send_file(pdf if book_format.lower() == 'pdf' else epub)

    @web.route('/bookmark/<int:book_id>/<book_format>',methods=['GET','POST'])
    def set_bookmark(book_id: int, book_format: str) -> Response:
        """为原始阅读器的 book_id、book_format 提供空书签响应，无持久副作用。"""
        return Response('{}',mimetype='application/json')

    @web.get('/reader/<fmt>')
    def reader(fmt: str) -> str:
        """渲染 fmt 的正式阅读器模板，始终使用合成书籍一。"""
        return render_template('readpdf.html' if fmt == 'pdf' else 'read.html',pdffile=1,bookid=1,book_format=fmt,title='Annotation fixture',bookmark=None,kosync_progress=None)

    app.register_blueprint(web)
    return app


if __name__ == '__main__':
    create_app(Path('/proof/fixture')/uuid4().hex).run(host='0.0.0.0',port=8080,threaded=True)
