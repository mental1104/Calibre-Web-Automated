"""通过真实 ebook-convert 进程验证仓库内 PDF 引擎，不使用生产书库或转换队列。"""
from __future__ import annotations

import hashlib
from pathlib import Path
import subprocess
import tempfile
import unittest
from dataclasses import dataclass
from urllib.parse import unquote, urlsplit
from xml.etree import ElementTree as ET
from zipfile import ZipFile

from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject


@dataclass(frozen=True)
class Bookmark:
    """测试输入书签：depth 为一或二层，title 为标题，page 为从一开始的页码。"""

    depth: int
    title: str
    page: int


@dataclass(frozen=True)
class Navigation:
    """输出 NCX 中的一个节点，保存实际层级、标题和可验证的归档内目标。"""

    depth: int
    title: str
    href: str


class TestOwnedConversion(unittest.TestCase):
    """在临时目录构造 PDF，运行生产 CLI，再独立读取 EPUB 验证目录契约。"""

    def setUp(self) -> None:
        """为每项场景建立独立临时目录，所有转换产物在 tearDown 时清理。"""
        self.temporary = tempfile.TemporaryDirectory(prefix='cwa-conversion-')
        self.root = Path(self.temporary.name)
        self.converter = Path('/app/calibre/ebook-convert')

    def tearDown(self) -> None:
        """清理本测试创建的文件，不访问任何正式书库。"""
        self.temporary.cleanup()

    def write_pdf(self, bookmarks: tuple[Bookmark, ...], blank_page: int = 0) -> Path:
        """创建三页 PDF 并返回路径；bookmarks 指定目录，blank_page 为可选空白页码。"""
        writer = PdfWriter()
        for number in range(1, 4):
            page = writer.add_blank_page(width=612, height=792)
            if number != blank_page:
                font = DictionaryObject({
                    NameObject('/Type'): NameObject('/Font'),
                    NameObject('/Subtype'): NameObject('/Type1'),
                    NameObject('/BaseFont'): NameObject('/Helvetica'),
                })
                page[NameObject('/Resources')] = DictionaryObject({
                    NameObject('/Font'): DictionaryObject({NameObject('/F1'): writer._add_object(font)})
                })
                content = DecodedStreamObject()
                content.set_data(f'BT /F1 14 Tf 50 400 Td (chapter-token-{number}) Tj ET'.encode('ascii'))
                page[NameObject('/Contents')] = writer._add_object(content)
        parent = None
        for bookmark in bookmarks:
            node = writer.add_outline_item(bookmark.title, bookmark.page - 1,
                                           parent=parent if bookmark.depth == 2 else None)
            if bookmark.depth == 1:
                parent = node
        path = self.root / 'source.pdf'
        writer.write(path)
        return path

    def convert(self, source: Path, name: str, engine: str = 'calibre') -> Path:
        """转换 source 到临时 name；engine 指定 PDF 引擎，失败时附带真实进程日志。"""
        target = self.root / name
        command = [str(self.converter), str(source), str(target)]
        if source.suffix == '.pdf':
            command.extend(['--pdf-engine', engine, '--pdf-header-skip', '0', '--pdf-footer-skip', '0'])
        result = subprocess.run(command, capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn('Failed to generate default cover', result.stdout)
        return target

    def navigation(self, path: Path) -> tuple[Navigation, ...]:
        """读取 path EPUB 的 NCX；验证每个 href 文件及锚点存在，返回真实目录节点。"""
        result: list[Navigation] = []
        with ZipFile(path) as archive:
            toc_path = next(name for name in archive.namelist() if name.endswith('.ncx'))
            toc = ET.fromstring(archive.read(toc_path))

            def visit(parent: ET.Element, depth: int) -> None:
                """按原顺序递归读取 parent，depth 为当前节点层级，原地收集并校验结果。"""
                for node in parent.findall('{*}navPoint'):
                    title = node.findtext('{*}navLabel/{*}text') or ''
                    content = node.find('{*}content')
                    self.assertIsNotNone(content)
                    assert content is not None
                    href = content.attrib['src']
                    url = urlsplit(href)
                    filename = str(Path(toc_path).parent / unquote(url.path))
                    html = ET.fromstring(archive.read(filename))
                    if url.fragment:
                        self.assertTrue(any(element.get('id') == unquote(url.fragment)
                                            or element.get('name') == unquote(url.fragment)
                                            for element in html.iter()), href)
                    result.append(Navigation(depth, title, href))
                    visit(node, depth + 1)

            navmap = toc.find('{*}navMap')
            self.assertIsNotNone(navmap)
            assert navmap is not None
            visit(navmap, 1)
        return tuple(result)

    def assert_outline(self, epub: Path, bookmarks: tuple[Bookmark, ...]) -> None:
        """核对 epub 的全部目录标题、层级及目标页与 bookmarks 完全一致。"""
        nodes = self.navigation(epub)
        self.assertEqual([(node.depth, node.title) for node in nodes],
                         [(item.depth, item.title) for item in bookmarks])
        for node, bookmark in zip(nodes, bookmarks):
            if bookmark.page > 1:
                self.assertTrue(urlsplit(node.href).fragment.endswith(str(bookmark.page)), node.href)

    def test_nested_unicode_outline_both_pdf_engines(self) -> None:
        """两种 PDF 输入引擎均须保留中文、转义字符、嵌套层级和源文件字节。"""
        bookmarks = (Bookmark(1, '第一章 & <目录>', 1), Bookmark(2, '音标小节', 2),
                     Bookmark(1, 'Final chapter', 3))
        source = self.write_pdf(bookmarks)
        original = hashlib.sha256(source.read_bytes()).digest()
        for engine in ('calibre', 'pdftohtml'):
            with self.subTest(engine=engine):
                self.assert_outline(self.convert(source, engine + '.epub', engine), bookmarks)
        self.assertEqual(hashlib.sha256(source.read_bytes()).digest(), original)

    def test_one_and_two_bookmarks_are_not_discarded(self) -> None:
        """一条或两条目录也必须保留，不能被上游的最少三条规则过滤。"""
        for count in (1, 2):
            for engine in ('calibre', 'pdftohtml'):
                with self.subTest(count=count, engine=engine):
                    bookmarks = tuple(Bookmark(1, f'Chapter {page}', page) for page in range(1, count + 1))
                    source = self.write_pdf(bookmarks)
                    self.assert_outline(self.convert(source, f'{engine}-{count}.epub', engine), bookmarks)

    def test_blank_bookmarked_page_keeps_target(self) -> None:
        """空白目录目标页不能被重排清理成失效链接。"""
        bookmarks = (Bookmark(1, 'Blank section', 2), Bookmark(1, 'Next section', 3))
        source = self.write_pdf(bookmarks, blank_page=2)
        for engine in ('calibre', 'pdftohtml'):
            with self.subTest(engine=engine):
                self.assert_outline(self.convert(source, f'blank-{engine}.epub', engine), bookmarks)

    def test_without_bookmarks_still_converts(self) -> None:
        """原文件没有目录时仍可转换，不为其虚构原始书签。"""
        source = self.write_pdf(())
        epub = self.convert(source, 'without.epub')
        self.assertTrue(epub.is_file())
        self.assertTrue(self.navigation(epub))

    def test_invalid_outline_target_is_rejected(self) -> None:
        """中间 HTML 丢失目录目标时必须失败，不允许悄悄输出失效目录。"""
        (self.root / 'index.html').write_text('<html><body><p id="page_1">First</p></body></html>')
        command = ['/app/calibre/calibre-debug', '-c',
                   'from calibre.ebooks.pdf.pdftohtml import parse_outline; '
                   'import sys; parse_outline(b\'<pdf2xml><outline><item page="99">Broken</item></outline></pdf2xml>\', '
                   'sys.argv[1], page_prefix="page_")', str(self.root)]
        result = subprocess.run(command, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Missing PDF outline target: page_99', result.stdout + result.stderr)

    def test_azw3_and_mobi_roundtrip_keep_outline(self) -> None:
        """PDF 目录经 AZW3、MOBI 输出后重新读取，仍须保持层级与标题。"""
        bookmarks = (Bookmark(1, 'Chapter one', 1), Bookmark(2, 'Nested section', 2),
                     Bookmark(1, 'Chapter three', 3))
        source = self.write_pdf(bookmarks)
        for output_format in ('azw3', 'mobi'):
            with self.subTest(output_format=output_format):
                intermediate = self.convert(source, 'book.' + output_format)
                restored = self.convert(intermediate, output_format + '-restored.epub')
                nodes = self.navigation(restored)
                self.assertEqual([(node.depth, node.title) for node in nodes],
                                 [(item.depth, item.title) for item in bookmarks])


if __name__ == '__main__':
    unittest.main(verbosity=2)
