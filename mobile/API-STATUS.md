# 服务端 API 现状

2026-12-01 更新：新增认证的云端转换、队列和桌面批注接口，已部署并通过真实 iPad 会话验证。协议和限制见 [CLOUD-CONVERSIONS.md](CLOUD-CONVERSIONS.md)。以下是早期接口调研记录。

检查日期：2026-11-28。依据为本 fork 的 `9638d7a6` 源码；本次客户端开发未修改服务端。源码结论与现网运行状态分开记录，未验证全部接口在生产部署中的可用性。

## 当前接口分布

现有接口主要服务于网页、OPDS、Kobo 和 KOReader，没有发现覆盖移动端全部需求的统一、版本化 JSON API。路径中出现 `/api/v3` 的 Reading Services 实现属于 Kobo 兼容及代理逻辑，不能据此视作通用移动端 API。

| 能力 | 代表接口 | 认证与响应 | 移动端使用边界 |
| --- | --- | --- | --- |
| 网页登录 | `GET /login`、`POST /login` | HTML 表单、CSRF、会话 Cookie；成功后重定向，错误密码也可返回 200 HTML | 本次登录适配使用；必须额外验证受保护资源 |
| 网页退出 | `GET /logout` | 网页会话 | 当前 Disconnect 只清理本地会话 |
| OPDS 浏览与搜索 | `GET /opds`、`GET /opds/search` | HTTP Basic；开启匿名浏览时可提供访客目录；主要为 Atom/XML | 适合目录发现，不能代替登录会话或管理 API |
| OPDS 下载与封面 | `GET /opds/download/<book_id>/<book_format>/`、`GET /opds/cover/<book_id>` | OPDS 认证及下载权限检查 | 可获取内容，需遵循账号权限 |
| Companion 元数据 | `GET /ajax/book/<uuid>` | HTTP Basic，JSON 模板；未找到书籍时返回空响应 | 与网页 `/ajax/listbooks` 的认证方式不同 |
| 书库列表 | `GET /ajax/listbooks` | 登录会话，JSON；支持 offset、limit、search、sort、order | 本次用 limit=1 验证会话；响应包含 totalNotFiltered、total、rows |
| 网页内容 | `GET /cover/<book_id>`、`GET /show/<book_id>/<format>`、`GET /download/<book_id>/<format>` | 网页认证或配置允许的匿名访问，响应为图片或文件 | 不能把 HTML `/read` 页面当作原生阅读 API |
| 元数据编辑与导入 | `POST /admin/book/<book_id>`、`POST /upload`、`POST /ajax/editselectedbooks` | 登录、对应权限及 CSRF；混合表单、上传和网页/AJAX 响应 | 需要逐项建立请求及错误契约 |
| 书架 | `/shelf/create`、`/shelf/add/<shelf_id>/<book_id>`、`/magicshelf` 等 | 网页会话及对应权限；响应随操作而异 | 尚未形成统一移动端资源模型 |
| 网页阅读位置 | `POST /ajax/bookmark/<book_id>/<book_format>` | 登录会话、CSRF、表单字段 bookmark；成功为 201，清空为 204 | 每个用户、书籍及格式保存一个位置，不等于完整书签与批注集合 |
| KOReader 进度 | `GET /kosync/users/auth`、`GET /kosync/syncs/progress/<document>`、`PUT /kosync/syncs/progress` | KOSync 独立认证；功能关闭时返回 503 | document 和 progress 使用 KOReader 语义，需要与原生阅读位置建立映射 |
| Kobo 进度 | `/kobo/<auth_token>/v1/library/<book_uuid>/state` | Kobo token 和协议，GET/PUT | 可供研究，不能直接作为客户端统一同步协议 |
| Kobo 批注 | `/api/v3/content/<entitlement_id>/annotations` | 依赖 Kobo 配置与会话；GET 代理到 Kobo，PATCH 可截取并向 Hardcover 同步 | 不是本地通用批注 CRUD；不能声称已有独立的批注同步存储 |
| CWA 内部任务 | `/cwa-internal/*` 的内部端点 | 内部 token 与 loopback 检查 | 不向移动端暴露，不复用内部 token |

## 本次登录路径

1. 校验 HTTPS 服务器根地址，保留可选的反向代理路径前缀。
2. 在独立的临时 URLSession 中请求登录页，获取该会话的 Cookie 和 CSRF 表单值。
3. 以 URL 编码表单提交 username、password、csrf_token，不申请 remember_me。
4. 只允许同 HTTPS origin 重定向。返回登录页时判定认证未接受。
5. 读取 `/ajax/listbooks?limit=1&offset=0`，检查最终路径、JSON 类型及书库结构；通过后才进入已连接状态。空书库允许登录。

当前实现不保存密码、不记录响应正文，不绕过证书检查，也不接入 OAuth 或代理 SSO。用户输入 Guest 会在本地拒绝。网络错误、认证失败、限流及不符合预期的响应均保留失败状态。

## 后续 API 边界

目前的表单解析和 `/ajax/listbooks` 探测都封装在 `LibraryClient` 中，是兼容现有服务端的过渡实现。后续重构服务端时，应提供明确的登录、当前用户及权限接口，替换表单适配；身份和错误语义不应继续依赖网页重定向。

完整阅读功能还需要定义书籍及格式的稳定标识、阅读位置、批注锚点、按用户隔离的数据、离线修改和冲突处理。现有 Kobo/KOReader 协议提供了参考实现，但本次未验证其可直接复用，也未新增这些接口。

## 源码依据

- [网页登录与书库接口](../cps/web.py)：login、login_post、list_books、set_bookmark、read_book。
- [登录表单](../cps/templates/login.html)：CSRF、用户名密码及标准登录开关。
- [认证装饰器](../cps/usermanagement.py)：verify_password、requires_basic_auth_if_no_ano、user_login_required。
- [OPDS 与 Companion 接口](../cps/opds.py)：feed_index、opds_download_link、get_metadata_calibre_companion。
- [编辑与上传](../cps/editbooks.py)、[书架](../cps/shelf.py)。
- [KOSync](../cps/progress_syncing/protocols/kosync.py)、[Kobo](../cps/kobo.py)、[Reading Services](../cps/readingservices.py)。
- [蓝图注册](../cps/main.py)：Kobo 与 Reading Services 条件注册。
- [内部接口守卫](../cps/internal_api.py)：internal_only。

## 验证边界

登录适配已通过 11 项离线 HTTP 响应桩测试；这不等于真实服务登录验收，也不覆盖 Cookie 的真实 HTTP 往返或 Apple 平台行为。现网仅验证无凭据 GET：登录页返回 200 HTML，受保护书库列表返回 302。未提交真实凭据，未变更生产配置或书库。

iPad 的 Apple SDK 编译、模拟器与真机登录、会话保持、横竖屏及分屏验收仍待完成。iPhone 入口须在 iPad 功能验证通过后再增加。

## Favorites v1 (2026-12-02)

Authenticated cookie session and existing CSRF protection are required. Paths retain the configured reverse-proxy prefix.

| Method | Path | Response |
| --- | --- | --- |
| GET | `/api/mobile/v1/favorites?search=&offset=0&limit=30` | `{total,totalNotFiltered,rows:[LibraryBook]}`; title/author search, stable title/id order, maximum limit 100 |
| GET | `/api/mobile/v1/books/{id}/favorite` | `{book_id,favorite}` for a currently visible book |
| PUT | `/api/mobile/v1/books/{id}/favorite` | JSON `{favorite:true/false}` and `X-CSRFToken`; returns authoritative state |

Rows follow current account visibility. State is private to the account, library and book UUID; deleting a book does not transfer favorites to a reused integer ID. A repeated PUT has the same effect. Responses use `Cache-Control: private, no-store`. Missing authentication returns 401; missing/inaccessible books return 404; malformed payload/pagination or missing CSRF return 400. Latest completed write wins between devices. No offline mutation queue is implemented.

## Reading progress v1 (2026-12-02)

`GET /api/mobile/v1/books/{id}/reading` returns `{book_uuid,latest,formats}` for current PDF/EPUB bytes. `GET/PUT /api/mobile/v1/books/{id}/reading/{PDF|EPUB}` reads/saves a per-format snapshot keyed by account, library, book UUID and file SHA-256. Snapshot fields: `book_uuid`, `format`, `file_version`, `revision`, `locator`, `progress`, `updated_at`. PDF locator: zero-based `page`, `page_count`, normalized crop-box `x/y`; EPUB locator: `cfi`. Progress may be null while EPUB text locations are being generated. GET may also return a refreshed `csrf_token`, which is used only in memory.

PUT uses an explicit `file_version`, `base_revision`, unique `mutation_id`, `locator` and `progress`; standard CSRF headers are required. A replay returns its original result. A stale base returns 409 `progress_conflict` with `current`; changed bytes return 409 `file_changed`. Clients retain an immutable pending request and the newest draft locally until confirmed, then ask for explicit conflict resolution. A CSRF-related 400 refreshes the token with GET and retries the identical mutation once. Existing local iPad positions are retained as the first-open fallback.
