import sys,types,hashlib
from pathlib import Path
from uuid import uuid4
import pytest
from flask import Flask
root=Path(__file__).parents[1]/'cps';pkg=types.ModuleType('epub_test_cps');pkg.__path__=[str(root)];sys.modules['epub_test_cps']=pkg
from epub_test_cps.epub_annotations import build_blueprint

@pytest.fixture
def setup(tmp_path):
    file=tmp_path/'original.epub';file.write_bytes(b'PK\x03\x04original fixture');user=['1'];book=['uuid-original']
    app=Flask(__name__);app.register_blueprint(build_blueprint(lambda n:(file,book[0]) if n==1 else None,lambda:user[0],lambda:str(tmp_path/'highlights.sqlite')))
    client=app.test_client();metadata=client.get('/api/annotations/v1/books/1/epub').json
    return client,user,book,file,f"/api/annotations/v1/books/1/epub/{metadata['file_version']}/highlights"

def item(**changes):
    value=dict(id=str(uuid4()),cfi='epubcfi(/6/2[ch1]!/4/2,/1:0,/1:20)',text='Selected words',color='yellow');value.update(changes);return value

def payload(items=None,base=0):return dict(schema_version=1,base_revision=base,mutation_id=str(uuid4()),items=items if items is not None else [item()])

def test_publication_idempotence_and_original_unchanged(setup):
    client,user,book,file,url=setup;before=file.read_bytes();body=payload()
    saved=client.put(url,json=body);assert saved.status_code==200 and saved.json['revision']==1
    assert client.put(url,json=body).json==saved.json
    assert client.get(url).json==saved.json and file.read_bytes()==before
    assert client.get(url).headers['Cache-Control']=='private, no-store'

def test_cas_delete_replay_and_mutation_reuse(setup):
    client,_,_,_,url=setup;body=payload();first=client.put(url,json=body).json
    assert client.put(url,json=payload()).status_code==409
    cleared=client.put(url,json=payload([],1)).json;assert cleared['revision']==2 and cleared['items']==[]
    assert client.put(url,json=body).json==first
    assert client.get(url).json==cleared
    body['items']=[];assert client.put(url,json=body).status_code==400

def test_user_book_and_replaced_file_are_isolated(setup):
    client,user,book,file,url=setup;client.put(url,json=payload())
    user[0]='2';assert client.get(url).json['items']==[]
    user[0]=None;assert client.get(url).status_code==401
    user[0]='1';book[0]='newUUID';assert client.get(url).json['items']==[]
    file.write_bytes(b'replaced');assert client.get(url).status_code==409

@pytest.mark.parametrize('change',[dict(cfi='<script>alert(1)</script>'),dict(cfi='epubcfi(/6/2)'),dict(cfi='epubcfi(/6/2,/1:0,/1:2)\x00'),dict(color='url(evil)'),dict(text='x'*2001),dict(id='bad'),dict(onclick='script')])
def test_invalid_objects_rejected(setup,change):
    client,_,_,_,url=setup
    assert client.put(url,json=payload([item(**change)])).status_code==400

def test_unicode_anchors_and_user_text_stay_data(setup):
    client,_,_,_,url=setup;entry=item(cfi='epubcfi(/6/2[章节一]!/4/2,/1:0,/1:20)',text='<img src=x onerror=alert(1)>')
    saved=client.put(url,json=payload([entry]));assert saved.status_code==200 and saved.json['items']==[entry]
