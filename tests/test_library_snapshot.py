"""Wire contract for the complete offline metadata generation."""
import sys
import types
from copy import deepcopy
from pathlib import Path
from flask import Flask

package=types.ModuleType('snapshot_test_cps');package.__path__=[str(Path(__file__).parents[1]/'cps')];sys.modules[package.__name__]=package
from snapshot_test_cps.library_snapshot import build_blueprint


def test_snapshot_requires_identity_and_revision_covers_metadata():
    owner=[None];calls=[]
    value={'library_id':'library','owner_id':'1','books':[{'title':'book','metadata':{'isbn':'123'}}],'shelves':[],'categories':{}}
    def snapshot():calls.append(1);return deepcopy(value)
    app=Flask(__name__);app.register_blueprint(build_blueprint(lambda:owner[0],snapshot));client=app.test_client()
    denied=client.get('/api/mobile/v1/library-snapshot')
    assert denied.status_code==401 and not calls
    assert denied.headers['Cache-Control']=='private, no-store'
    owner[0]='1';first=client.get('/api/mobile/v1/library-snapshot');second=client.get('/api/mobile/v1/library-snapshot')
    assert first.status_code==200 and first.json['schema_version']==1
    assert first.json['revision']==second.json['revision']
    value['books'][0]['metadata']['isbn']='changed'
    assert client.get('/api/mobile/v1/library-snapshot').json['revision']!=first.json['revision']
    assert first.headers['Cache-Control']=='private, no-store'
