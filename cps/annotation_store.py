"""Language-neutral annotation envelopes; drawing and SVG publish in one transaction."""
import base64
import gzip
import zlib
import hashlib
import json
import math
import re
import sqlite3
import xml.etree.ElementTree as ET
from pathlib import Path
from contextlib import contextmanager
from typing import Any


class RevisionConflict(Exception):
    def __init__(self, revision):
        self.revision = revision


def validate_svg(text, width, height):
    """校验惰性 SVG text；width/height 为页尺寸，返回原文，非法或超限抛 ValueError。"""
    if not isinstance(text, str) or len(text.encode()) > 12_000_000 or re.search(r'<!|<\?', text):
        raise ValueError('invalid_svg')
    try:
        root = ET.fromstring(text)
    except ET.ParseError as error:
        raise ValueError('invalid_svg') from error
    ns = '{http://www.w3.org/2000/svg}'
    if root.tag != ns + 'svg':
        raise ValueError('invalid_svg')
    try:
        box = [float(x) for x in root.attrib['viewBox'].split()]
    except (KeyError, ValueError) as error:
        raise ValueError('invalid_viewbox') from error
    if box != [0, 0, width, height]:
        raise ValueError('invalid_viewbox')
    allowed = {'svg', 'g', 'path', 'defs', 'clipPath'}
    attributes = {'viewBox', 'width', 'height', 'd', 'fill', 'fill-opacity', 'opacity', 'transform',
                  'id', 'clip-path', 'clipPathUnits', 'clip-rule', 'fill-rule'}
    for index, node in enumerate(root.iter()):
        if index > 100_000 or node.tag not in {ns + name for name in allowed}:
            raise ValueError('unsafe_svg')
        if (node.text and node.text.strip()) or (node.tail and node.tail.strip()):
            raise ValueError('unsafe_svg')
        for key, value in node.attrib.items():
            if key not in attributes or len(value) > 3_500_000:
                raise ValueError('unsafe_svg')
            if key == 'd' and not re.fullmatch(r'[MmLlHhVvCcSsQqTtAaZz0-9eE.,+\s-]*', value):
                raise ValueError('unsafe_svg')
            if key == 'fill' and not re.fullmatch(r'#[a-fA-F0-9]{6}|none', value):
                raise ValueError('unsafe_svg')
            if key == 'clip-path' and not re.fullmatch(r'url\(#[a-zA-Z][\w-]*\)', value):
                raise ValueError('unsafe_svg')
            if key == 'transform' and not re.fullmatch(r'matrix\([0-9eE.,+\s-]+\)', value):
                raise ValueError('unsafe_svg')
            if key == 'id' and not re.fullmatch(r'[a-zA-Z][\w-]*', value):
                raise ValueError('unsafe_svg')
            if key in {'fill-opacity', 'opacity'} and not (math.isfinite(float(value)) and 0 <= float(value) <= 1):
                raise ValueError('unsafe_svg')
            if key in {'clip-rule', 'fill-rule'} and value not in {'evenodd', 'nonzero'}:
                raise ValueError('unsafe_svg')
            if key == 'clipPathUnits' and value != 'userSpaceOnUse':
                raise ValueError('unsafe_svg')
            if key in {'width', 'height'} and (not math.isfinite(float(value)) or not 0 < float(value) <= 100_000):
                raise ValueError('unsafe_svg')
    return text


_STORAGE_MAGIC = b'LPADGZ1\0'
_MAX_ENVELOPE = 16_000_000


def decompress_annotation(data: bytes, limit: int = _MAX_ENVELOPE) -> bytes:
    """在固定内存上限内解开一个完整 gzip 成员。

    Args:
        data: 请求或 SQLite 压缩值中的 gzip 字节，不修改输入。
        limit: 解压后允许的最大字节数，沿用对应端点的既有正文上限。
    Returns:
        完整解压后的新字节对象；不包含尾随成员或额外数据。
    Raises:
        ValueError: 超出上限、成员不完整或包含尾随数据。
        zlib.error: gzip 数据损坏。
    """
    decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
    # max_length 防止先无限展开后才检查大小；未消耗输入表示已经触及上限。
    expanded = decoder.decompress(data, limit + 1)
    if len(expanded) > limit or decoder.unconsumed_tail:
        raise ValueError('payload_too_large')
    if not decoder.eof or decoder.unused_data:
        raise ValueError('invalid_gzip')
    return expanded


class _EnvelopeStorage:
    """仅负责 SQLite envelope 的无损编解码；不改变回执、版本或批注校验。"""

    @staticmethod
    def encode(value: dict[str, Any]) -> str | bytes:
        """把已验证的协议 envelope 编码为旧 JSON 文本或带标记的 gzip BLOB。

        Args:
            value: 由现有 store 组装的 JSON 边界对象，字段和内容保持原样。
        Returns:
            小记录保留 JSON 文本；大记录仅在 gzip 更小时返回压缩字节。
        """
        raw = json.dumps(value, allow_nan=False).encode()
        if len(raw) >= 4096:
            compressed = _STORAGE_MAGIC + gzip.compress(raw, compresslevel=6, mtime=0)
            if len(compressed) < len(raw):
                return compressed
        return raw.decode()

    @staticmethod
    def decode(value: str | bytes) -> dict[str, Any]:
        """读取历史 JSON 或新压缩值，还原现有 store 的 envelope 边界对象。

        Args:
            value: SQLite 原样读取的 TEXT 或带本模块标记的 BLOB。
        Returns:
            与存储前字段、笔迹和 SVG 完全相同的 JSON 对象。
        Raises:
            ValueError: 压缩值损坏、超限或 JSON 不是对象。
        """
        if isinstance(value, bytes) and value.startswith(_STORAGE_MAGIC):
            value = decompress_annotation(value[len(_STORAGE_MAGIC):])
        result = json.loads(value)
        if not isinstance(result, dict):
            raise ValueError('invalid_envelope')
        return result


class AnnotationStore:
    def __init__(self, path):
        self.path = Path(path)
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self.connection() as connection:
            connection.execute('''CREATE TABLE IF NOT EXISTS revisions (
                owner TEXT NOT NULL, book TEXT NOT NULL, version TEXT NOT NULL,
                page INTEGER NOT NULL, revision INTEGER NOT NULL, mutation TEXT NOT NULL,
                payload_hash TEXT NOT NULL, envelope TEXT NOT NULL,
                PRIMARY KEY(owner,book,version,page,revision),
                UNIQUE(owner,book,mutation))''')

    @contextmanager
    def connection(self):
        connection = sqlite3.connect(self.path, timeout=10)
        connection.row_factory = sqlite3.Row
        try:
            with connection:
                yield connection
        finally:
            connection.close()

    def get(self, owner, book, version, page, revision=None):
        with self.connection() as connection:
            query = 'SELECT envelope FROM revisions WHERE owner=? AND book=? AND version=? AND page=?'
            args = [str(owner), book, version, page]
            if revision is not None:
                query += ' AND revision=?'
                args.append(revision)
            row = connection.execute(query + ' ORDER BY revision DESC LIMIT 1', args).fetchone()
            return _EnvelopeStorage.decode(row[0]) if row else None

    def pages(self, owner, book, version):
        with self.connection() as connection:
            rows = connection.execute('''SELECT page,MAX(revision) AS revision FROM revisions
                WHERE owner=? AND book=? AND version=? GROUP BY page''', (str(owner), book, version)).fetchall()
            return [dict(row) for row in rows]

    def save(self, owner, book, version, page, payload, geometry):
        """CAS plus an idempotency key; both files live in the immutable JSON envelope."""
        owner = str(owner)
        mutation = payload.get('mutation_id', '')
        if not isinstance(mutation, str) or not re.fullmatch(r'[0-9a-fA-F-]{36}', mutation):
            raise ValueError('invalid_mutation')
        base = payload.get('base_revision')
        if type(base) is not int or base < 0 or payload.get('schema_version') != 1:
            raise ValueError('invalid_revision')
        drawing = payload.get('drawing', '')
        if not isinstance(drawing, str) or len(drawing) > 11_000_000:
            raise ValueError('invalid_drawing')
        try:
            base64.b64decode(drawing, validate=True)
        except (ValueError, TypeError) as error:
            raise ValueError('invalid_drawing') from error
        if payload.get('geometry') != geometry:
            raise ValueError('geometry_mismatch')
        svg = validate_svg(payload.get('svg'), geometry['width'], geometry['height'])
        canonical = json.dumps(payload, sort_keys=True, separators=(',', ':'), allow_nan=False)
        digest = hashlib.sha256(canonical.encode()).hexdigest()
        with self.connection() as connection:
            connection.execute('BEGIN IMMEDIATE')
            previous = connection.execute('SELECT payload_hash,envelope,version,page FROM revisions WHERE owner=? AND book=? AND mutation=?', (owner, book, mutation)).fetchone()
            if previous:
                if previous['payload_hash'] != digest or previous['version'] != version or previous['page'] != page:
                    raise ValueError('mutation_reused')
                return _EnvelopeStorage.decode(previous['envelope'])
            row = connection.execute('SELECT MAX(revision) FROM revisions WHERE owner=? AND book=? AND version=? AND page=?', (owner, book, version, page)).fetchone()
            current = row[0] or 0
            if base != current:
                raise RevisionConflict(current)
            envelope = dict(schema_version=1, revision=current + 1, mutation_id=mutation,
                            file_version=version, page=page, geometry=geometry, drawing=drawing, svg=svg)
            connection.execute('INSERT INTO revisions VALUES(?,?,?,?,?,?,?,?)',
                               (owner, book, version, page, current + 1, mutation, digest, _EnvelopeStorage.encode(envelope)))
            return envelope


class WebAnnotationStore(AnnotationStore):
    """A separate revision stream keeps desktop objects independent of PencilKit archives."""
    def __init__(self, path):
        super().__init__(path)
        with self.connection() as connection:
            connection.execute('''CREATE TABLE IF NOT EXISTS web_revisions (
                owner TEXT NOT NULL, book TEXT NOT NULL, version TEXT NOT NULL,
                page INTEGER NOT NULL, revision INTEGER NOT NULL, mutation TEXT NOT NULL,
                payload_hash TEXT NOT NULL, envelope TEXT NOT NULL,
                PRIMARY KEY(owner,book,version,page,revision), UNIQUE(owner,book,mutation))''')

    def get(self, owner, book, version, page, revision=None):
        with self.connection() as connection:
            query = 'SELECT envelope FROM web_revisions WHERE owner=? AND book=? AND version=? AND page=?'
            args = [str(owner), book, version, page]
            if revision is not None:
                query += ' AND revision=?'
                args.append(revision)
            row = connection.execute(query + ' ORDER BY revision DESC LIMIT 1', args).fetchone()
            return _EnvelopeStorage.decode(row[0]) if row else None

    def pages(self, owner, book, version):
        with self.connection() as connection:
            return [dict(row) for row in connection.execute('SELECT page,MAX(revision) AS revision FROM web_revisions WHERE owner=? AND book=? AND version=? GROUP BY page', (str(owner), book, version))]

    @staticmethod
    def render(items, geometry):
        if not isinstance(items, list) or len(items) > 1000:
            raise ValueError('invalid_web_items')
        body = []
        ids = set()
        for item in items:
            if not isinstance(item, dict) or set(item) != {'id', 'kind', 'rects', 'text'}:
                raise ValueError('invalid_web_item')
            from uuid import UUID
            try:
                identifier = str(UUID(item['id']))
            except (ValueError, TypeError, AttributeError):
                raise ValueError('invalid_web_id')
            if identifier in ids:
                raise ValueError('duplicate_web_id')
            ids.add(identifier)
            kind, rects, text = item['kind'], item['rects'], item['text']
            if kind not in ('highlight', 'underline', 'note') or not isinstance(text, str) or len(text) > 1000 or not isinstance(rects, list) or not 1 <= len(rects) <= 100:
                raise ValueError('invalid_web_item')
            for rect in rects:
                if not isinstance(rect, list) or len(rect) != 4 or any(type(n) not in (int, float) or not math.isfinite(n) for n in rect):
                    raise ValueError('invalid_web_rect')
                x, y, width, height = rect
                if min(x, y) < 0 or min(width, height) <= 0 or x + width > geometry['width'] + .1 or y + height > geometry['height'] + .1:
                    raise ValueError('web_rect_outside_page')
                if kind == 'highlight':
                    body.append(f'<rect x="{x}" y="{y}" width="{width}" height="{height}" fill="#FFD60A" fill-opacity="0.32"/>')
                elif kind == 'underline':
                    body.append(f'<path d="M{x} {y+height}h{width}" fill="none" stroke="#E03E3E" stroke-width="1.5"/>')
            if kind == 'note':
                x, y, _, _ = rects[0]
                body.append(f'<rect x="{x}" y="{y}" width="14" height="14" rx="2" fill="#2474C7"/><text x="{x+3}" y="{y+11}" font-size="11" fill="#FFFFFF">✎</text>')
                # Note content stays structured JSON and is shown with textContent, never inserted as HTML.
        return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {} {}">{}</svg>'.format(geometry['width'], geometry['height'], ''.join(body))

    def save(self, owner, book, version, page, payload, geometry):
        from uuid import UUID
        try:
            mutation = str(UUID(payload['mutation_id']))
        except (KeyError, ValueError, TypeError, AttributeError):
            raise ValueError('invalid_mutation')
        base = payload.get('base_revision')
        if type(base) is not int or base < 0 or payload.get('schema_version') != 1:
            raise ValueError('invalid_revision')
        items = payload.get('items')
        svg = self.render(items, geometry)
        digest = hashlib.sha256(json.dumps(payload, sort_keys=True, allow_nan=False).encode()).hexdigest()
        with self.connection() as connection:
            connection.execute('BEGIN IMMEDIATE')
            previous = connection.execute('SELECT * FROM web_revisions WHERE owner=? AND book=? AND mutation=?', (str(owner), book, mutation)).fetchone()
            if previous:
                if previous['payload_hash'] != digest or previous['version'] != version or previous['page'] != page:
                    raise ValueError('mutation_reused')
                return _EnvelopeStorage.decode(previous['envelope'])
            row = connection.execute('SELECT MAX(revision) FROM web_revisions WHERE owner=? AND book=? AND version=? AND page=?', (str(owner), book, version, page)).fetchone()
            current = row[0] or 0
            if base != current:
                raise RevisionConflict(current)
            envelope = dict(schema_version=1, revision=current+1, mutation_id=mutation, file_version=version, page=page, geometry=geometry, items=items, svg=svg)
            connection.execute('INSERT INTO web_revisions VALUES(?,?,?,?,?,?,?,?)', (str(owner), book, version, page, current+1, mutation, digest, _EnvelopeStorage.encode(envelope)))
            return envelope
