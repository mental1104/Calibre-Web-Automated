import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// 普通书架与按服务端规则动态计算的智能列表使用不同稳定标识。
public struct LibraryShelf: Identifiable, Hashable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable { case shelf, magicshelf }
    public let number: Int
    public let title: String
    public let kind: Kind
    public var id: String { "\(kind.rawValue)-\(number)" }
    public init(number: Int, title: String, kind: Kind) {
        self.number = number; self.title = title; self.kind = kind
    }
}

public struct LibraryShelfPage {
    public let books: [LibraryBook]
    public let nextOffset: Int?
}

/// 只消费 Atom 目录字段，不载入外部实体或网页内容。
final class ShelfFeed: NSObject, XMLParserDelegate {
    struct Entry {
        var title = ""
        var identifier = ""
        var authors: [String] = []
        var links: [(rel: String, href: String)] = []
    }
    private(set) var entries: [Entry] = []
    private(set) var next: String?
    private var current: Entry?
    private var elements: [String] = []
    private var text = ""
    private var validRoot = false

    static func decode(_ data: Data) throws -> ShelfFeed {
        // 拒绝 DTD，而非允许解析器展开内部实体。
        guard let xml = String(data: data, encoding: .utf8), !xml.contains("<!DOCTYPE") else {
            throw LibraryReadError.invalidResponse
        }
        let feed = ShelfFeed()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = feed
        guard parser.parse(), feed.validRoot else { throw LibraryReadError.invalidResponse }
        return feed
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if elements.isEmpty { validRoot = elementName == "feed" && namespaceURI == "http://www.w3.org/2005/Atom" }
        elements.append(elementName)
        text = ""
        if elementName == "entry" { current = Entry() }
        if elementName == "link", let href = attributes["href"] {
            let rel = attributes["rel"] ?? ""
            if current != nil { current?.links.append((rel, href)) }
            else if rel == "next" { next = href }
        }
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let parent = elements.dropLast().last
        if current != nil {
            if parent == "entry", elementName == "title" { current?.title = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parent == "entry", elementName == "id" { current?.identifier = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parent == "author", elementName == "name" { current?.authors.append(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
            if elementName == "entry", let entry = current { entries.append(entry); current = nil }
        }
        elements.removeLast()
        text = ""
    }
}
