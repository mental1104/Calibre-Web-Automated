# Calibre Web Automated Fork 工作约定

## Mac mini 开发与构建

- 日常开发、编译和测试在 Mac mini 内置 SSD 的 `~/Developer/Calibre-Web-Automated` 进行，可用原生 code-server 编辑。`dev` 是日常工作分支。图书管理归档保留在独立工作树，动手前核对分支、提交和未提交改动。NAS 负责生产服务和书库数据。
- 服务端及 Web 按仓库现有测试入口验证，使用独立配置、测试库和样本书籍。LibraryPad 使用原生 Xcode，先运行 `swift test --package-path mobile`，再按改动范围验证 iPad 构建和客户端行为。并行 Xcode 构建使用独立 DerivedData，同一设备的安装测试串行执行。
- 构建缓存和交付产物放在内置 SSD，按组件、目标平台和构建配置隔离，并从 Git 排除。复用有效缓存，清理本轮失效的临时产物，保留验收和回退所需文件。

## NAS 镜像与生产部署

- 用仓库的 Dockerfile 在 Mac mini 上构建 NAS 镜像。使用 Apple Container 时显式指定 `linux/amd64`，核对基础镜像、Calibre、原生 Python 依赖及转换工具的架构。正式交付前在目标平台验证镜像启动和本次变更涉及的路径。
- 在 Mac 上使用 `regctl` 将 OCI 归档转换为 NAS Docker 可用 `docker load` 导入的镜像归档，保留镜像配置和层。随归档记录来源 HEAD、未提交变更、目标平台、镜像标识和 SHA-256。Unimich 的导出脚本只接受自身镜像标签，Calibre 采用同样的转换流程。
- 获授权上线时，先核对 Homelab Compose 实际使用的镜像、只读代码覆盖和书库挂载。确认覆盖文件与本次产物对应，避免旧文件遮住新镜像中的实现。传到 NAS 后核对 SHA-256 和导入的镜像平台，用 Homelab 的 `nas-manage.sh` 以无构建方式更新本次涉及的服务。
- 部署前记录旧镜像及覆盖文件版本。部署后核对实际运行的镜像、健康状态，以及受影响的 Web 或 LibraryPad 行为。涉及配置、书库或批注数据库迁移时，另行确认授权、备份和回退方案。凭据、生产数据及用户资料留在主机私有目录。

## iPhone 与 iPad 效果展示

- 涉及 iOS 或 iPadOS 的改动，完成后除 commit 和 push 外，还必须在标准输出（交付回复）中直接展示 iPhone 和 iPad 改动后的实际运行效果截图，并注明设备和场景；不能仅提供截图文件路径或文字说明。
