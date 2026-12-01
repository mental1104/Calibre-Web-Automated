# Swift 移动端

本目录是 Calibre-Web Automated 配套 Swift 原生客户端的开发入口。当前先支持 iPadOS，待 iPad 功能验证通过后再增加 iPhone 入口。

## 功能范围

- 书库管理：浏览、搜索、筛选、书籍详情、元数据与封面编辑、书架整理、导入和下载。
- 阅读：在客户端内阅读书籍，支持离线使用；具体格式和阅读引擎后续确定。
- 批注：书签、高亮与笔记。
- 同步：在 iPhone 和 iPad 之间同步阅读进度、书签、高亮与笔记，具体同步及冲突处理规则后续确定。

## 服务端边界

当前以本仓库的 Calibre-Web Automated 服务端为基础。后续服务端可能采用其他语言重构，客户端与服务端之间应通过稳定、版本化的 API 通信，避免依赖服务端内部数据库结构、文件路径或网页实现。

现有接口的覆盖范围，以及阅读、批注和进度同步需要补充的接口，须在开发前核实。

最新阅读功能：[纵向滚动与横向纸张卷页](EPUB-PAGE-CURL.md)、[EPUB 阅读与文字高亮](EPUB-HIGHLIGHTS.md)、[PDF 手写批注](PDF-ANNOTATIONS.md)、[云端转换](CLOUD-CONVERSIONS.md)。

## 当前状态

已建立 `LibraryPad.xcodeproj`，最低系统版本为 iPadOS 17，`TARGETED_DEVICE_FAMILY = 2`，仅启用 iPad。

登录页包含服务器地址、用户名和密码、请求中状态及失败提示。登录成功后，通过受保护接口读取并显示当前账号可见的书籍数量，可断开本地连接返回登录页。

当前支持 HTTPS 地址下的标准账号密码登录，包括反向代理子路径。密码不持久化，提交完成后清空输入框；Cookie 仅留在当前内存会话，重启应用需要重新登录。OAuth、反向代理 SSO 和长期自动登录尚未实现。

- `App/`：SwiftUI iPad 入口、登录页和界面状态。
- `Sources/LibraryConnection/`：独立于 SwiftUI 的 CWA 登录适配。
- `Tests/LibraryConnectionTests/`：认证协议测试。
- [API-STATUS.md](API-STATUS.md)：服务端接口现状及使用边界。

## 验证状态

2026-11-28 使用 Swift 6.0.3 在 Linux 编译登录适配，11 项 HTTP 响应桩测试通过；SwiftUI 源码语法解析与 Xcode 工程 plist 校验通过。测试覆盖表单编码、CSRF、错误密码、访客、异常响应、限流及重定向策略。

这些检查不包含 Apple SDK 类型检查、iPad 模拟器运行、真实账号登录或真机验收。当前环境没有可用的 Xcode，不能据此宣称 iPad 已可用。现网仅做无凭据读取：`GET /login` 返回 200 HTML，受保护的 `GET /ajax/listbooks?limit=1&offset=0` 返回 302。

在具备 Xcode 15 或更新版本的 Mac 上，工程入口为 `LibraryPad.xcodeproj`，共享 Scheme 为 `LibraryPad`。iPad 验收需覆盖正确与错误密码、空书库、网络失败、断开后重登，以及横屏、竖屏、窄分屏和大字号。完成后再启用 iPhone。

书库管理、阅读、批注和进度同步仍属于完整目标范围，当前尚未实现。

## 2026-11-30 客户端更新

- 成功登录后，服务器地址、用户名和密码作为一个凭据条目保存在本机钥匙串，使用 `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`，不写入 UserDefaults 或 iCloud；表单密码提交后清空。
- App 重启自动用保存的凭据建立新的临时 Cookie 会话。网络失败保留凭据，可点 Reconnect with saved login 重试；主动 Disconnect 删除凭据，认证被拒绝时也清除失效凭据。
- 侧栏支持普通书架和智能列表，复用 `/opds/shelfindex`、`/opds/magicshelfindex` 与对应书目目录，遵循服务端账号权限和动态规则，不修改服务端或书库。
- 目录内支持分页、跨页标题/作者搜索、详情和下载。OPDS 不提供总数时显示已加载数量，仍有下一页时使用 `+`。当前不提供客户端创建或编辑规则。
- 兼容列表接口数值类型的 `series_index`，保留已有字符串缓存的可读性。
- 协议与下载测试共 32 项通过；真机编译通过。真实账号下的书架内容仍需用户登录确认。UI 自动化验收结果以本次 Mac 的运行记录为准。

本次验收：32 项协议/下载测试通过；iPad 真机完成 18 项应用内检查，包括跨进程自动登录、断网保留凭据、恢复后重连、断开清除、两类列表及书籍详情。测试使用隔离的虚构凭据与 HTTP 响应，不代表真实账号下书目内容已验收。UI 点击自动化受免费签名应用数量和 Mac 磁盘空间限制，未完成。

## 2026-12-01 PDF 阅读器

- 书籍详情的 Read PDF 会准备本地副本并直接打开；已有副本直接使用，离线书库的 Open book 复用同一个阅读器。
- 使用 PDFKit 的单页水平分页，左右滑动控制上一页和下一页；底部显示当前页/总页数。
- 支持 iPad 横屏、竖屏与画布尺寸变化，旋转时重新适配并保留当前页面；继续使用 PDFKit 原生缩放与文字选择。
- 本版不新增批注、跨启动阅读位置同步或 EPUB 阅读功能。

验证：iPad 真机编译、签名校验、安装和启动通过；9 项应用内检查验证实际 PDFKit 渲染、前后翻页、横竖屏画布尺寸变化后保留页码。模拟器的手势/旋转 UI 自动化因应用进程启动阻塞而未完成；真机检查不等于实际触摸或物理旋转验收。

## PDF 手写批注 v1（2026-12-01）

PDF 阅读器增加 Annotate / Read、实线笔颜色与粗细、局部擦除、逐页清空，以及 Sync。笔迹在本机按账号、书籍和 PDF 原始文件校验值隔离保存；同步时同时发布可继续编辑的 PencilKit 数据与 SVG。Web 阅读器可刷新、隐藏批注并继续选择原文。冲突会保留本机恢复副本并要求明确选择。详见 [接口、坐标与验收边界](PDF-ANNOTATIONS.md)。

已下载的旧 PDF 副本可能与原文件字节不同；出现版本不匹配提示时，从书籍详情移除本机 PDF 后重新点 Read PDF。原 PDF 和旧版本笔迹都不会被自动覆盖或迁移。

## 应用图标

`Assets.xcassets/AppIcon.appiconset` 直接采用主分支 README 品牌图标配套的 1024×1024 原图（来源提交 `b01828b5`），由 Xcode 生成 iPad 所需尺寸。Debug 与 Release 均配置 `AppIcon`，Build 12 起生效。
