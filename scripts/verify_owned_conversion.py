"""在 Calibre 自带 Python 中核验实际导入的引擎源码，失败时阻止回退至冻结代码。"""
from __future__ import annotations

import os
from pathlib import Path

from calibre.constants import numeric_version
from calibre.ebooks.conversion.plugins import pdf_input


def main() -> None:
    """核对固定版本与模块路径；成功输出实际路径，无返回值，错配时抛出异常退出。"""
    source = os.environ.get('CALIBRE_DEVELOP_FROM')
    if not source:
        raise RuntimeError('CALIBRE_DEVELOP_FROM is required')
    expected = Path(source).resolve() / 'calibre/ebooks/conversion/plugins/pdf_input.py'
    actual = Path(pdf_input.__file__).resolve()
    if actual != expected or not expected.is_file():
        raise RuntimeError(f'Conversion engine source mismatch: {actual}')
    if numeric_version != (9, 1, 0):
        raise RuntimeError(f'Conversion engine version mismatch: {numeric_version}')
    print(f'Owned conversion engine verified: {actual}')


if __name__ == '__main__':
    main()
