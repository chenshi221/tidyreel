import CoreFoundation
import Foundation

// MARK: - HTTPTransport

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public final class URLSessionHTTPTransport: HTTPTransport, Sendable {
    public let session: URLSession
    private let ownsSession: Bool

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
            self.ownsSession = false
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 20
            cfg.timeoutIntervalForResource = 60
            cfg.urlCache = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
            self.ownsSession = true
        }
    }

    deinit {
        if ownsSession {
            session.finishTasksAndInvalidate()
        }
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, httpResponse)
    }
}

/// Drop owned sessions on close while allowing a subsequent lookup to reopen the client.
struct MetadataConnection: Sendable {
    private let injected: (any HTTPTransport)?
    private var owned: URLSessionHTTPTransport?

    init(_ injected: (any HTTPTransport)?) { self.injected = injected }

    var transport: any HTTPTransport {
        mutating get {
            if let injected { return injected }
            if let owned { return owned }
            let created = URLSessionHTTPTransport()
            owned = created
            return created
        }
    }

    mutating func close() { owned = nil }
}

// MARK: - Sendable JSON Representation

public enum JSONValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(any value: Any) {
        if value is NSNull {
            self = .null
        } else if let str = value as? String {
            self = .string(str)
        } else if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                self = .bool(num.boolValue)
            } else {
                let objCType = String(cString: num.objCType)
                switch objCType {
                case "f", "d":
                    self = .double(num.doubleValue)
                default:
                    self = .int(num.intValue)
                }
            }
        } else if let arr = value as? [Any] {
            self = .array(arr.map(JSONValue.init(any:)))
        } else if let dict = value as? [String: Any] {
            var mapped: [String: JSONValue] = [:]
            mapped.reserveCapacity(dict.count)
            for (k, v) in dict {
                mapped[k] = JSONValue(any: v)
            }
            self = .object(mapped)
        } else if let dict = value as? NSDictionary {
            var mapped: [String: JSONValue] = [:]
            for (k, v) in dict {
                if let ks = k as? String {
                    mapped[ks] = JSONValue(any: v)
                }
            }
            self = .object(mapped)
        } else {
            self = .null
        }
    }

    public static func parse(from data: Data) -> JSONValue? {
        guard let raw = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return JSONValue(any: raw)
    }

    public static func parseObject(from data: Data) -> [String: JSONValue]? {
        guard let raw = try? JSONSerialization.jsonObject(with: data),
              let dict = raw as? [String: Any] else {
            return nil
        }
        return JSONValue(any: dict).objectValue
    }

    public static func parseObject(from string: String) -> [String: JSONValue]? {
        guard let data = string.data(using: .utf8) else { return nil }
        return parseObject(from: data)
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let d) = self { return d }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectArray: [[String: JSONValue]] {
        guard case .array(let a) = self else { return [] }
        return a.compactMap(\.objectValue)
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var nonEmptyString: String? {
        if case .string(let s) = self, !s.isEmpty { return s }
        return nil
    }

    public var trimmedString: String? {
        guard case .string(let s) = self else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    public var intValue: Int? {
        switch self {
        case .int(let i):
            return i
        case .double(let d):
            guard d.isFinite else { return nil }
            return Int(d)
        default:
            return nil
        }
    }

    public var intOrParsed: Int? {
        if let i = intValue { return i }
        if let t = trimmedString { return Int(t) }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .int(let i):
            return Double(i)
        case .double(let d):
            return d
        default:
            return nil
        }
    }

    public var lossyString: String? {
        switch self {
        case .string(let s):
            return s
        case .int(let i):
            return String(i)
        case .double(let d):
            return String(d)
        case .bool(let b):
            return String(b)
        default:
            return nil
        }
    }
}

public enum MetadataURLHelpers {
    private static let uriComponentAllowed: CharacterSet = {
        var cs = CharacterSet()
        cs.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        return cs
    }()

    private static let rfc3986Unreserved: CharacterSet = {
        var cs = CharacterSet()
        cs.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return cs
    }()

    private static let queryKeyValueAllowed: CharacterSet = {
        var cs = CharacterSet()
        cs.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~,")
        return cs
    }()

    static func encodeURIComponent(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: uriComponentAllowed) ?? string
    }

    static func encodeRFC3986Component(_ string: String) -> String {
        string.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) ?? string
    }

    static func buildURL(baseUrl: String, percentEncodedPath: String, query: [String: String]) -> URL? {
        var cleanBase = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanBase.hasSuffix("/") {
            cleanBase.removeLast()
        }
        guard var components = URLComponents(string: cleanBase) else {
            return nil
        }
        let relPath = percentEncodedPath.hasPrefix("/") ? percentEncodedPath : "/" + percentEncodedPath
        let basePath = components.percentEncodedPath
        if basePath.isEmpty || basePath == "/" {
            components.percentEncodedPath = relPath
        } else {
            let trimmedBasePath = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
            components.percentEncodedPath = trimmedBasePath + relPath
        }
        if !query.isEmpty {
            let encodedPairs = query
                .sorted { $0.key < $1.key }
                .map { pair -> String in
                    let k = pair.key.addingPercentEncoding(withAllowedCharacters: queryKeyValueAllowed) ?? pair.key
                    let v = pair.value.addingPercentEncoding(withAllowedCharacters: queryKeyValueAllowed) ?? pair.value
                    return "\(k)=\(v)"
                }
            components.percentEncodedQuery = encodedPairs.joined(separator: "&")
        } else {
            components.percentEncodedQuery = nil
        }
        return components.url
    }

    public static func sleepSeconds(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { return }
        let nanos = UInt64((seconds * 1_000_000_000).rounded())
        if nanos > 0 {
            try await Task.sleep(nanoseconds: nanos)
        }
    }
}
