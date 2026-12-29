import Foundation
import SQLite3

/// A synchronous connection. Keep each instance on the thread or actor that opened it.
public final class SQLiteDatabase {
    public enum Value {
        case null
        case integer(Int64)
        case real(Double)
        case text(String)
        case blob(Data)

        public var string: String? {
            guard case .text(let value) = self else { return nil }
            return value
        }
        public var int: Int64? {
            guard case .integer(let value) = self else { return nil }
            return value
        }
        public var double: Double? {
            switch self {
            case .real(let value): return value
            case .integer(let value): return Double(value)
            default: return nil
            }
        }
        public var data: Data? {
            guard case .blob(let value) = self else { return nil }
            return value
        }
    }

    public struct Failure: LocalizedError {
        public let errorDescription: String?
        public init(_ message: String) { errorDescription = message }
    }

    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var database: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard result == SQLITE_OK, let database else {
            let error = database.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the database."
            sqlite3_close(database)
            throw Failure(error)
        }
        handle = database
        sqlite3_busy_timeout(handle, 5_000)
        try script("PRAGMA foreign_keys = ON")
    }

    deinit { sqlite3_close(handle) }

    private var failure: Failure { Failure(String(cString: sqlite3_errmsg(handle))) }

    public func script(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    public func transaction<T>(writing: Bool = true, _ work: () throws -> T) throws -> T {
        try script(writing ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try work()
            try script("COMMIT")
            return result
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }

    public func initialize(version: Int, schema: String, upgrade: ((Int64) throws -> Void)? = nil) throws {
        func installedVersion() throws -> Int64? { try query("PRAGMA user_version").first?.first?.int }
        if try installedVersion() == Int64(version) { return }
        try transaction {
            let current = try installedVersion()
            if current == Int64(version) { return }
            if current == 0 {
                try script(schema)
            } else if let current, current < Int64(version), let upgrade {
                try upgrade(current)
            } else {
                throw Failure("Unsupported SQLite schema version.")
            }
            try script("PRAGMA user_version = \(version)")
        }
    }

    public func execute(_ sql: String, _ values: [Value] = []) throws {
        try executeMany(sql, [values])
    }

    public func executeMany<S: Sequence>(_ sql: String, _ rows: S) throws where S.Element == [Value] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        for row in rows {
            try bind(row, to: statement)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
    }

    public func query(_ sql: String, _ values: [Value] = []) throws -> [[Value]] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bind(values, to: statement)
        var rows: [[Value]] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            rows.append((0..<sqlite3_column_count(statement)).map { value(in: statement, at: $0) })
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw failure }
        return rows
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure }
        return statement
    }

    private func bind(_ values: [Value], to statement: OpaquePointer) throws {
        guard values.count == Int(sqlite3_bind_parameter_count(statement)) else { throw Failure("Invalid SQL parameter count.") }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null: result = sqlite3_bind_null(statement, index)
            case .integer(let number): result = sqlite3_bind_int64(statement, index, number)
            case .real(let number): result = sqlite3_bind_double(statement, index, number)
            case .text(let string):
                result = string.withCString {
                    sqlite3_bind_text64(statement, index, $0, UInt64(string.utf8.count), Self.transient, UInt8(SQLITE_UTF8))
                }
            case .blob(let data):
                if data.isEmpty {
                    result = sqlite3_bind_zeroblob(statement, index, 0)
                } else {
                    result = data.withUnsafeBytes {
                        sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), Self.transient)
                    }
                }
            }
            guard result == SQLITE_OK else { throw failure }
        }
    }

    private func value(in statement: OpaquePointer, at column: Int32) -> Value {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_INTEGER: return .integer(sqlite3_column_int64(statement, column))
        case SQLITE_FLOAT: return .real(sqlite3_column_double(statement, column))
        case SQLITE_TEXT:
            guard let bytes = sqlite3_column_text(statement, column) else { return .null }
            let count = Int(sqlite3_column_bytes(statement, column))
            return .text(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
        case SQLITE_BLOB:
            let count = Int(sqlite3_column_bytes(statement, column))
            guard count > 0, let bytes = sqlite3_column_blob(statement, column) else { return .blob(Data()) }
            return .blob(Data(bytes: bytes, count: count))
        default: return .null
        }
    }
}
