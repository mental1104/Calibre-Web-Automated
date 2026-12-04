import Foundation
import CryptoKit
import CSQLite

public struct SnapshotBook: Codable, Sendable {
    public let book: LibraryBook
    public let category: LibraryCategory
    public let favorite: Bool
    public let accessed_at: Double?
    public let cover_version: String
    public let has_cover: Bool
    public let description: String
    public let publishers: [String]
    public let formats: [LibraryFormat]
    public let metadata: SnapshotJSON
    public var detail: LibraryBookDetail {.init(book:book,description:BookDescription.plainText(description),publishers:publishers,formats:formats)}
}

public indirect enum SnapshotJSON: Codable, Sendable {
    case object([String:SnapshotJSON]),array([SnapshotJSON]),string(String),integer(Int64),number(Double),bool(Bool),null
    public init(from decoder:Decoder) throws {
        let c=try decoder.singleValueContainer()
        if c.decodeNil(){self = .null}
        else if let v=try? c.decode(Bool.self){self = .bool(v)}
        else if let v=try? c.decode(Int64.self){self = .integer(v)}
        else if let v=try? c.decode(Double.self){self = .number(v)}
        else if let v=try? c.decode(String.self){self = .string(v)}
        else if let v=try? c.decode([SnapshotJSON].self){self = .array(v)}
        else {self = .object(try c.decode([String:SnapshotJSON].self))}
    }
    public func encode(to encoder:Encoder) throws {
        var c=encoder.singleValueContainer()
        switch self {case .null:try c.encodeNil();case .bool(let v):try c.encode(v);case .integer(let v):try c.encode(v);case .number(let v):try c.encode(v);case .string(let v):try c.encode(v);case .array(let v):try c.encode(v);case .object(let v):try c.encode(v)}
    }
}
public struct SnapshotShelf: Codable, Sendable {
    public let number:Int
    public let title:String
    public let kind:LibraryShelf.Kind
    public let category:LibraryCategory
    public let members:[String]
    public let rules:SnapshotJSON?
    public var shelf:LibraryShelf {.init(number:number,title:title,kind:kind)}
}
public struct LibrarySnapshot: Codable, Sendable {
    public let schema_version:Int
    public let library_id:String
    public let owner_id:String
    public let revision:String
    public let generated_at:Double
    public let categories:LibraryCategories
    public let books:[SnapshotBook]
    public let shelves:[SnapshotShelf]
    public func validate() throws {
        let uuids=Set(books.map{$0.book.uuid}),ids=Set(books.map{$0.book.id})
        let enabled=Set(categories.categories.map(\.id))
        guard schema_version==1,!library_id.isEmpty,!owner_id.isEmpty,revision.count==64,generated_at.isFinite,
              categories.categories.first?.id == .books,enabled.count==categories.categories.count,
              categories.categories.allSatisfy({category in category.count==books.filter{$0.category==category.id}.count}),
              uuids.count==books.count,ids.count==books.count,
              books.allSatisfy({$0.book.id>0 && UUID(uuidString:$0.book.uuid) != nil && enabled.contains($0.category)}),
              Set(shelves.map{$0.shelf.id}).count==shelves.count,
              shelves.allSatisfy({enabled.contains($0.category) && Set($0.members).count==$0.members.count && Set($0.members).isSubset(of:uuids)}) else {throw LibraryReadError.invalidResponse}
    }
}
public struct LocalLibraryState: Codable, Sendable {
    public let libraryID:String
    public let ownerID:String
    public let revision:String
    public let syncedAt:Date
    public let categories:LibraryCategories
    public let count:Int
}
public struct LocalLibraryPage: Sendable {public let books:[LibraryBook];public let total:Int}
public struct LocalCoverRequest: Sendable {public let book:LibraryBook;public let version:String}
public struct LocalLibraryMutation: Sendable {public let book:LibraryBook;public let stamp:Double;public let favorite:Bool?}
public enum LocalLibraryError: Error {case storage}
public extension Notification.Name {
    static let libraryConnectionReady=Notification.Name("LibraryConnectionReady")
    static let libraryReconnectRequested=Notification.Name("LibraryReconnectRequested")
}

/// Each server/account has a separate database. Every screen queries this index; sync replaces a complete generation in one transaction.
public actor LocalLibraryStore {
    private let db:OpaquePointer
    public nonisolated static func location(server:URL,username:String,root:URL?=nil)->URL {
        let key=SHA256.hash(data:Data((server.absoluteString+"\n"+username).utf8)).map{String(format:"%02x",$0)}.joined()
        return (root ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]).appendingPathComponent("LibraryIndex/v1/\(key).sqlite")
    }
    public init(file:URL) throws {
        try FileManager.default.createDirectory(at:file.deletingLastPathComponent(),withIntermediateDirectories:true)
        var handle:OpaquePointer?
        guard sqlite3_open_v2(file.path,&handle,SQLITE_OPEN_CREATE|SQLITE_OPEN_READWRITE|SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK,let handle else {if let handle{sqlite3_close(handle)};throw LocalLibraryError.storage}
        sqlite3_busy_timeout(handle,5000)
        let schema="""
        PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS books(id INTEGER PRIMARY KEY,uuid TEXT NOT NULL UNIQUE,title TEXT NOT NULL,authors TEXT NOT NULL,category TEXT NOT NULL,favorite INTEGER NOT NULL,accessed REAL,ordinal INTEGER NOT NULL,summary BLOB NOT NULL,detail BLOB NOT NULL,metadata BLOB NOT NULL,cover_version TEXT NOT NULL,has_cover INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS book_browse ON books(category,favorite,accessed DESC,ordinal);
        CREATE TABLE IF NOT EXISTS shelves(id TEXT PRIMARY KEY,category TEXT NOT NULL,kind TEXT NOT NULL,payload BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS members(shelf TEXT NOT NULL,uuid TEXT NOT NULL,position INTEGER NOT NULL,PRIMARY KEY(shelf,uuid));
        CREATE TABLE IF NOT EXISTS covers(uuid TEXT PRIMARY KEY,version TEXT NOT NULL,data BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS favorite_outbox(uuid TEXT PRIMARY KEY,value INTEGER NOT NULL,stamp REAL NOT NULL);
        CREATE TABLE IF NOT EXISTS access_outbox(uuid TEXT PRIMARY KEY,stamp REAL NOT NULL);
        """
        guard sqlite3_exec(handle,schema,nil,nil,nil)==SQLITE_OK else {sqlite3_close(handle);throw LocalLibraryError.storage}
        db=handle
    }
    deinit {sqlite3_close(db)}
    private enum Value {case text(String),int(Int),real(Double),blob(Data),null}
    private func statement(_ sql:String,_ values:[Value]=[]) throws -> OpaquePointer {
        var p:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&p,nil)==SQLITE_OK,let p else {throw LocalLibraryError.storage}
        let transient=unsafeBitCast(-1,to:sqlite3_destructor_type.self)
        for (index,value) in values.enumerated() {
            let n=Int32(index+1),result:Int32
            switch value {
            case .text(let v):result=sqlite3_bind_text(p,n,v,-1,transient)
            case .int(let v):result=sqlite3_bind_int64(p,n,Int64(v))
            case .real(let v):result=sqlite3_bind_double(p,n,v)
            case .null:result=sqlite3_bind_null(p,n)
            case .blob(let v):result=v.withUnsafeBytes{sqlite3_bind_blob(p,n,$0.baseAddress,Int32(v.count),transient)}
            }
            if result != SQLITE_OK {sqlite3_finalize(p);throw LocalLibraryError.storage}
        }
        return p
    }
    private func run(_ sql:String,_ values:[Value]=[]) throws {
        let p=try statement(sql,values);defer{sqlite3_finalize(p)}
        guard sqlite3_step(p)==SQLITE_DONE else {throw LocalLibraryError.storage}
    }
    private func blobs(_ sql:String,_ values:[Value]=[]) throws -> [Data] {
        let p=try statement(sql,values);defer{sqlite3_finalize(p)};var result:[Data]=[]
        while true {
            let step=sqlite3_step(p)
            if step==SQLITE_DONE{return result}
            guard step==SQLITE_ROW,let bytes=sqlite3_column_blob(p,0) else {throw LocalLibraryError.storage}
            result.append(Data(bytes:bytes,count:Int(sqlite3_column_bytes(p,0))))
        }
    }
    private func count(_ sql:String,_ values:[Value]=[]) throws -> Int {
        let p=try statement(sql,values);defer{sqlite3_finalize(p)}
        guard sqlite3_step(p)==SQLITE_ROW else {throw LocalLibraryError.storage};return Int(sqlite3_column_int64(p,0))
    }
    public func state() throws -> LocalLibraryState? {
        try blobs("SELECT value FROM meta WHERE key='snapshot'").first.map{try JSONDecoder().decode(LocalLibraryState.self,from:$0)}
    }
    public func coverCount() throws -> Int {try count("SELECT COUNT(*) FROM covers")}
    public func apply(_ snapshot:LibrarySnapshot) throws {
        try snapshot.validate()
        let prior=try state(),encoder=JSONEncoder()
        try run("BEGIN IMMEDIATE")
        do {
            if let prior,prior.libraryID != snapshot.library_id || prior.ownerID != snapshot.owner_id {
                try run("DELETE FROM favorite_outbox");try run("DELETE FROM access_outbox");try run("DELETE FROM covers")
            }
            try run("DELETE FROM books");try run("DELETE FROM shelves");try run("DELETE FROM members")
            for (ordinal,row) in snapshot.books.enumerated() {
                try run("INSERT INTO books VALUES(?,?,?,?,?,COALESCE((SELECT value FROM favorite_outbox WHERE uuid=?),?),MAX(COALESCE((SELECT stamp FROM access_outbox WHERE uuid=?),0),?),?,?,?,?,?,?)",[
                    .int(row.book.id),.text(row.book.uuid),.text(row.book.title),.text(row.book.authors),.text(row.category.rawValue),.text(row.book.uuid),.int(row.favorite ? 1:0),.text(row.book.uuid),.real(row.accessed_at ?? 0),.int(ordinal),.blob(try encoder.encode(row.book)),.blob(try encoder.encode(row.detail)),.blob(try encoder.encode(row)),.text(row.cover_version),.int(row.has_cover ? 1:0)])
            }
            for row in snapshot.shelves {
                try run("INSERT INTO shelves VALUES(?,?,?,?)",[.text(row.shelf.id),.text(row.category.rawValue),.text(row.kind.rawValue),.blob(try encoder.encode(row))])
                for (position,uuid) in row.members.enumerated(){try run("INSERT INTO members VALUES(?,?,?)",[.text(row.shelf.id),.text(uuid),.int(position)])}
            }
            for table in ["favorite_outbox","access_outbox","covers"] {try run("DELETE FROM \(table) WHERE uuid NOT IN (SELECT uuid FROM books)")}
            let state=LocalLibraryState(libraryID:snapshot.library_id,ownerID:snapshot.owner_id,revision:snapshot.revision,syncedAt:Date(),categories:snapshot.categories,count:snapshot.books.count)
            try run("INSERT OR REPLACE INTO meta VALUES('snapshot',?)",[.blob(try encoder.encode(state))]);try run("COMMIT")
        } catch {try? run("ROLLBACK");throw error}
    }
    public func page(category:LibraryCategory,shelf:LibraryShelf?=nil,favorites:Bool=false,query:String="",offset:Int=0,limit:Int=30) throws -> LocalLibraryPage {
        guard offset>=0,limit>0 else {throw LocalLibraryError.storage}
        var condition="category=?",values:[Value]=[.text(category.rawValue)]
        if favorites {condition += " AND favorite=1"}
        if let shelf {condition += " AND uuid IN (SELECT uuid FROM members WHERE shelf=?)";values.append(.text(shelf.id))}
        if !query.isEmpty {
            let pattern="%"+query.replacingOccurrences(of:"\\",with:"\\\\").replacingOccurrences(of:"%",with:"\\%").replacingOccurrences(of:"_",with:"\\_")+"%"
            condition += " AND (title LIKE ? ESCAPE '\\' OR authors LIKE ? ESCAPE '\\')";values += [.text(pattern),.text(pattern)]
        }
        let total=try count("SELECT COUNT(*) FROM books WHERE "+condition,values)
        let ordering:String
        if let shelf {ordering="(SELECT position FROM members WHERE members.uuid=books.uuid AND shelf=?)";values.append(.text(shelf.id))}else{ordering="accessed DESC,ordinal"}
        let data=try blobs("SELECT summary FROM books WHERE "+condition+" ORDER BY "+ordering+" LIMIT ? OFFSET ?",values+[.int(limit),.int(offset)])
        return .init(books:try data.map{try JSONDecoder().decode(LibraryBook.self,from:$0)},total:total)
    }
    public func shelves(category:LibraryCategory,kind:LibraryShelf.Kind) throws -> [LibraryShelf] {
        try blobs("SELECT payload FROM shelves WHERE category=? AND kind=? ORDER BY id",[.text(category.rawValue),.text(kind.rawValue)]).map{try JSONDecoder().decode(SnapshotShelf.self,from:$0).shelf}.sorted{$0.title.localizedStandardCompare($1.title) == .orderedAscending}
    }
    public func detail(_ book:LibraryBook) throws -> LibraryBookDetail? {
        try blobs("SELECT detail FROM books WHERE id=? AND uuid=?",[.int(book.id),.text(book.uuid)]).first.map{try JSONDecoder().decode(LibraryBookDetail.self,from:$0)}
    }
    public func category(_ book:LibraryBook) throws -> LibraryCategory? {
        let p=try statement("SELECT category FROM books WHERE id=? AND uuid=?",[.int(book.id),.text(book.uuid)]);defer{sqlite3_finalize(p)}
        guard sqlite3_step(p)==SQLITE_ROW else{return nil}
        return LibraryCategory(rawValue:String(cString:sqlite3_column_text(p,0)))
    }
    public func favorite(_ book:LibraryBook) throws -> Bool {try count("SELECT favorite FROM books WHERE id=? AND uuid=?",[.int(book.id),.text(book.uuid)]) != 0}
    public func noteFavorite(_ book:LibraryBook,value:Bool) throws {
        try run("BEGIN IMMEDIATE")
        do {
            guard try detail(book) != nil else {throw LibraryReadError.missingBook}
            try run("INSERT OR REPLACE INTO favorite_outbox VALUES(?,?,?)",[.text(book.uuid),.int(value ? 1:0),.real(Date().timeIntervalSince1970)])
            try run("UPDATE books SET favorite=? WHERE uuid=?",[.int(value ? 1:0),.text(book.uuid)]);try run("COMMIT")
        } catch {try? run("ROLLBACK");throw error}
    }
    public func noteAccess(_ book:LibraryBook) throws {
        guard try detail(book) != nil else {throw LibraryReadError.missingBook}
        let stamp=Date().timeIntervalSince1970
        try run("BEGIN IMMEDIATE")
        do {try run("INSERT OR REPLACE INTO access_outbox VALUES(?,?)",[.text(book.uuid),.real(stamp)]);try run("UPDATE books SET accessed=? WHERE uuid=?",[.real(stamp),.text(book.uuid)]);try run("COMMIT")}
        catch{try? run("ROLLBACK");throw error}
    }
    public func mutations(favorites:Bool) throws -> [LocalLibraryMutation] {
        let table=favorites ? "favorite_outbox":"access_outbox"
        let p=try statement("SELECT b.summary,o.stamp,"+(favorites ? "o.value":"NULL")+" FROM \(table) o JOIN books b ON b.uuid=o.uuid ORDER BY o.stamp")
        defer{sqlite3_finalize(p)};var result:[LocalLibraryMutation]=[]
        while sqlite3_step(p)==SQLITE_ROW {
            let data=Data(bytes:sqlite3_column_blob(p,0)!,count:Int(sqlite3_column_bytes(p,0)))
            result.append(.init(book:try JSONDecoder().decode(LibraryBook.self,from:data),stamp:sqlite3_column_double(p,1),favorite:favorites ? sqlite3_column_int(p,2) != 0:nil))
        }
        return result
    }
    public func acknowledge(_ mutation:LocalLibraryMutation) throws {
        try run("DELETE FROM \(mutation.favorite == nil ? "access_outbox":"favorite_outbox") WHERE uuid=? AND stamp=?",[.text(mutation.book.uuid),.real(mutation.stamp)])
    }
    public func cover(id:Int) throws -> Data? {try blobs("SELECT c.data FROM covers c JOIN books b ON b.uuid=c.uuid WHERE b.id=?",[.int(id)]).first}
    public func coversToFetch() throws -> [LocalCoverRequest] {
        let p=try statement("SELECT summary,cover_version FROM books b WHERE has_cover=1 AND NOT EXISTS(SELECT 1 FROM covers c WHERE c.uuid=b.uuid AND c.version=b.cover_version)")
        defer{sqlite3_finalize(p)};var result:[LocalCoverRequest]=[]
        while sqlite3_step(p)==SQLITE_ROW {
            result.append(.init(book:try JSONDecoder().decode(LibraryBook.self,from:Data(bytes:sqlite3_column_blob(p,0)!,count:Int(sqlite3_column_bytes(p,0)))),version:String(cString:sqlite3_column_text(p,1))))
        }
        return result
    }
    public func saveCover(_ request:LocalCoverRequest,data:Data) throws {
        guard data.count<=16_000_000 else {return}
        try run("INSERT OR REPLACE INTO covers SELECT uuid,cover_version,? FROM books WHERE id=? AND uuid=? AND cover_version=?",[.blob(data),.int(request.book.id),.text(request.book.uuid),.text(request.version)])
    }
}
