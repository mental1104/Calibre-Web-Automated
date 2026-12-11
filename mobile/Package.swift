// swift-tools-version: 5.9
import PackageDescription

// 登录适配独立于 SwiftUI，以便在服务端重构前后单独验证协议。
let package = Package(
    name: "LibraryConnection",
    defaultLocalization: "en",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "LibraryConnection", targets: ["LibraryConnection"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .systemLibrary(name: "CZlib"),
        .target(name: "LibraryConnection", dependencies: ["CSQLite", "CZlib"], resources: [.process("Resources/en.lproj"), .process("Resources/zh-Hans.lproj"), .process("Resources/zh-Hant.lproj"), .copy("Resources/EPUBReader")]),
        .testTarget(name: "LibraryConnectionTests", dependencies: ["LibraryConnection"])
    ]
)
