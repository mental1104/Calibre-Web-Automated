"""EPUB CFI highlights, scoped to the original file and authenticated reader."""
import hashlib
import json
import re
import sqlite3
from pathlib import Path
from uuid import UUID
from flask import Blueprint, Response, current_app, jsonify, request
from .annotation_store import AnnotationStore, RevisionConflict

COLORS = ('yellow', 'green', 'blue', 'pink')

def validate_items(items):
    if not isinstance(items, list) or len(items) > 2000:
        raise ValueError('invalid_highlights')
    ids = set()
    for item in items:
        if not isinstance(item, dict) or set(item) != {'id', 'cfi', 'text', 'color'}:
            raise ValueError('invalid_highlight')
        try:
            identifier = str(UUID(item['id']))
        except (ValueError, TypeError, AttributeError):
            raise ValueError('invalid_highlight_id')
        if identifier in ids:
            raise ValueError('duplicate_highlight')
        ids.add(identifier)
        cfi, text, color = item['cfi'], item['text'], item['color']
        if not isinstance(cfi, str) or len(cfi) > 2048 or not re.fullmatch(r'epubcfi\([^\x00-\x1f<>]+\)', cfi) or ',' not in cfi:
            raise ValueError('invalid_cfi_range')
        if not isinstance(text, str) or not 1 <= len(text) <= 2000 or color not in COLORS:
            raise ValueError('invalid_highlight')
    return items

class EPUBHighlightStore(AnnotationStore):
    def __init__(self, path):
        super().__init__(path)
        with self.connection() as connection:
            connection.execute('''CREATE TABLE IF NOT EXISTS epub_highlights (
                owner TEXT NOT NULL, book TEXT NOT NULL, version TEXT NOT NULL,
                revision INTEGER NOT NULL, mutation TEXT NOT NULL, digest TEXT NOT NULL,
                envelope TEXT NOT NULL, PRIMARY KEY(owner,book,version,revision),
                UNIQUE(owner,book,mutation))''')

    def get(self, owner, book, version):
        with self.connection() as connection:
            row = connection.execute('SELECT envelope FROM epub_highlights WHERE owner=? AND book=? AND version=? ORDER BY revision DESC LIMIT 1', (str(owner), book, version)).fetchone()
            return json.loads(row[0]) if row else dict(schema_version=1, revision=0, file_version=version, items=[])

    def save(self, owner, book, version, payload):
        try:
            mutation = str(UUID(payload['mutation_id']))
        except (KeyError, ValueError, TypeError, AttributeError):
            raise ValueError('invalid_mutation')
        base = payload.get('base_revision')
        if type(base) is not int or base < 0 or payload.get('schema_version') != 1:
            raise ValueError('invalid_revision')
        items = validate_items(payload.get('items'))
        digest = hashlib.sha256(json.dumps(payload,sort_keys=True,allow_nan=False).encode()).hexdigest()
        with self.connection() as connection:
            connection.execute('BEGIN IMMEDIATE')
            old = connection.execute('SELECT * FROM epub_highlights WHERE owner=? AND book=? AND mutation=?', (str(owner),book,mutation)).fetchone()
            if old:
                if old['digest'] != digest or old['version'] != version:
                    raise ValueError('mutation_reused')
                return json.loads(old['envelope'])
            current = connection.execute('SELECT MAX(revision) FROM epub_highlights WHERE owner=? AND book=? AND version=?',(str(owner),book,version)).fetchone()[0] or 0
            if current != base:
                raise RevisionConflict(current)
            envelope = dict(schema_version=1,revision=current+1,file_version=version,items=items)
            connection.execute('INSERT INTO epub_highlights VALUES(?,?,?,?,?,?,?)',(str(owner),book,version,current+1,mutation,digest,json.dumps(envelope,allow_nan=False)))
            return envelope

def build_blueprint(resolve, identity, database):
    api = Blueprint('epub_annotations',__name__,url_prefix='/api/annotations/v1')
    def context(book_id, version=None):
        owner = identity()
        if owner is None: return None,(jsonify(error='authentication_required'),401)
        source = resolve(book_id)
        if source is None: return None,(jsonify(error='book_not_found'),404)
        path, book = source
        stat = path.stat()
        with path.open('rb') as handle: digest = hashlib.file_digest(handle,'sha256').hexdigest()
        after = path.stat()
        if (stat.st_ino,stat.st_size,stat.st_mtime_ns) != (after.st_ino,after.st_size,after.st_mtime_ns):
            return None,(jsonify(error='epub_changing'),409)
        if version is not None and version != digest: return None,(jsonify(error='epub_version_changed',file_version=digest),409)
        return (str(owner),book,digest),None
    @api.after_request
    def private(response):
        response.headers['Cache-Control']='private, no-store';response.headers['X-Content-Type-Options']='nosniff';return response
    @api.errorhandler(ValueError)
    def invalid(error): return jsonify(error=str(error)),400
    @api.get('/books/<int:book_id>/epub')
    def metadata(book_id: int) -> Response | tuple[Response, int]:
        """读取 book_id 的文件、账号身份与新令牌；返回私有 JSON 或授权错误，不写入批注。"""
        value,error=context(book_id)
        if error:return error
        owner,book,version=value
        from flask_wtf.csrf import generate_csrf
        return jsonify(book_uuid=book,file_version=version,owner=owner,
                       csrf_token=generate_csrf() if 'csrf' in current_app.extensions else None)
    @api.route('/books/<int:book_id>/epub/<version>/highlights',methods=['GET','PUT'])
    def highlights(book_id,version):
        value,error=context(book_id,version)
        if error:return error
        owner,book,version=value;store=EPUBHighlightStore(database())
        if request.method=='GET':return jsonify(store.get(owner,book,version))
        if request.content_length is None or request.content_length>2_000_000:return jsonify(error='payload_too_large'),413
        payload=request.get_json(silent=True)
        if not isinstance(payload,dict):return jsonify(error='invalid_payload'),400
        try:return jsonify(store.save(owner,book,version,payload))
        except RevisionConflict as conflict:return jsonify(error='revision_conflict',revision=conflict.revision),409
    return api

def create_blueprint():
    from . import calibre_db,config,ub
    from .cw_login import current_user
    def resolve(book_id):
        book=calibre_db.get_filtered_book(book_id)
        if book is None or config.config_use_google_drive:return None
        data=calibre_db.get_book_format(book_id,'EPUB')
        if data is None:return None
        root=Path(config.config_calibre_dir).resolve();path=(root/book.path/(data.name+'.epub')).resolve()
        if not path.is_relative_to(root) or not path.is_file():return None
        # Match the same cached container repair used by /show without touching the original.
        from .web import _repair_epub_container_if_needed
        repaired=_repair_epub_container_if_needed(book_id,str(path))
        return (Path(repaired) if repaired else path,book.uuid)
    return build_blueprint(resolve,lambda:current_user.id if current_user.is_authenticated and current_user.role_viewer() else None,lambda:str(Path(ub.app_DB_path).parent/'epub-annotations-v1.sqlite'))
