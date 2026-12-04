"""Private, account-scoped favorites shared by the web and native clients."""
import sqlite3
from pathlib import Path
from contextlib import closing
from flask import Blueprint, jsonify, request


class FavoriteStore:
    def __init__(self, path):
        self.path = str(path)
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            connection.execute("""CREATE TABLE IF NOT EXISTS favorites (
                owner TEXT NOT NULL, library TEXT NOT NULL, book TEXT NOT NULL,
                PRIMARY KEY(owner, library, book))""")
            connection.commit()

    def books(self, owner, library):
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            return [row[0] for row in connection.execute(
                'SELECT book FROM favorites WHERE owner=? AND library=?', (str(owner), library))]

    def set(self, owner, library, book, favorite):
        with closing(sqlite3.connect(self.path, timeout=10)) as connection:
            with connection:
                if favorite:
                    connection.execute('INSERT OR IGNORE INTO favorites VALUES(?,?,?)', (str(owner), library, book))
                else:
                    connection.execute('DELETE FROM favorites WHERE owner=? AND library=? AND book=?', (str(owner), library, book))


def build_blueprint(identity, resolve, listing, database, library):
    api = Blueprint('favorites', __name__)

    @api.after_request
    def private(response):
        response.headers['Cache-Control'] = 'private, no-store'
        return response

    @api.route('/api/mobile/v1/favorites', methods=['GET'])
    def books():
        owner = identity()
        if owner is None:
            return jsonify(error='authentication_required'), 401
        try:
            offset = int(request.args.get('offset', 0))
            limit = int(request.args.get('limit', 30))
            if offset < 0 or not 1 <= limit <= 100:
                raise ValueError()
        except ValueError:
            return jsonify(error='invalid_pagination'), 400
        ids = FavoriteStore(database()).books(owner, library())
        return jsonify(listing(ids, request.args.get('search', '').strip(), offset, limit))

    @api.route('/api/mobile/v1/books/<int:book_id>/favorite', methods=['GET', 'PUT'])
    def state(book_id):
        owner = identity()
        if owner is None:
            return jsonify(error='authentication_required'), 401
        book = resolve(book_id)
        if book is None:
            return jsonify(error='book_not_found'), 404
        store = FavoriteStore(database())
        scope = library()
        if request.method == 'PUT':
            payload = request.get_json(silent=True)
            if not isinstance(payload, dict) or set(payload) not in ({'favorite'},{'favorite','book_uuid'}) or type(payload['favorite']) is not bool:
                return jsonify(error='invalid_favorite'), 400
            if 'book_uuid' in payload and payload['book_uuid'] != book:
                return jsonify(error='book_changed'),409
            store.set(owner, scope, book, payload['favorite'])
        return jsonify(book_id=book_id, favorite=book in store.books(owner, scope))

    return api


def create_blueprint():
    from . import calibre_db, config, db, ub
    from .cw_login import current_user
    from .render_template import render_title_template
    from .usermanagement import user_login_required
    from sqlalchemy import or_

    def listing(ids, search, offset, limit):
        query = calibre_db.session.query(db.Books).filter(calibre_db.common_filters(), db.Books.uuid.in_(ids))
        total = query.count()
        if search:
            pattern = '%' + search.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_') + '%'
            query = query.filter(or_(db.Books.title.ilike(pattern, escape='\\'),
                                     db.Books.authors.any(db.Authors.name.ilike(pattern, escape='\\'))))
        count = query.count()
        books = query.order_by(db.Books.sort, db.Books.id).offset(offset).limit(limit).all()
        return dict(total=count, totalNotFiltered=total, rows=[dict(
            id=book.id, uuid=book.uuid, title=book.title,
            authors=', '.join(author.name.replace('|', ',') for author in book.authors),
            series=book.series[0].name if book.series else None,
            series_index=book.series_index) for book in books])

    api = build_blueprint(
        lambda: current_user.id if current_user.is_authenticated and current_user.role_viewer() else None,
        lambda book_id: getattr(calibre_db.get_filtered_book(book_id), 'uuid', None), listing,
        lambda: Path(ub.app_DB_path).parent / 'favorites-v1.sqlite',
        lambda: str(Path(config.config_calibre_dir).resolve()))

    @api.route('/favorites')
    @user_login_required
    def page():
        return render_title_template('favorites.html', title='我的收藏', page='favorites')

    return api
