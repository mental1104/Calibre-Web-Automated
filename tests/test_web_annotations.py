import importlib.util
import sys
import types
from pathlib import Path
from uuid import uuid4
import pytest
from flask import Flask
from pypdf import PdfWriter

root = Path(__file__).parents[1]/'cps'
pkg = types.ModuleType('isolated_cps'); pkg.__path__=[str(root)];sys.modules['isolated_cps']=pkg
from isolated_cps.annotation_store import AnnotationStore, WebAnnotationStore, RevisionConflict
from isolated_cps.pdf_annotations import build_blueprint

@pytest.fixture
def setup(tmp_path):
    pdf=tmp_path/'original.pdf';writer=PdfWriter();writer.add_blank_page(width=612,height=792)
    with pdf.open('wb') as out: writer.write(out)
    db=tmp_path/'annotations.sqlite';user=['1'];book=['uuid-original']
    app=Flask(__name__);app.register_blueprint(build_blueprint(lambda n:(pdf,book[0]) if n==1 else None,lambda:user[0],lambda:str(db)))
    client=app.test_client();document=client.get('/api/annotations/v1/books/1/pdf').json
    url=f"/api/annotations/v1/books/1/pdf/{document['file_version']}"
    return client,db,user,book,document,url,pdf

def item(kind='highlight',text='Selected text'):
    return dict(id=str(uuid4()),kind=kind,rects=[[10,20,100,15]],text=text)

def body(items=None,base=0):
    return dict(schema_version=1,base_revision=base,mutation_id=str(uuid4()),items=items if items is not None else [item()])

def test_web_roundtrip_svg_and_idempotence(setup):
    client,db,user,book,doc,url,pdf=setup;before=pdf.read_bytes();payload=body()
    saved=client.put(url+'/web-pages/0',json=payload)
    assert saved.status_code==200 and saved.json['revision']==1
    assert client.put(url+'/web-pages/0',json=payload).json==saved.json
    assert client.get(url+'/web-pages').json['pages']==[dict(page=0,revision=1)]
    image=client.get(url+'/web-pages/0/svg?revision=1')
    assert image.status_code==200 and b'<rect' in image.data and 'sandbox' in image.headers['Content-Security-Policy']
    assert pdf.read_bytes()==before
    assert client.get(url+'/pages/0').json['revision']==0

def test_pencil_revision_is_not_modified(setup):
    client,db,user,book,doc,url,_=setup
    original=dict(schema_version=1,base_revision=0,mutation_id=str(uuid4()),geometry=doc['pages'][0],drawing='aW5r',svg='<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 612.0 792.0"></svg>')
    saved=client.put(url+'/pages/0',json=original).json
    client.put(url+'/web-pages/0',json=body())
    assert client.get(url+'/pages/0').json==saved

def test_cas_and_immutable_revisions(setup):
    client,_,_,_,_,url,_=setup
    first=client.put(url+'/web-pages/0',json=body()).json
    assert client.put(url+'/web-pages/0',json=body()).status_code==409
    assert client.put(url+'/web-pages/0',json=body([],1)).json['items']==[]
    assert b'<rect' in client.get(url+'/web-pages/0/svg?revision=1').data
    assert b'<rect' not in client.get(url+'/web-pages/0/svg?revision=2').data

def test_owner_book_file_and_bounds_isolation(setup):
    client,db,user,book,doc,url,_=setup
    client.put(url+'/web-pages/0',json=body())
    user[0]='2';assert client.get(url+'/web-pages').json['pages']==[]
    user[0]=None;assert client.get(url+'/web-pages/0').status_code==401
    user[0]='1';book[0]='newUUID';assert client.get(url+'/web-pages').json['pages']==[]
    assert client.get(url.replace(doc['file_version'],'0'*64)+'/web-pages/0').status_code==409
    assert client.get(url+'/web-pages/1').status_code==404

@pytest.mark.parametrize('bad',[
    dict(kind='script'),dict(rects=[[0,0,float('nan'),2]]),dict(rects=[[610,0,50,50]]),dict(rects=[[-1,0,1,1]]),
    dict(rects=[[0,0,0,1]]),dict(text='x'*1001),dict(rects=[]),dict(id='not-uuid'),dict(onclick='alert(1)')])
def test_rejects_unsafe_or_unbounded_objects(setup,bad):
    client,_,_,_,_,url,_=setup;entry=item();entry.update(bad)
    assert client.put(url+'/web-pages/0',json=body([entry])).status_code==400

def test_note_text_never_becomes_svg_markup(setup):
    client,_,_,_,_,url,_=setup
    text='<script>alert(1)</script><image href="https://evil.invalid"/>'
    saved=client.put(url+'/web-pages/0',json=body([item('note',text)])).json
    assert saved['items'][0]['text']==text
    assert '<script' not in saved['svg'] and '<image' not in saved['svg'] and text not in saved['svg']
