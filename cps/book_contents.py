"""Authenticated authoring of a book's shared embedded contents."""
import hashlib
from pathlib import Path

from flask import Blueprint, current_app, jsonify, request
from .contents_engine import ContentsConflict, preview, publish


def build_blueprint(identity, resolve, backup_root, render_page=None, update_sizes=None):
    api = Blueprint('book_contents', __name__)

    def context(book_id, write=False):
        access = identity()
        if access is None:
            return None, (jsonify(error='authentication_required'), 401)
        if not access:
            return None, (jsonify(error='edit_permission_required'), 403)
        source = resolve(book_id)
        if source is None:
            return None, (jsonify(error='book_not_found'), 404)
        if not source['files'] or source.get('unsupported'):
            return None, (jsonify(error='unsupported_contents_formats', formats=source.get('unsupported', [])), 400)
        return source, None

    @api.after_request
    def private(response):
        response.headers['Cache-Control'] = 'private, no-store'
        response.headers['X-Content-Type-Options'] = 'nosniff'
        return response

    @api.errorhandler(ContentsConflict)
    def conflict(error):
        return jsonify(error=str(error)), 409

    @api.errorhandler(ValueError)
    def invalid(error):
        return jsonify(error=str(error)), 400

    @api.route('/api/mobile/v1/books/<int:book_id>/contents', methods=['GET', 'PUT'])
    def contents(book_id):
        source, error = context(book_id, request.method == 'PUT')
        if error:
            return error
        if request.method == 'GET':
            from flask_wtf.csrf import generate_csrf
            return jsonify(title=source['title'], book_uuid=source['uuid'],
                           csrf_token=generate_csrf() if 'csrf' in current_app.extensions else None,
                           **preview(source['files']))
        if request.content_length is None or request.content_length > 1_000_000:
            return jsonify(error='payload_too_large'), 413
        payload = request.get_json(silent=True)
        if not isinstance(payload, dict) or set(payload) != {'operation_id','versions','entries'}:
            return jsonify(error='invalid_contents_payload'), 400
        try:
            result = publish(source['files'], payload, backup_root(source))
        except (TypeError, AttributeError):
            return jsonify(error='invalid_contents_payload'), 400
        if update_sizes:
            update_sizes(book_id, source['files'])
        return jsonify(result)

    @api.get('/books/<int:book_id>/contents')
    def editor(book_id):
        source, error = context(book_id)
        if error:
            return error
        return render_page(source, book_id)

    return api


def create_blueprint():
    from . import calibre_db, config, ub
    from .cw_login import current_user
    from .render_template import render_title_template

    def identity():
        if not current_user.is_authenticated:
            return None
        return bool(current_user.role_admin() or current_user.role_edit())

    def resolve(book_id):
        book = calibre_db.get_filtered_book(book_id)
        if book is None or config.config_use_google_drive:
            return None
        root = Path(config.config_calibre_dir).resolve()
        files, unsupported = {}, []
        for data in book.data:
            fmt = data.format.upper()
            if fmt not in ('PDF', 'EPUB'):
                unsupported.append(fmt)
                continue
            path = (root/book.path/(data.name+'.'+fmt.lower())).resolve()
            if not path.is_relative_to(root) or not path.is_file():
                return None
            files[fmt] = path
        return dict(title=book.title, uuid=book.uuid, library=str(root), files=files, unsupported=unsupported)

    def backups(source):
        key = hashlib.sha256((source['library']+'\n'+source['uuid']).encode()).hexdigest()
        return Path(ub.app_DB_path).parent/'book-contents-backups'/key

    def update_sizes(book_id, files):
        for fmt, path in files.items():
            calibre_db.get_book_format(book_id, fmt).uncompressed_size = path.stat().st_size
        calibre_db.session.commit()

    return build_blueprint(identity, resolve, backups,
        lambda source, book_id: render_title_template('book_contents.html', title='制作与同步目录',
            page='book_contents', book_id=book_id, book_title=source['title']), update_sizes)
