"""Behavioral contract tests using synthetic PDFs and an isolated SQLite database."""
import base64
import gzip
import sqlite3
import hashlib
import importlib
import json
import sys
import tempfile
import types
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from flask import Flask
from pypdf import PdfWriter
from pypdf.generic import RectangleObject

package = types.ModuleType('annotation_contract')
package.__path__ = [str(Path(__file__).resolve().parents[2] / 'cps')]
sys.modules[package.__name__] = package
api_module = importlib.import_module('annotation_contract.pdf_annotations')
store_module = importlib.import_module('annotation_contract.annotation_store')


class AnnotationContractTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.pdf = self.root / 'source.pdf'
        self.write_pdf()
        self.original = self.pdf.read_bytes()
        self.identity = 'alice'
        app = Flask(__name__)
        app.register_blueprint(api_module.build_blueprint(
            lambda book: (self.pdf, 'book-uuid') if book == 1 else None,
            lambda: self.identity, lambda: str(self.root / 'annotations.sqlite')))
        self.client = app.test_client()
        self.root_url = '/api/annotations/v1/books/1/pdf'
        self.document = self.client.get(self.root_url).get_json()
        self.page_url = self.root_url + '/' + self.document['file_version'] + '/pages/0'

    def tearDown(self):
        self.temp.cleanup()

    def write_pdf(self, rotate=90):
        writer = PdfWriter()
        page = writer.add_blank_page(width=612, height=792)
        page.cropbox = RectangleObject([30, 40, 530, 740])
        page.rotate(rotate)
        writer.add_blank_page(width=612, height=792)
        writer.write(self.pdf)

    def payload(self, base=0, svg=None):
        return dict(schema_version=1, base_revision=base, mutation_id=str(uuid.uuid4()),
                    drawing=base64.b64encode(b'opaque-pencilkit-test-data').decode(),
                    geometry=self.document['pages'][0],
                    svg=svg or '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0"><path fill="#ff0000" d="M 10 10 L 30 30 Z"/></svg>')

    def test_document_hash_crop_rotation_and_original_are_preserved(self):
        self.assertEqual(self.document['file_version'], hashlib.sha256(self.original).hexdigest())
        self.assertEqual(self.document['pages'][0]['crop_box'], [30, 40, 530, 740])
        self.assertEqual(self.document['pages'][0]['rotation'], 90)
        self.assertEqual(self.document['pages'][0]['width'], 500)
        self.assertEqual(self.pdf.read_bytes(), self.original)

    def test_save_pair_reload_and_explicit_svg_revision(self):
        payload = self.payload()
        saved = self.client.put(self.page_url, json=payload)
        self.assertEqual(saved.status_code, 200)
        self.assertEqual(saved.json['revision'], 1)
        self.assertEqual(saved.json['drawing'], payload['drawing'])
        self.assertEqual(self.client.get(self.page_url).json, saved.json)
        image = self.client.get(self.page_url + '/svg?revision=1')
        self.assertEqual(image.status_code, 200)
        self.assertEqual(image.data.decode(), payload['svg'])
        self.assertIn('sandbox', image.headers['Content-Security-Policy'])
        self.assertEqual(self.pdf.read_bytes(), self.original)

    def test_interrupted_upload_never_changes_head(self):
        self.assertEqual(self.client.put(self.page_url, data='{"drawing":', content_type='application/json').status_code, 400)
        self.assertEqual(self.client.get(self.page_url).json['revision'], 0)

    def test_retry_is_idempotent_and_old_retry_keeps_new_head(self):
        first = self.payload()
        self.client.put(self.page_url, json=first)
        self.client.put(self.page_url, json=self.payload(base=1))
        self.assertEqual(self.client.put(self.page_url, json=first).json['revision'], 1)
        self.assertEqual(self.client.get(self.page_url).json['revision'], 2)
        self.assertEqual(self.client.get(self.page_url + '/svg?revision=1').status_code, 200)

    def test_concurrent_saves_only_one_wins(self):
        store = store_module.AnnotationStore(self.root / 'race.sqlite')
        def save(_):
            try:
                return store.save('alice', 'book', self.document['file_version'], 0, self.payload(), self.document['pages'][0])['revision']
            except store_module.RevisionConflict:
                return 'conflict'
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(save, [1, 2]))
        self.assertCountEqual(results, [1, 'conflict'])

    def test_conflict_does_not_overwrite(self):
        self.client.put(self.page_url, json=self.payload())
        self.assertEqual(self.client.put(self.page_url, json=self.payload()).status_code, 409)
        self.assertEqual(self.client.get(self.page_url).json['revision'], 1)

    def test_mutation_reuse_with_other_content_is_rejected(self):
        first = self.payload()
        self.client.put(self.page_url, json=first)
        first['drawing'] = base64.b64encode(b'changed').decode()
        self.assertEqual(self.client.put(self.page_url, json=first).status_code, 400)

    def test_user_isolation_and_library_access(self):
        self.client.put(self.page_url, json=self.payload())
        self.identity = 'bob'
        self.assertEqual(self.client.get(self.page_url).json['revision'], 0)
        self.assertEqual(self.client.get(self.page_url + '/svg?revision=1').status_code, 404)
        self.assertEqual(self.client.get('/api/annotations/v1/books/2/pdf').status_code, 404)
        self.identity = None
        self.assertEqual(self.client.get(self.root_url).status_code, 401)

    def test_file_replacement_rejects_old_annotation_version(self):
        self.client.put(self.page_url, json=self.payload())
        self.write_pdf(rotate=180)
        self.assertEqual(self.client.get(self.page_url).status_code, 409)
        self.assertEqual(self.client.put(self.page_url, json=self.payload(base=1)).status_code, 409)

    def test_clear_is_new_empty_svg_revision_and_other_page_unchanged(self):
        self.client.put(self.page_url, json=self.payload())
        cleared = self.payload(base=1, svg='<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0"></svg>')
        cleared['drawing'] = ''
        self.assertEqual(self.client.put(self.page_url, json=cleared).status_code, 200)
        self.assertNotIn('<path', self.client.get(self.page_url + '/svg?revision=2').data.decode())
        self.assertEqual(self.client.get(self.page_url[:-1] + '1').json['revision'], 0)

    def test_rejects_script_external_resources_and_dtd(self):
        for content in ['<script>alert(1)</script>', '<image href="https://example.com/x"/>', '<path onclick="alert(1)"/>', '<foreignObject/>']:
            svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0">' + content + '</svg>'
            self.assertEqual(self.client.put(self.page_url, json=self.payload(svg=svg)).status_code, 400)
        self.assertEqual(self.client.put(self.page_url, json=self.payload(svg='<!DOCTYPE svg><svg/>')).status_code, 400)

    def test_geometry_and_page_bounds_are_checked(self):
        payload = self.payload()
        payload['geometry']['width'] = 999
        self.assertEqual(self.client.put(self.page_url, json=payload).status_code, 400)
        self.assertEqual(self.client.get(self.page_url[:-1] + '99').status_code, 404)

    def test_vector_clip_paths_are_accepted(self):
        svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0"><defs><clipPath id="c1" clipPathUnits="userSpaceOnUse"><path d="M0 0 L20 0 L20 20 Z" clip-rule="evenodd"/></clipPath></defs><g transform="matrix(1 0 0 1 10 10)" clip-path="url(#c1)"><path fill="#ff0000" d="M0 0 L30 30 Z"/></g></svg>'
        self.assertEqual(self.client.put(self.page_url, json=self.payload(svg=svg)).status_code, 200)


    def test_gzip_upload_response_and_plaintext_replay_are_identical(self) -> None:
        """验证压缩上传、压缩回读与明文幂等重试保持相同 envelope。"""
        payload = self.payload(svg='<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0">' + '<path fill="#ff0000" d="M10 10h1v1Z"/>' * 300 + '</svg>')
        raw = json.dumps(payload).encode()
        compressed = gzip.compress(raw)
        self.assertIn('gzip', self.document['request_encodings'])
        saved = self.client.put(self.page_url, data=compressed, content_type='application/json', headers={'Content-Encoding':'gzip'})
        self.assertEqual(saved.status_code, 200)
        self.assertEqual(self.client.put(self.page_url, json=payload).json, saved.json)
        fetched = self.client.get(self.page_url, headers={'Accept-Encoding':'gzip'})
        self.assertEqual(fetched.headers['Content-Encoding'], 'gzip')
        self.assertEqual(json.loads(gzip.decompress(fetched.data)), saved.json)
        self.assertLess(len(fetched.data), len(raw) / 4)

    def test_gzip_limits_corruption_and_unknown_encodings(self) -> None:
        """验证损坏、超限和未知编码不能创建批注修订。"""
        self.assertEqual(self.client.put(self.page_url, data=b'broken', content_type='application/json', headers={'Content-Encoding':'gzip'}).status_code, 400)
        self.assertEqual(self.client.put(self.page_url, data=gzip.compress(b'x'*16_000_001), content_type='application/json', headers={'Content-Encoding':'gzip'}).status_code, 413)
        self.assertEqual(self.client.put(self.page_url, data=b'{}', content_type='application/json', headers={'Content-Encoding':'br'}).status_code, 415)
        self.assertEqual(self.client.get(self.page_url).json['revision'], 0)

    def test_storage_compression_preserves_history_and_legacy_json(self) -> None:
        """验证新记录压缩后仍可回读，旧 JSON 记录仍支持幂等重试。"""
        payload = self.payload(svg='<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0">' + '<path fill="#ff0000" d="M10 10h1v1Z"/>' * 300 + '</svg>')
        saved = self.client.put(self.page_url, json=payload).json
        db = sqlite3.connect(self.root/'annotations.sqlite')
        try:
            value = db.execute('select envelope from revisions').fetchone()[0]
            self.assertIsInstance(value, bytes)
            self.assertLess(len(value), len(json.dumps(saved))/4)
            self.assertEqual(store_module._EnvelopeStorage.decode(value), saved)
            db.execute('update revisions set envelope=?', (json.dumps(saved),))
            db.commit()
        finally:
            db.close()
        self.assertEqual(self.client.get(self.page_url).json, saved)
        self.assertEqual(self.client.put(self.page_url, json=payload).json, saved)

    def test_dense_handwriting_above_previous_svg_limit(self) -> None:
        """验证密集笔迹超过旧 4 MB 限额后仍可压缩上传、回读及幂等重试。"""
        path = '<path fill="#ff0000" d="' + 'M10 10h1v1h-1Z ' * 75000 + '"/>'
        svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500.0 700.0">' + path * 5 + '</svg>'
        self.assertGreater(len(svg), 4_000_000)
        payload = self.payload(svg=svg)
        raw = json.dumps(payload).encode()
        saved = self.client.put(self.page_url, data=gzip.compress(raw), content_type='application/json', headers={'Content-Encoding':'gzip'})
        self.assertEqual(saved.status_code, 200)
        self.assertEqual(self.client.get(self.page_url).json['svg'], svg)
        self.assertEqual(self.client.put(self.page_url, json=payload).json, saved.json)


if __name__ == '__main__':
    unittest.main()
