import SwiftUI

/// 复用 Web caliBlur 的炭灰、琥珀色和半透明表面，集中约束移动端视觉层。
enum LibraryStyle {
    static let background = Color(red: 0.075, green: 0.085, blue: 0.10)
    static let sidebar = Color(red: 0.086, green: 0.098, blue: 0.118)
    static let surface = Color(red: 0.12, green: 0.135, blue: 0.155)
    static let accent = Color(red: 0.90, green: 0.565, blue: 0.16)
    static let border = Color.white.opacity(0.09)
}

/// 原生品牌标识，用于登录页和侧栏；文字保持可访问，图标仅作装饰。
struct LibraryBrand: View {
    /// 返回琥珀色图标和两行品牌名，不引入额外图片加载。
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "books.vertical.fill")
                .font(.title2).foregroundStyle(LibraryStyle.accent)
                .frame(width: 48, height: 48)
                .background(LibraryStyle.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Calibre-Web").font(.headline)
                Text("AUTOMATED").font(.caption2.weight(.semibold)).tracking(2)
                    .foregroundStyle(LibraryStyle.accent)
            }
        }
        // 品牌属于装饰标识，限制其最大字号，防止固定宽度侧栏将名称逐字折断。
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}

extension View {
    /// 将内容置于统一的圆角表面，边框在深色背景下区分相邻卡片。
    /// - Returns: 保留原有尺寸和可访问语义的卡片视图。
    func libraryPanel() -> some View {
        background(LibraryStyle.surface, in: RoundedRectangle(cornerRadius: 20))
            .overlay {
                RoundedRectangle(cornerRadius: 20).strokeBorder(LibraryStyle.border, lineWidth: 1)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}
