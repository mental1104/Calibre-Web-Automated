"""Authenticated conversion jobs using the existing Calibre worker, with durable request identities."""
import hashlib
import json
import os
import sqlite3
import threading
import time
from contextlib import contextmanager
from pathlib import Path
from uuid import UUID, uuid4

from flask import Blueprint, jsonify, request


class ConversionConflict(Exception):
    pass


class ConversionStore:
    def __init__(self, path, epoch=None):
        self.path = str(path)
        self.epoch = epoch or str(uuid4())
        self.lock = threading.RLock()
        with self.connection() as connection:
            connection.executescript('''
                CREATE TABLE IF NOT EXISTS jobs (
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, book_uuid TEXT NOT NULL,
                    book_id INTEGER NOT NULL, title TEXT NOT NULL, source TEXT NOT NULL,
                    target TEXT NOT NULL, make_primary INTEGER NOT NULL, epoch TEXT NOT NULL,
                    status TEXT NOT NULL, progress REAL NOT NULL DEFAULT 0,
                    error TEXT, created REAL NOT NULL, updated REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS requests (
                    owner TEXT NOT NULL, request_id TEXT NOT NULL, signature TEXT NOT NULL,
                    job_id TEXT NOT NULL, PRIMARY KEY(owner, request_id)
                );
                CREATE TABLE IF NOT EXISTS preferences (
                    owner TEXT NOT NULL, book_uuid TEXT NOT NULL, format TEXT NOT NULL,
                    PRIMARY KEY(owner, book_uuid)
                );
            ''')
            connection.execute("UPDATE jobs SET status='failed', error='server_restarted', updated=? WHERE epoch!=? AND status IN ('queued','running')", (time.time(), self.epoch))

    @contextmanager
    def connection(self):
        connection = sqlite3.connect(self.path, timeout=30)
        connection.row_factory = sqlite3.Row
        try:
            with connection:
                yield connection
        finally:
            connection.close()

    def reserve(self, owner, book, payload):
        signature = json.dumps([book['uuid'], payload['source'], payload['target'], payload['make_primary']], separators=(',', ':'))
        with self.lock, self.connection() as connection:
            connection.execute('BEGIN IMMEDIATE')
            old = connection.execute('SELECT * FROM requests WHERE owner=? AND request_id=?', (owner, payload['request_id'])).fetchone()
            if old:
                if old['signature'] != signature:
                    raise ConversionConflict('request_id_reused')
                return dict(connection.execute('SELECT * FROM jobs WHERE id=?', (old['job_id'],)).fetchone()), False
            existing = connection.execute("SELECT * FROM jobs WHERE book_uuid=? AND target=? AND status IN ('queued','running') LIMIT 1", (book['uuid'], payload['target'])).fetchone()
            if existing:
                if existing['owner'] != owner:
                    raise ConversionConflict('conversion_busy')
                job = dict(existing)
                if payload['make_primary'] and not job['make_primary']:
                    connection.execute('UPDATE jobs SET make_primary=1 WHERE id=?', (job['id'],))
                    job['make_primary'] = 1
            else:
                count = connection.execute("SELECT count(*) FROM jobs WHERE owner=? AND status IN ('queued','running')", (owner,)).fetchone()[0]
                if count >= 5:
                    raise ConversionConflict('queue_full')
                now = time.time()
                job = dict(id=str(uuid4()), owner=owner, book_uuid=book['uuid'], book_id=book['id'], title=book['title'], source=payload['source'], target=payload['target'], make_primary=int(payload['make_primary']), epoch=self.epoch, status='queued', progress=0, error=None, created=now, updated=now)
                columns = ','.join(job)
                connection.execute('INSERT INTO jobs ('+columns+') VALUES ('+','.join('?' for _ in job)+')', tuple(job.values()))
            connection.execute('INSERT INTO requests VALUES (?,?,?,?)', (owner, payload['request_id'], signature, job['id']))
            return job, existing is None

    def update(self, job_id, status, error=None):
        with self.lock, self.connection() as connection:
            job = connection.execute('SELECT * FROM jobs WHERE id=?', (job_id,)).fetchone()
            if job is None or (job['status'] in ('completed', 'failed') and job['status'] != status):
                return
            progress = 1 if status == 'completed' else job['progress']
            connection.execute('UPDATE jobs SET status=?, progress=?, error=?, updated=? WHERE id=?', (status, progress, error, time.time(), job_id))
            if status == 'completed' and job['make_primary'] and job['target'] == 'PDF':
                connection.execute('INSERT OR REPLACE INTO preferences VALUES (?,?,?)', (job['owner'], job['book_uuid'], 'PDF'))

    def get(self, owner, job_id):
        with self.connection() as connection:
            row = connection.execute('SELECT * FROM jobs WHERE owner=? AND id=?', (owner, job_id)).fetchone()
            return dict(row) if row else None

    def jobs(self, owner):
        with self.connection() as connection:
            return [dict(row) for row in connection.execute('SELECT * FROM jobs WHERE owner=? ORDER BY created DESC LIMIT 100', (owner,))]

    def preferred(self, owner, book_uuid):
        with self.connection() as connection:
            row = connection.execute('SELECT format FROM preferences WHERE owner=? AND book_uuid=?', (owner, book_uuid)).fetchone()
            return row[0] if row else None


def public_job(job):
    return {key: job[key] for key in ('id', 'book_id', 'book_uuid', 'title', 'source', 'target', 'status', 'progress', 'error', 'created', 'updated')}


def build_blueprint(store, identity, resolve, submit, worker_status, targets):
    api = Blueprint('mobile_conversions', __name__, url_prefix='/api/mobile/v1')

    @api.after_request
    def private(response):
        response.headers['Cache-Control'] = 'private, no-store'
        response.headers['X-Content-Type-Options'] = 'nosniff'
        return response

    def context(book_id=None):
        user = identity()
        if user is None:
            return None, None, (jsonify(error='authentication_required'), 401)
        book = resolve(book_id) if book_id is not None else None
        if book_id is not None and book is None:
            return None, None, (jsonify(error='book_not_found'), 404)
        return user, book, None

    def refresh(job):
        active, _ = worker_status()
        if job['id'] in active:
            job['progress'] = max(0, min(1, active[job['id']]))
        return public_job(job)

    @api.get('/books/<int:book_id>/conversion')
    def capability(book_id):
        user, book, error = context(book_id)
        if error:
            return error
        preferred = store.preferred(user['id'], book['uuid'])
        return jsonify(book_id=book_id, formats=sorted(book['formats']), sources=sorted(book.get('sources', book['formats'])), targets=sorted(targets),
                       can_convert=bool(user['can_edit'] and book['converter_ready']),
                       preferred_format=preferred if preferred in book['formats'] else None)

    @api.post('/books/<int:book_id>/conversions')
    def create(book_id):
        user, book, error = context(book_id)
        if error:
            return error
        if not user['can_edit']:
            return jsonify(error='conversion_forbidden'), 403
        payload = request.get_json(silent=True)
        if not isinstance(payload, dict) or request.content_length is None or request.content_length > 4096:
            return jsonify(error='invalid_payload'), 400
        try:
            request_id = str(UUID(payload['request_id']))
            source, target = payload['source'], payload['target']
            primary = payload.get('make_primary', False)
            if not isinstance(source, str) or not isinstance(target, str) or source not in book['formats'] or source not in book.get('sources', book['formats']) or target not in targets or source == target or type(primary) is not bool or (primary and target != 'PDF'):
                raise ValueError()
        except (KeyError, ValueError, TypeError, AttributeError):
            return jsonify(error='invalid_conversion'), 400
        if target not in book['formats'] and not book['converter_ready']:
            return jsonify(error='converter_unavailable'), 503
        try:
            with store.lock:
                job, fresh = store.reserve(user['id'], book, dict(request_id=request_id, source=source, target=target, make_primary=primary))
                if fresh:
                    if target in book['formats']:
                        store.update(job['id'], 'completed')
                    else:
                        try:
                            submit(job, book, user)
                        except Exception:
                            store.update(job['id'], 'failed', 'queue_submission_failed')
                return jsonify(refresh(store.get(user['id'], job['id']))), 202
        except ConversionConflict as error:
            return jsonify(error=str(error)), 409

    @api.get('/conversions')
    def queue():
        user, _, error = context()
        if error:
            return error
        result = []
        for job in store.jobs(user['id']):
            book = resolve(job['book_id'])
            if book and book['uuid'] == job['book_uuid']:
                result.append(refresh(job))
        _, summary = worker_status()
        return jsonify(jobs=result, queue=summary)

    @api.get('/conversions/<job_id>')
    def job(job_id):
        user, _, error = context()
        if error:
            return error
        value = store.get(user['id'], job_id)
        if value is None:
            return jsonify(error='job_not_found'), 404
        book = resolve(value['book_id'])
        if book is None or book['uuid'] != value['book_uuid']:
            return jsonify(error='job_not_found'), 404
        return jsonify(refresh(value))

    return api


def create_blueprint():
    from . import calibre_db, config, constants, ub, db
    from .cw_login import current_user
    from markupsafe import escape
    from .services.worker import WorkerThread, STAT_FINISH_SUCCESS, STAT_WAITING, STAT_STARTED
    from .tasks.convert import TaskConvert

    store = ConversionStore(Path(ub.app_DB_path).parent / 'mobile-conversions-v1.sqlite')
    targets = {item.upper() for item in constants.EXTENSIONS_CONVERT_TO}

    def identity():
        if not current_user.is_authenticated or not current_user.role_viewer():
            return None
        return dict(id=str(current_user.id), name=current_user.name, can_edit=current_user.role_edit())

    def resolve(book_id):
        book = calibre_db.get_filtered_book(book_id)
        if book is None or config.config_use_google_drive:
            return None
        root = Path(config.config_calibre_dir).resolve()
        formats = {}
        for data in book.data:
            path = (root / book.path / (data.name + '.' + data.format.lower())).resolve()
            if path.is_relative_to(root) and path.is_file():
                formats[data.format.upper()] = str(path)
        return dict(id=book.id, uuid=book.uuid, title=book.title, formats=formats, sources=set(formats).intersection(item.upper() for item in constants.EXTENSIONS_CONVERT_FROM),
                    converter_ready=os.path.isfile(config.config_converterpath) and os.access(config.config_converterpath, os.X_OK))

    def worker_status():
        active = {}
        summary = dict(queued=0, running=0)
        for item in WorkerThread.get_instance().tasks:
            if isinstance(item.task, TaskConvert):
                if item.task.stat == STAT_WAITING:
                    summary['queued'] += 1
                if item.task.stat == STAT_STARTED:
                    summary['running'] += 1
                job_id = getattr(item.task, 'mobile_job_id', None)
                if job_id is not None:
                    active[job_id] = float(item.task.progress)
        return active, summary

    class MobileConvert(TaskConvert):
        def run(self, worker):
            store.update(self.mobile_job_id, 'running')
            try:
                # A queued legacy conversion may have produced the target first. Never overwrite it.
                database = db.CalibreDB(expire_on_commit=False, init=True)
                try:
                    target_data = database.get_book_format(self.book_id, self.settings['new_book_format'])
                    target_exists = target_data is not None
                    destination = str(Path(config.config_calibre_dir) / database.get_book(self.book_id).path / (target_data.name + '.' + self.settings['new_book_format'].lower())) if target_data else self.file_path + '.' + self.settings['new_book_format'].lower()
                finally:
                    database.session.close()
                if target_exists or os.path.exists(self.file_path + '.' + self.settings['new_book_format'].lower()):
                    self._handleSuccess()
                else:
                    super().run(worker)
                if self.stat == STAT_FINISH_SUCCESS:
                    with open(self.source_path, 'rb') as source:
                        if hashlib.file_digest(source, 'sha256').hexdigest() != self.source_hash:
                            raise ValueError('source_changed')
                    if self.settings['new_book_format'] == 'PDF':
                        from pypdf import PdfReader
                        reader = PdfReader(destination)
                        if reader.is_encrypted or len(reader.pages) == 0:
                            raise ValueError('invalid_pdf')
                    store.update(self.mobile_job_id, 'completed')
                else:
                    store.update(self.mobile_job_id, 'failed', 'conversion_failed')
            except Exception:
                store.update(self.mobile_job_id, 'failed', 'conversion_failed')
                raise

    def submit(job, book, user):
        source = book['formats'][job['source']]
        with open(source, 'rb') as handle:
            digest = hashlib.file_digest(handle, 'sha256').hexdigest()
        task = MobileConvert(str(Path(source).with_suffix('')), job['book_id'],
                             '{} → {}: {}'.format(job['source'], job['target'], escape(book['title'])),
                             dict(old_book_format=job['source'], new_book_format=job['target']), None, user['name'])
        task.mobile_job_id = job['id']
        task.source_path = source
        task.source_hash = digest
        WorkerThread.add(user['name'], task)

    return build_blueprint(store, identity, resolve, submit, worker_status, targets)
