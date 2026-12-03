# 仓库内电子书转换引擎

电子书转换源码和资源位于 `vendor/calibre`，基于 Calibre 9.1.0。Web、移动端转换队列、自动导入和批量转换均调用同一 `ebook-convert`；通过 `CALIBRE_DEVELOP_FROM` 加载本仓库源码。修改不再依赖安装时下载另一个 Python 转换插件。

## 源码与运行时

`vendor/calibre/UPSTREAM.json` 记录原始发行包地址、SHA-256、纳入目录和本地修改文件。`src` 包含格式输入、输出、重排、元数据、公共依赖和原生扩展源码；`resources` 包含转换资源，`recipes` 保留新闻配方源码。构建入口 `setup.py`、`setup`、`bypy`、格式说明及原始 `LICENSE`、`COPYRIGHT` 一同保留。桌面模块作为源码依赖保留，但服务器不启动桌面应用。

本次继续使用固定 Calibre 9.1.0 发行运行时中的启动器、Python、Qt、Poppler 和已编译原生扩展，没有重新编译这些二进制组件。其 Python 转换引擎和资源从本仓库加载；原生组件后续变更仍需按纳入的构建源码重新编译。此改动不表示已消除所有第三方构建依赖。

Dockerfile 将源码复制到 `/opt/cwa/calibre-source` 并核验实际导入路径；启动检查也会拒绝错误的源码路径。`CALIBRE_HEADLESS_SOURCE=1` 关闭开发模式下的桌面表单重编译，服务器使用固定运行时已有的表单。

已有部署可以合并 `compose.owned-converter.yaml`，并把 `CWA_CONVERTER_SOURCE` 设为本仓库 `vendor/calibre` 的绝对路径。挂载只读，路径缺失时不自动创建空目录。镜像内构建不需要此覆盖文件。

## PDF 目录传递

默认重排引擎从 PDF 提取器输出的 XML 复制书签树，生成指向 `page_N` 页锚点的 NCX；传统 `pdftohtml` 引擎使用 `pN` 锚点。后续 EPUB、AZW3、MOBI 输出插件消费同一中间目录。

- 保留原始标题、嵌套层级、重复目标和仅一两条书签的目录。
- 书签所在页不与前页合段；空白目标页保留锚点。
- 页码无效或目标丢失时转换失败，不输出看似成功的错误目录。
- 原文件没有书签时沿用 Calibre 原有转换行为，不推测扫描图片中的目录。
- 转换不会写入输入 PDF，也不会替换已经存在的书库格式。

## 验证

`tests/test_owned_conversion.py` 调用真实转换进程并独立读取生成的 EPUB。覆盖两种 PDF 引擎、中文及转义字符、嵌套、一两条书签、空白目录目标、无书签输入、错误目标拒绝，以及 AZW3/MOBI 往返后的目录。

将仓库只读挂载到 `/fork` 的验收容器中运行：

```sh
/lsiopy/bin/python3 /fork/tests/test_owned_conversion.py
```

验收环境设置 `CALIBRE_DEVELOP_FROM=/fork/vendor/calibre/src`、`CALIBRE_HEADLESS_SOURCE=1`。生产镜像默认排除 `tests`。测试只在系统临时目录写入合成 PDF 和输出文件，不读取正式账号或书库。

升级上游时先核对发行包及校验和，更新 `UPSTREAM.json`，重新应用列出的本地修改，再用同版运行时执行验收。原始代码及资源保持各文件许可证和作者声明。
