"""Authenticated PDF annotation API. No Apple SDK or PDF rewriting on the server."""
import hashlib
import os
from functools import lru_cache
from pathlib import Path

from flask import Blueprint, Response, current_app, jsonify, request
from pypdf import PdfReader

from .annotation_store import AnnotationStore, WebAnnotationStore, RevisionConflict


@lru_cache(maxsize=16)
def _inspect_pdf(path, inode, size, modified):
    with open(path, 'rb') as handle:
        version = hashlib.file_digest(handle, 'sha256').hexdigest()
        handle.seek(0)
        reader = PdfReader(handle)
        if reader.is_encrypted:
            raise ValueError('encrypted_pdf')
        pages = []
        for page in reader.pages:
            crop, media = page.cropbox, page.mediabox
            box = [float(max(crop[0], media[0])), float(max(crop[1], media[1])),
                   float(min(crop[2], media[2])), float(min(crop[3], media[3]))]
            rotation = int(page.rotation) % 360
            width, height = box[2] - box[0], box[3] - box[1]
            if width <= 0 or height <= 0:
                raise ValueError('invalid_crop_box')
            pages.append(dict(width=width, height=height, crop_box=box, rotation=rotation,
                              coordinate_system='crop-top-left-unrotated-v1'))
    stat = os.stat(path)
    if (stat.st_ino, stat.st_size, stat.st_mtime_ns) != (inode, size, modified):
        raise ValueError('pdf_changing')
    return dict(file_version=version, page_count=len(pages), pages=pages)


def build_blueprint(resolve_pdf, user_id, database_path):
    """Inject ownership and library lookup for isolated HTTP contract tests."""
    api = Blueprint('pdf_annotations', __name__, url_prefix='/api/annotations/v1')

    def context(book_id, version=None):
        owner = user_id()
        if owner is None:
            return None, (jsonify(error='authentication_required'), 401)
        source = resolve_pdf(book_id)
        if source is None:
            return None, (jsonify(error='book_not_found'), 404)
        path, book_uuid = source
        stat = os.stat(path)
        document = _inspect_pdf(str(path), stat.st_ino, stat.st_size, stat.st_mtime_ns)
        if version is not None and document['file_version'] != version:
            return None, (jsonify(error='pdf_version_changed', file_version=document['file_version']), 409)
        return (str(owner), book_uuid, document), None

    @api.after_request
    def private(response):
        response.headers['Cache-Control'] = 'private, no-store'
        response.headers['X-Content-Type-Options'] = 'nosniff'
        return response

    @api.errorhandler(ValueError)
    def invalid(error):
        return jsonify(error=str(error)), 400

    @api.get('/books/<int:book_id>/pdf')
    def document_info(book_id: int) -> Response | tuple[Response, int]:
        """读取 book_id 的文件身份与当前账号；返回私有 JSON，供持久队列重放前校验。"""
        value, error = context(book_id)
        if error:
            return error
        owner, book, document = value
        from flask_wtf.csrf import generate_csrf
        return jsonify(book_uuid=book, owner=owner,
                       csrf_token=generate_csrf() if 'csrf' in current_app.extensions else None, **document)

    @api.get('/books/<int:book_id>/pdf/<version>/pages')
    def index(book_id, version):
        value, error = context(book_id, version)
        if error:
            return error
        owner, book, document = value
        return jsonify(pages=AnnotationStore(database_path()).pages(owner, book, version))

    @api.route('/books/<int:book_id>/pdf/<version>/pages/<int:page>', methods=['GET', 'PUT'])
    def annotation(book_id, version, page):
        value, error = context(book_id, version)
        if error:
            return error
        owner, book, document = value
        if page >= document['page_count']:
            return jsonify(error='page_not_found'), 404
        store = AnnotationStore(database_path())
        geometry = document['pages'][page]
        if request.method == 'GET':
            result = store.get(owner, book, version, page)
            return jsonify(result or dict(schema_version=1, revision=0, file_version=version,
                                          page=page, geometry=geometry, drawing='', svg=''))
        if request.content_length is None or request.content_length > 16_000_000:
            return jsonify(error='payload_too_large'), 413
        payload = request.get_json()
        if not isinstance(payload, dict):
            return jsonify(error='invalid_payload'), 400
        try:
            result = store.save(owner, book, version, page, payload, geometry)
        except RevisionConflict as conflict:
            return jsonify(error='revision_conflict', revision=conflict.revision), 409
        return jsonify(result)

    @api.get('/books/<int:book_id>/pdf/<version>/pages/<int:page>/svg')
    def svg(book_id, version, page):
        value, error = context(book_id, version)
        if error:
            return error
        owner, book, document = value
        if page >= document['page_count']:
            return jsonify(error='page_not_found'), 404
        revision = request.args.get('revision', type=int)
        if revision is None or revision < 1:
            return jsonify(error='revision_required'), 400
        result = AnnotationStore(database_path()).get(owner, book, version, page, revision)
        if result is None:
            return jsonify(error='annotation_not_found'), 404
        response = Response(result['svg'], content_type='image/svg+xml')
        response.headers['Content-Security-Policy'] = "sandbox; default-src 'none'; style-src 'none'"
        return response

    @api.get('/books/<int:book_id>/pdf/<version>/web-pages')
    def web_index(book_id, version):
        value, error = context(book_id, version)
        if error:
            return error
        owner, book, document = value
        return jsonify(pages=WebAnnotationStore(database_path()).pages(owner, book, version))

    @api.route('/books/<int:book_id>/pdf/<version>/web-pages/<int:page>', methods=['GET', 'PUT'])
    def web_annotation(book_id, version, page):
        value, error = context(book_id, version)
        if error:
            return error
        owner, book, document = value
        if page >= document['page_count']:
            return jsonify(error='page_not_found'), 404
        store = WebAnnotationStore(database_path())
        geometry = document['pages'][page]
        if request.method == 'GET':
            return jsonify(store.get(owner, book, version, page) or dict(schema_version=1, revision=0, file_version=version, page=page, geometry=geometry, items=[], svg=''))
        if request.content_length is None or request.content_length > 1_000_000:
            return jsonify(error='payload_too_large'), 413
        payload = request.get_json(silent=True)
        if not isinstance(payload, dict):
            return jsonify(error='invalid_payload'), 400
        try:
            return jsonify(store.save(owner, book, version, page, payload, geometry))
        except RevisionConflict as conflict:
            return jsonify(error='revision_conflict', revision=conflict.revision), 409

    @api.get('/books/<int:book_id>/pdf/<version>/web-pages/<int:page>/svg')
    def web_svg(book_id, version, page):
        value, error = context(book_id, version)
        if error:
            return error
        owner, book, document = value
        if page >= document['page_count']:
            return jsonify(error='page_not_found'), 404
        revision = request.args.get('revision', type=int)
        if revision is None or revision < 1:
            return jsonify(error='revision_required'), 400
        result = WebAnnotationStore(database_path()).get(owner, book, version, page, revision)
        if result is None:
            return jsonify(error='annotation_not_found'), 404
        response = Response(result['svg'], content_type='image/svg+xml')
        response.headers['Content-Security-Policy'] = "sandbox; default-src 'none'; style-src 'none'"
        return response

    return api


def create_blueprint():
    from . import calibre_db, config, ub
    from .cw_login import current_user

    def user():
        return current_user.id if current_user.is_authenticated and current_user.role_viewer() else None

    def resolve(book_id):
        book = calibre_db.get_filtered_book(book_id)
        if book is None or config.config_use_google_drive:
            return None
        data = calibre_db.get_book_format(book_id, 'PDF')
        if data is None:
            return None
        root = Path(config.config_calibre_dir).resolve()
        path = (root / book.path / (data.name + '.pdf')).resolve()
        if not path.is_relative_to(root) or not path.is_file():
            return None
        return path, book.uuid

    return build_blueprint(resolve, user, lambda: str(Path(ub.app_DB_path).parent / 'pdf-annotations-v1.sqlite'))
