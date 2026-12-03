# 账号收藏

Web UI：书籍详情中点击“收藏书籍”或“取消收藏”，侧栏“我的收藏”支持书名/作者搜索与分页。iPad Build 14：侧栏“我的收藏”、详情爱心按钮、搜索/分页/下拉刷新。两端使用当前登录账号的同一份服务端状态。

记录位于 `/config/favorites-v1.sqlite`，按账号、书库路径及书籍 UUID 隔离；不修改书籍文件、评分或书架。接口为 `/api/mobile/v1/favorites` 与 `/api/mobile/v1/books/{id}/favorite`，协议细节见 `mobile/API-STATUS.md`。写入为显式布尔状态，重复请求不会反向切换；不同设备以最后完成的写入为准。客户端需联网，失败可重试。

## 验证与部署

- `python -m pytest --noconftest tests/test_favorites.py -q`：12 项通过，含持久化、重复提交、账号/书库/UUID 隔离、认证、CSRF、非法参数。
- `swift test --package-path mobile`：60 项通过，含新增收藏读写、代理子路径、CSRF、分页搜索及错误响应验证。
- 容器内真实应用集成：配置数据库使用临时副本，读取正式书目验证模板渲染、收藏/列表/搜索/取消和 CSRF；不改变正式收藏记录。
- iPad：覆盖安装同 bundle 的 Build 14；检查结果在本次 Mac 工作区 `outputs/ipad-favorites-check.json`。应用内检查使用虚构书目，不等同于真实账号下的 UI 点击验收。

NAS 部署使用既有固定镜像，向 `services/calibre-web-automated/compose.yaml` 添加 `favorites.py`、两个详情/导航模板、新收藏模板及 JS 的只读挂载。`main.py` 注册收藏 blueprint，保留原有阅读/批注/转换集成。原文件及 compose 备份在 `/volume2/workflow/code/apps/calibre-favorites-backup-20261202`。

总 compose 因无关 ignis 的 env 文件缺失无法展开；本次使用原项目名和独立服务配置重建这一项：

```sh
docker compose -p home -f /volume2/workflow/code/infra/homelab-services/services/calibre-web-automated/compose.yaml up -d --no-deps calibre-web-automated
```

回滚时先恢复备份的源码及 compose，再用同一命令重建。保留 `favorites-v1.sqlite` 即可保留已建立的收藏记录。
