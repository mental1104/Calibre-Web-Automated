"""Real synthetic PDF/EPUB files; no production library or accounts."""
import io
import json
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4
from xml.etree import ElementTree as ET
from zipfile import ZipFile, ZIP_STORED

from PIL import Image, ImageDraw
from pypdf import PdfReader, PdfWriter
from flask import Flask
from flask_wtf import CSRFProtect
from flask_wtf.csrf import generate_csrf

package = types.ModuleType('contents_test_cps')
package.__path__ = [str(Path(__file__).parents[1]/'cps')]
sys.modules[package.__name__] = package
from contents_test_cps import contents_engine as engine
from contents_test_cps.book_contents import build_blueprint


class ContentsTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='book-contents-test-')
        self.root = Path(self.temp.name)
        self.files = {'PDF':self.root/'book.pdf', 'EPUB':self.root/'book.epub'}
        self.backups = self.root/'backups'
        self.images = []
        for number in range(3):
            image = Image.new('RGB', (180, 240), 'white')
            draw = ImageDraw.Draw(image)
            for stripe in range(8):
                x = 10+(number*31+stripe*19)%135
                y = 15+stripe*26
                draw.rectangle((x,y,x+15+number*4,y+8), fill='black')
            self.images.append(image)
        self.images[0].save(self.files['PDF'], save_all=True, append_images=self.images[1:])
        writer = PdfWriter(clone_from=self.files['PDF'])
        parent = writer.add_outline_item('第一章 & <测试>', 0)
        writer.add_outline_item('小节', 1, parent=parent)
        writer.add_outline_item('第三章', 2)
        writer.write(self.root/'outlined.pdf')
        (self.root/'outlined.pdf').replace(self.files['PDF'])
        self.make_epub()

    def tearDown(self):
        self.temp.cleanup()

    def make_epub(self, epub3=False):
        with ZipFile(self.files['EPUB'], 'w') as archive:
            archive.writestr('mimetype', 'application/epub+zip', compress_type=ZIP_STORED)
            archive.writestr('META-INF/container.xml', '<container><rootfiles><rootfile full-path="OPS/content.opf"/></rootfiles></container>')
            nav = '<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>' if epub3 else ''
            archive.writestr('OPS/content.opf', f'<package xmlns="http://www.idpf.org/2007/opf" version="{3 if epub3 else 2}.0"><metadata/><manifest><item id="text" href="text.xhtml" media-type="application/xhtml+xml"/>{nav}</manifest><spine><itemref idref="text"/></spine></package>')
            archive.writestr('OPS/text.xhtml', '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>扫描本</title></head><body>' + ''.join(f'<p><img src="image-{index}.jpg"/></p>' for index in range(3)) + '</body></html>')
            if epub3:
                archive.writestr('OPS/nav.xhtml', '<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li>Old</li></ol></nav><nav epub:type="landmarks"><ol><li>Keep</li></ol></nav></body></html>')
            for index, image in enumerate(self.images):
                buffer = io.BytesIO();image.save(buffer,format='JPEG')
                archive.writestr(f'OPS/image-{index}.jpg', buffer.getvalue())

    def payload(self):
        value = engine.preview(self.files)
        return dict(operation_id=str(uuid4()),versions=value['versions'],entries=value['entries'])

    def test_real_scan_mapping_publish_links_backups_and_replay(self):
        original = engine.versions(self.files)
        payload = self.payload()
        self.assertEqual([entry['epub'] for entry in payload['entries']], [f'OPS/text.xhtml#cwa-contents-image-{i}' for i in (1,2,3)])
        result = engine.publish(self.files, payload, self.backups)
        self.assertEqual(result['entries'], 3)
        self.assertEqual(result['changed'], ['EPUB'])
        self.assertEqual(engine.digest(self.files['PDF']), original['PDF'])
        backup = self.backups/payload['operation_id']/'original.epub'
        self.assertEqual(engine.digest(backup), original['EPUB'])
        self.assertEqual(engine.publish(self.files,payload,self.backups), result)
        with ZipFile(self.files['EPUB']) as archive:
            self.assertEqual(archive.infolist()[0].filename, 'mimetype')
            self.assertEqual(archive.infolist()[0].compress_type, ZIP_STORED)
            ncx = ET.fromstring(archive.read('OPS/cwa-contents.ncx'))
            self.assertEqual(ncx.findtext('.//{*}navLabel/{*}text'), '第一章 & <测试>')
            self.assertEqual(len(ncx.findall('./{*}navMap/{*}navPoint/{*}navPoint')), 1)
            self.assertTrue(ncx.findall('.//{*}content')[1].get('src').endswith('#cwa-contents-image-2'))
            self.assertEqual(archive.read('OPS/image-1.jpg'), ZipFile(backup).read('OPS/image-1.jpg'))

    def test_edit_pdf_and_epub3_update_both_navigation_trees(self):
        self.make_epub(epub3=True)
        payload = self.payload();payload['entries'][0]['title'] = '重新制作的目录'
        result = engine.publish(self.files,payload,self.backups)
        self.assertEqual(result['changed'], ['PDF','EPUB'])
        self.assertEqual(PdfReader(self.files['PDF']).outline[0].title, '重新制作的目录')
        with ZipFile(self.files['EPUB']) as archive:
            doc = ET.fromstring(archive.read('OPS/nav.xhtml'))
            navs = list(doc.iter('{http://www.w3.org/1999/xhtml}nav'))
            self.assertEqual(navs[0].findtext('.//{*}a'), '重新制作的目录')
            self.assertEqual(navs[1].findtext('.//{*}li'), 'Keep')
        self.assertEqual(len(PdfReader(self.files['PDF']).pages), 3)

    def test_file_change_and_invalid_targets_never_publish(self):
        payload = self.payload();before = engine.versions(self.files)
        payload['entries'][1]['epub'] = 'https://outside.example/unsafe'
        with self.assertRaisesRegex(ValueError, 'epub_target_required'):
            engine.publish(self.files,payload,self.backups)
        self.assertEqual(engine.versions(self.files),before)
        payload = self.payload();payload['versions']['EPUB'] = '0'*64
        with self.assertRaisesRegex(engine.ContentsConflict, 'files_changed'):
            engine.publish(self.files,payload,self.backups)
        for depth, page in [(3, 1),(0,999)]:
            payload = self.payload();payload['entries'][0].update(depth=depth,page=page)
            with self.assertRaises(ValueError):
                engine.publish(self.files,payload,self.backups)
        self.assertEqual(engine.versions(self.files),before)

    def test_second_replace_failure_restores_original_pdf(self):
        payload = self.payload();payload['entries'][0]['title'] = 'Changed'
        before = engine.versions(self.files)
        replace = engine.os.replace
        def fail(source,target):
            if Path(target) == self.files['EPUB']:
                raise OSError('injected second-file failure')
            replace(source,target)
        with patch.object(engine.os,'replace',side_effect=fail):
            with self.assertRaises(OSError):
                engine.publish(self.files,payload,self.backups)
        self.assertEqual(engine.versions(self.files),before)
        record = json.loads((self.backups/payload['operation_id']/'operation.json').read_text())
        self.assertEqual(record['state'], 'failed')
        self.assertFalse(list(self.root.glob('.cwa-contents-*')))

    def test_operation_id_cannot_be_reused_for_a_different_write(self):
        payload = self.payload();engine.publish(self.files,payload,self.backups)
        payload['entries'][0]['title'] = 'Different intent'
        with self.assertRaisesRegex(engine.ContentsConflict, 'operation_reused'):
            engine.publish(self.files,payload,self.backups)

    def test_http_authorization_csrf_and_fresh_file_versions(self):
        access = [None]
        app = Flask(__name__);app.secret_key = 'fixture-only';CSRFProtect(app)
        app.register_blueprint(build_blueprint(lambda:access[0], lambda book:dict(files=self.files,title='Fixture',uuid='fixture') if book==1 else None, lambda source:self.backups))
        @app.get('/token')
        def token():return generate_csrf()
        client = app.test_client();url='/api/mobile/v1/books/1/contents'
        self.assertEqual(client.get(url).status_code,401)
        access[0]=False;self.assertEqual(client.get(url).status_code,403)
        access[0]=True
        value=client.get(url);self.assertEqual(value.status_code,200)
        self.assertEqual(value.headers['Cache-Control'],'private, no-store')
        payload=dict(operation_id=str(uuid4()),versions=value.json['versions'],entries=value.json['entries'])
        self.assertEqual(client.put(url,json=payload).status_code,400)
        token=client.get('/token').text
        self.assertEqual(client.put(url,json=payload,headers={'X-CSRFToken':token}).status_code,200)
        self.assertEqual(client.put(url,json=payload,headers={'X-CSRFToken':token}).status_code,200)
        self.assertEqual(client.get('/api/mobile/v1/books/2/contents').status_code,404)


if __name__ == '__main__':
    unittest.main()
