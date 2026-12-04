"""Authenticated offline metadata snapshot; ebook bytes are downloaded separately."""
import hashlib
import json
from datetime import datetime, timezone
from pathlib import Path
from flask import Blueprint, jsonify


def build_blueprint(identity, snapshot):
    api=Blueprint('library_snapshot',__name__)
    @api.get('/api/mobile/v1/library-snapshot')
    def read():
        if identity() is None:return jsonify(error='authentication_required'),401
        value=snapshot();value['schema_version']=1
        value['revision']=hashlib.sha256(json.dumps(value,sort_keys=True,ensure_ascii=False).encode()).hexdigest()
        value['generated_at']=datetime.now(timezone.utc).timestamp()
        return jsonify(value)
    @api.after_request
    def private(response):
        response.headers['Cache-Control']='private, no-store'
        return response
    return api


def create_blueprint():
    from . import calibre_db,config,db,ub,magic_shelf
    from .cw_login import current_user
    from .library_categories import Category,CategoryStore
    from .favorites import FavoriteStore
    from sqlalchemy import or_
    def identity():
        return current_user.id if current_user.is_authenticated and current_user.role_viewer() else None
    def snapshot():
        library=str(Path(config.config_calibre_dir).resolve());folder=Path(ub.app_DB_path).parent
        store=CategoryStore(folder/'library-categories-v1.sqlite');enabled=store.enabled();assignments=store.assignments(library)
        visible=calibre_db.session.query(db.Books).filter(calibre_db.common_filters(include_domain=False)).options(
            *calibre_db._book_load_options()).order_by(db.Books.timestamp.desc(),db.Books.id.desc()).all()
        columns=calibre_db.session.query(db.CustomColumns).all()
        def scalar(value):
            return value if value is None or isinstance(value,(str,int,float,bool)) else value.isoformat() if hasattr(value,'isoformat') else str(value)
        visible=[book for book in visible if assignments.get(book.uuid,Category.BOOKS) in enabled];by_id={b.id:b for b in visible}
        favorites=set(FavoriteStore(folder/'favorites-v1.sqlite').books(str(current_user.id),library))
        accesses={row.book_uuid:row.accessed_at.replace(tzinfo=timezone.utc).timestamp() for row in ub.session.query(ub.BookAccess).filter(ub.BookAccess.user_id==int(current_user.id),ub.BookAccess.library==library)}
        rows=[]
        for book in visible:
            summary=dict(id=book.id,uuid=book.uuid,title=book.title,authors=', '.join(a.name.replace('|',',') for a in book.authors),series=book.series[0].name if book.series else None,series_index=str(book.series_index) if book.series else None)
            rows.append(dict(book=summary,category=assignments.get(book.uuid,Category.BOOKS).value,favorite=book.uuid in favorites,
                accessed_at=accesses.get(book.uuid),cover_version=str(book.last_modified),has_cover=bool(book.has_cover),
                description=book.comments[0].text if book.comments else '',publishers=[p.name for p in book.publishers],
                formats=[dict(name=data.format.upper(),bytes=data.uncompressed_size) for data in book.data],
                metadata=dict(tags=[t.name for t in book.tags],languages=[l.lang_code for l in book.languages],published_at=scalar(book.pubdate),
                    identifiers={i.type:i.val for i in book.identifiers},ratings=[r.rating for r in book.ratings],
                    added_at=scalar(book.timestamp),modified_at=scalar(book.last_modified),author_sort=book.author_sort,title_sort=book.sort,
                    custom_columns=[dict(id=c.id,label=c.label,name=c.name,datatype=c.datatype,
                        values=[dict(value=scalar(v.value),extra=scalar(getattr(v,'extra',None))) for v in getattr(book,'custom_column_'+str(c.id),[])]) for c in columns])))
        shelves=[]
        for kind,table in [('shelf',ub.Shelf),('magicshelf',ub.MagicShelf)]:
            for shelf in ub.session.query(table).filter(or_(table.is_public==1,table.user_id==current_user.id)).order_by(table.name,table.id):
                if Category(shelf.library_domain) not in enabled:continue
                rules=None
                if kind=='shelf':ids=[r.book_id for r in ub.session.query(ub.BookShelf).filter(ub.BookShelf.shelf==shelf.id).order_by(ub.BookShelf.order)]
                else:
                    rules=shelf.rules
                    condition=magic_shelf.build_query_from_rules(rules,user_id=shelf.user_id) if rules and rules.get('rules') else None
                    if rules and rules.get('rules') and condition is None:raise ValueError('invalid_smart_list_rule')
                    ids=[r[0] for r in calibre_db.session.query(db.Books.id).filter(condition).order_by(db.Books.timestamp.desc())] if condition is not None else []
                members=[by_id[i].uuid for i in ids if i in by_id and assignments.get(by_id[i].uuid,Category.BOOKS).value==shelf.library_domain]
                public_rules=rules if shelf.user_id==current_user.id or current_user.role_admin() else None
                shelves.append(dict(number=shelf.id,title=shelf.name,kind=kind,category=shelf.library_domain,members=members,rules=public_rules))
        return dict(library_id=hashlib.sha256(library.encode()).hexdigest(),owner_id=str(current_user.id),books=rows,shelves=shelves,
            categories=dict(categories=[dict(id=c.value,count=sum(r['category']==c.value for r in rows)) for c in enabled],can_edit=bool(current_user.role_edit() or current_user.role_admin()),can_admin=bool(current_user.role_admin())))
    return build_blueprint(identity,snapshot)
