"""Versioned, private PDF/EPUB positions with CAS and replay-safe writes."""
import hashlib
import json
import math
import re
import sqlite3
import time
from contextlib import closing
from functools import lru_cache
from pathlib import Path
from uuid import UUID
from flask import Blueprint, current_app, jsonify, request


def validate_position(fmt, locator, progress):
    if progress is not None and (type(progress) not in (float, int) or not math.isfinite(progress) or not 0 <= progress <= 1):
        raise ValueError('invalid_progress')
    if not isinstance(locator, dict):
        raise ValueError('invalid_locator')
    if fmt == 'PDF':
        if set(locator) != {'page', 'page_count', 'x', 'y'}:
            raise ValueError('invalid_pdf_location')
        page, count = locator['page'], locator['page_count']
        if type(page) is not int or type(count) is not int or not 0 <= page < count <= 1000000:
            raise ValueError('invalid_pdf_page')
        if any(type(locator[k]) not in (int, float) or not math.isfinite(locator[k]) or not 0 <= locator[k] <= 1 for k in ('x', 'y')):
            raise ValueError('invalid_pdf_anchor')
    elif fmt == 'EPUB':
        if set(locator) != {'cfi'} or not isinstance(locator['cfi'], str) or len(locator['cfi']) > 8192 or not re.fullmatch(r'epubcfi\([^\x00-\x1f<>]+\)', locator['cfi']):
            raise ValueError('invalid_epub_cfi')
    else:
        raise ValueError('unsupported_format')


class ProgressConflict(Exception):
    def __init__(self, current):
        self.current = current


class ReadingStore:
    def __init__(self, path):
        self.path = str(path)
        with closing(self.connect()) as connection:
            connection.executescript('''
                CREATE TABLE IF NOT EXISTS reading_positions (
                    owner TEXT, library TEXT, book TEXT, format TEXT, version TEXT,
                    envelope TEXT NOT NULL, PRIMARY KEY(owner,library,book,format,version));
                CREATE TABLE IF NOT EXISTS reading_mutations (
                    owner TEXT, library TEXT, book TEXT, mutation TEXT,
                    digest TEXT NOT NULL, envelope TEXT NOT NULL,
                    PRIMARY KEY(owner,library,book,mutation));''')

    def connect(self):
        return sqlite3.connect(self.path, timeout=10)

    @staticmethod
    def empty(book, fmt, version):
        return dict(book_uuid=book, format=fmt, file_version=version, revision=0,
                    locator=None, progress=None, updated_at=None)

    def get(self, owner, library, book, fmt, version):
        with closing(self.connect()) as connection:
            row = connection.execute('SELECT envelope FROM reading_positions WHERE owner=? AND library=? AND book=? AND format=? AND version=?',
                                     (str(owner), library, book, fmt, version)).fetchone()
            return json.loads(row[0]) if row else self.empty(book, fmt, version)

    def save(self, owner, library, book, fmt, version, payload):
        if not isinstance(payload, dict) or set(payload) != {'file_version', 'base_revision', 'mutation_id', 'locator', 'progress'}:
            raise ValueError('invalid_payload')
        mutation = str(UUID(payload['mutation_id']))
        base = payload['base_revision']
        if type(base) is not int or base < 0 or payload['file_version'] != version:
            raise ValueError('invalid_revision_or_version')
        validate_position(fmt, payload['locator'], payload['progress'])
        digest = hashlib.sha256(json.dumps([fmt, payload], sort_keys=True, allow_nan=False).encode()).hexdigest()
        scope = (str(owner), library, book)
        with closing(self.connect()) as connection, connection:
            connection.execute('BEGIN IMMEDIATE')
            previous = connection.execute('SELECT digest,envelope FROM reading_mutations WHERE owner=? AND library=? AND book=? AND mutation=?', scope + (mutation,)).fetchone()
            if previous:
                if previous[0] != digest:
                    raise ValueError('mutation_reused')
                return json.loads(previous[1])
            row = connection.execute('SELECT envelope FROM reading_positions WHERE owner=? AND library=? AND book=? AND format=? AND version=?', scope + (fmt, version)).fetchone()
            current = json.loads(row[0]) if row else self.empty(book, fmt, version)
            if current['revision'] != base:
                raise ProgressConflict(current)
            saved = dict(book_uuid=book, format=fmt, file_version=version, revision=base+1,
                         locator=payload['locator'], progress=payload['progress'], updated_at=time.time())
            envelope = json.dumps(saved, allow_nan=False)
            connection.execute('INSERT OR REPLACE INTO reading_positions VALUES(?,?,?,?,?,?)', scope + (fmt, version, envelope))
            connection.execute('INSERT INTO reading_mutations VALUES(?,?,?,?,?,?)', scope + (mutation, digest, envelope))
            return saved


def build_blueprint(identity, resolve, database, library):
    api = Blueprint('reading_progress', __name__)

    @api.after_request
    def private(response):
        response.headers['Cache-Control'] = 'private, no-store'
        return response

    @api.route('/api/mobile/v1/books/<int:book_id>/reading', methods=['GET'])
    def summary(book_id):
        owner = identity()
        if owner is None:
            return jsonify(error='authentication_required'), 401
        source = resolve(book_id, None)
        if source is None:
            return jsonify(error='book_not_found'), 404
        book, _ = source
        store = ReadingStore(database())
        formats = []
        for fmt in ('PDF', 'EPUB'):
            source = resolve(book_id, fmt)
            if source:
                saved = store.get(owner, library(), book, fmt, source[1])
                if saved['revision']:
                    formats.append(saved)
        formats.sort(key=lambda x: x['updated_at'], reverse=True)
        return jsonify(book_uuid=book, latest=formats[0] if formats else None, formats=formats)

    @api.route('/api/mobile/v1/books/<int:book_id>/reading/<fmt>', methods=['GET', 'PUT'])
    def position(book_id, fmt):
        owner = identity()
        if owner is None:
            return jsonify(error='authentication_required'), 401
        if fmt not in ('PDF', 'EPUB'):
            return jsonify(error='unsupported_format'), 400
        source = resolve(book_id, fmt)
        if source is None:
            return jsonify(error='book_or_format_not_found'), 404
        book, version = source
        store = ReadingStore(database())
        if request.method == 'GET':
            snapshot = store.get(owner, library(), book, fmt, version)
            if 'csrf' in current_app.extensions:
                from flask_wtf.csrf import generate_csrf
                snapshot['csrf_token'] = generate_csrf()
            return jsonify(snapshot)
        if request.content_length is not None and request.content_length > 20000:
            return jsonify(error='payload_too_large'), 413
        payload = request.get_json(silent=True)
        if isinstance(payload, dict) and payload.get('file_version') != version:
            return jsonify(error='file_changed', file_version=version), 409
        try:
            return jsonify(store.save(owner, library(), book, fmt, version, payload))
        except ProgressConflict as error:
            return jsonify(error='progress_conflict', current=error.current), 409
        except (ValueError, TypeError, KeyError, AttributeError):
            return jsonify(error='invalid_position'), 400
    return api


@lru_cache(maxsize=256)
def _digest(path, signature):
    with open(path, 'rb') as handle:
        return hashlib.file_digest(handle, 'sha256').hexdigest()


def create_blueprint():
    from . import calibre_db, config, ub
    from .cw_login import current_user

    def resolve(book_id, fmt):
        book = calibre_db.get_filtered_book(book_id)
        if book is None:
            return None
        if fmt is None:
            return book.uuid, None
        data = calibre_db.get_book_format(book_id, fmt)
        if data is None or config.config_use_google_drive:
            return None
        root = Path(config.config_calibre_dir).resolve()
        path = (root / book.path / (data.name + '.' + fmt.lower())).resolve()
        if not path.is_relative_to(root) or not path.is_file():
            return None
        if fmt == 'EPUB':
            from .web import _repair_epub_container_if_needed
            repaired = _repair_epub_container_if_needed(book_id, str(path))
            if repaired:
                path = Path(repaired)
        stat = path.stat()
        signature = (stat.st_ino, stat.st_size, stat.st_mtime_ns)
        digest = _digest(str(path), signature)
        after = path.stat()
        if signature != (after.st_ino, after.st_size, after.st_mtime_ns):
            return None
        return book.uuid, digest

    return build_blueprint(
        lambda: current_user.id if current_user.is_authenticated and current_user.role_viewer() else None,
        resolve, lambda: Path(ub.app_DB_path).parent / 'reading-progress-v1.sqlite',
        lambda: str(Path(config.config_calibre_dir).resolve()))
