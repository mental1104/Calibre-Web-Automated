"""在应用边界验证管理命令的固定字段、身份快照和删除确认约束。"""
from pathlib import Path
import sys
import types
from uuid import uuid4
import pytest

package=types.ModuleType('management_contract_cps')
package.__path__=[str(Path(__file__).resolve().parents[1]/'cps')]
sys.modules[package.__name__]=package
from management_contract_cps.book_management import BookAction, BookOperation


class TestBookOperation:
    """命令必须只表达一种明确目标状态，不能混入其他操作的参数。"""
    @pytest.mark.parametrize('action',['favorite','unfavorite','read','unread','archive','unarchive'])
    def test_explicit_state_actions(self, action: str) -> None:
        """显式状态操作保留 UUID，不依赖客户端猜测服务器当前状态。"""
        identity=uuid4()
        value=BookOperation.parse({'action':action,'books':[{'id':1,'uuid':str(identity)}]})
        assert value.action==BookAction(action) and value.books[0].uuid==identity

    @pytest.mark.parametrize('extra',[{}, {'confirm_delete':False}, {'confirm_delete':1}, {'category':'books'}])
    def test_delete_requires_exact_confirmation(self, extra: dict[str,object]) -> None:
        """删除必须携带布尔 true 确认，不能把缺失字段或数字当成同意。"""
        with pytest.raises(ValueError):
            BookOperation.parse({'action':'delete','books':[{'id':1,'uuid':str(uuid4())}],**extra})

    @pytest.mark.parametrize('books',[[],[{'id':True,'uuid':'bad'}],[{'id':1,'uuid':'bad'}],[{'id':1,'uuid':str(uuid4()),'title':'untrusted'}]])
    def test_invalid_book_snapshot(self, books: list[dict[str,object]]) -> None:
        """拒绝空选择、布尔 ID、损坏 UUID 和多余快照字段。"""
        with pytest.raises(ValueError):
            BookOperation.parse({'action':'favorite','books':books})

    def test_duplicate_and_cross_action_fields(self) -> None:
        """同一资料不能重复执行，操作不能携带不适用的书架或类别参数。"""
        target={'id':1,'uuid':str(uuid4())}
        with pytest.raises(ValueError):BookOperation.parse({'action':'favorite','books':[target,target]})
        with pytest.raises(ValueError):BookOperation.parse({'action':'favorite','books':[target],'shelf_id':2})
        with pytest.raises(ValueError):BookOperation.parse({'action':'shelf_add','books':[target],'shelf_id':False})
        assert BookOperation.parse({'action':'delete','books':[target],'confirm_delete':True}).action==BookAction.DELETE
