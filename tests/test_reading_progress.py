import sys, types
from pathlib import Path
from uuid import uuid4
import pytest
from flask import Flask
pkg=types.ModuleType('reading_test_cps');pkg.__path__=[str(Path(__file__).parents[1]/'cps')];sys.modules[pkg.__name__]=pkg
from reading_test_cps.reading_progress import build_blueprint, ReadingStore

@pytest.fixture
def setup(tmp_path):
    owner=['1'];library=['library-a'];book=['uuid-a'];version=['a'*64];visible=[True]
    def resolve(n, fmt):
        return (book[0],version[0]) if n==1 and visible[0] else None
    app=Flask(__name__)
    path=tmp_path/'reading.sqlite'
    app.register_blueprint(build_blueprint(lambda:owner[0],resolve,lambda:path,lambda:library[0]))
    return app.test_client(),owner,library,book,version,visible,path


def body(base=0,fmt='PDF',**changes):
    value=dict(file_version='a'*64,base_revision=base,mutation_id=str(uuid4()),locator=dict(page=3,page_count=10,x=.5,y=.8) if fmt=='PDF' else dict(cfi='epubcfi(/6/2!/4/2:1)'),progress=.4)
    value.update(changes);return value


def test_two_devices_cas_replay_explicit_rewind_and_recent_format(setup):
    client,*_=setup;pdf='/api/mobile/v1/books/1/reading/PDF';epub='/api/mobile/v1/books/1/reading/EPUB'
    assert client.get(pdf).json['revision']==0
    first=body();saved=client.put(pdf,json=first).json
    assert saved['revision']==1
    assert client.put(pdf,json=first).json==saved
    stale=client.put(pdf,json=body());assert stale.status_code==409 and stale.json['current']==saved
    backwards=body(1,locator=dict(page=0,page_count=10,x=0,y=1),progress=.1)
    assert client.put(pdf,json=backwards).json['locator']['page']==0
    assert client.put(pdf,json=first).json==saved  # old retry cannot overwrite the newer snapshot
    assert client.get(pdf).json['revision']==2
    assert client.put(epub,json=body(fmt='EPUB',progress=None)).status_code==200
    summary=client.get('/api/mobile/v1/books/1/reading').json
    assert summary['latest']['format']=='EPUB' and len(summary['formats'])==2
    assert client.get(pdf).headers['Cache-Control']=='private, no-store'
    first['progress']=.5;assert client.put(pdf,json=first).status_code==400


def test_identity_visibility_new_bytes_and_auth_are_isolated(setup):
    client,owner,library,book,version,visible,path=setup;url='/api/mobile/v1/books/1/reading/PDF'
    assert client.put(url,json=body()).status_code==200
    assert ReadingStore(path).get('1','library-a','uuid-a','PDF','a'*64)['revision']==1
    owner[0]='2';assert client.get(url).json['revision']==0
    owner[0]='1';library[0]='other';assert client.get(url).json['revision']==0
    library[0]='library-a';book[0]='replacement';assert client.get(url).json['revision']==0
    book[0]='uuid-a';version[0]='b'*64
    assert client.get(url).json['revision']==0
    assert client.put(url,json=body()).json['error']=='file_changed'
    assert client.get('/api/mobile/v1/books/1/reading').json['latest'] is None
    visible[0]=False;assert client.get(url).status_code==404
    owner[0]=None;assert client.get(url).status_code==401
    assert client.get('/api/mobile/v1/books/1/reading').status_code==401


@pytest.mark.parametrize('changes',[{'base_revision':True},{'base_revision':-1},{'mutation_id':'bad'},{'progress':True},{'progress':1.1},{'progress':-1},{'locator':None},{'locator':{'page':10,'page_count':10,'x':0,'y':0}},{'locator':{'page':False,'page_count':10,'x':0,'y':0}},{'locator':{'page':1,'page_count':10,'x':2,'y':0}}])
def test_bad_pdf_position_never_writes(setup,changes):
    client=setup[0];url='/api/mobile/v1/books/1/reading/PDF'
    assert client.put(url,json=body(**changes)).status_code==400
    assert client.get(url).json['revision']==0


@pytest.mark.parametrize('locator',[{'cfi':'javascript:alert(1)'},{'cfi':'epubcfi(<script>)'},{'cfi':'epubcfi(/6/2\n)'},{'cfi':'epubcfi(/6/2)','page':1}])
def test_bad_epub_locator_rejected(setup,locator):
    assert setup[0].put('/api/mobile/v1/books/1/reading/EPUB',json=body(fmt='EPUB',locator=locator)).status_code==400


def test_csrf_uses_standard_app_protection(tmp_path):
    from flask_wtf import CSRFProtect
    from flask_wtf.csrf import generate_csrf
    app=Flask(__name__);app.secret_key='fixture';CSRFProtect(app)
    app.register_blueprint(build_blueprint(lambda:'1',lambda *a:('uuid','a'*64),lambda:tmp_path/'csrf.sqlite',lambda:'lib'))
    @app.get('/token')
    def token():return generate_csrf()
    client=app.test_client();url='/api/mobile/v1/books/1/reading/PDF'
    assert client.put(url,json=body()).status_code==400
    refreshed = client.get(url).json['csrf_token']
    assert client.put(url,json=body(),headers={'X-CSRFToken':refreshed}).status_code==200
