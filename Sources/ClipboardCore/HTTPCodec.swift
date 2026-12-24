import Foundation

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
    
    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    
    public init(statusCode: Int, headers: [String: String], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

public enum HTTPCodecError: Error {
    case incomplete
    case invalidFormat
    case payloadTooLarge
    case headersTooLarge
}

public enum HTTPCodec {
    public static let maxBodySize = 20 * 1024 * 1024 // 20 MB
    public static let maxHeaderSize = 16 * 1024

    public static func parseRequest(_ data: Data) throws -> HTTPRequest {
        var reader = HTTPRequestReader()
        guard let request = try reader.append(data) else { throw HTTPCodecError.incomplete }
        return request
    }

    /// Everything of a message before its body.
    fileprivate struct Head {
        /// The words of the first line.
        let start: [String]
        /// Keyed by lowercase name.
        let headers: [String: String]
        /// Bytes up to where the body starts.
        let length: Int
        /// Bytes of body the message declares; nil when it does not say.
        let contentLength: Int?
    }

    fileprivate static func parseHead(_ data: Data) throws -> Head {
        let range = try headerTerminatorRange(in: data)
        guard let text = String(data: data[..<range.lowerBound], encoding: .utf8) else {
            throw HTTPCodecError.invalidFormat
        }
        var lines = text.components(separatedBy: "\r\n")
        let start = lines.removeFirst().components(separatedBy: " ")

        var headers: [String: String] = [:]
        for line in lines {
            let parts = line.components(separatedBy: ": ")
            if parts.count >= 2 {
                headers[parts[0].lowercased()] = parts.dropFirst().joined(separator: ": ")
            }
        }
        return Head(
            start: start,
            headers: headers,
            length: data.distance(from: data.startIndex, to: range.upperBound),
            contentLength: try headers["content-length"].map(parseContentLength)
        )
    }

    public static func encodeResponse(_ response: HTTPResponse) -> Data {
        let reason: String
        switch response.statusCode {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 413: reason = "Payload Too Large"
        case 431: reason = "Request Header Fields Too Large"
        default: reason = "Status"
        }
        
        var head = "HTTP/1.1 \(response.statusCode) \(reason)\r\n"
        var finalHeaders = response.headers
        finalHeaders["Content-Length"] = "\(response.body.count)"
        finalHeaders["Connection"] = "close"
        
        for (key, value) in finalHeaders {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"

        var data = Data(head.utf8)
        data.append(response.body)
        return data
    }
    
    public static func parseResponse(_ data: Data) throws -> HTTPResponse {
        let head = try parseHead(data)
        guard head.start.count >= 2, let statusCode = Int(head.start[1]) else {
            throw HTTPCodecError.invalidFormat
        }
        guard let body = Self.body(of: data, head) else { throw HTTPCodecError.incomplete }
        return HTTPResponse(statusCode: statusCode, headers: head.headers, body: body)
    }

    public static func encodeRequest(_ request: HTTPRequest, host: String) -> Data {
        var head = "\(request.method) \(request.path) HTTP/1.1\r\n"
        var finalHeaders = request.headers
        finalHeaders["Content-Length"] = "\(request.body.count)"
        finalHeaders["Host"] = host
        finalHeaders["Connection"] = "close"
        
        for (key, value) in finalHeaders {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"

        var data = Data(head.utf8)
        data.append(request.body)
        return data
    }

    private static let headerTerminator = Data("\r\n\r\n".utf8)

    /// Locates the end of the header block, refusing to look past `maxHeaderSize` bytes
    /// so a peer that never sends a terminator cannot make us buffer without bound.
    private static func headerTerminatorRange(in data: Data) throws -> Range<Data.Index> {
        let searchLimit = maxHeaderSize + headerTerminator.count
        let window = data.prefix(searchLimit)
        if let range = window.range(of: headerTerminator) {
            return range
        }
        if data.count >= searchLimit {
            throw HTTPCodecError.headersTooLarge
        }
        throw HTTPCodecError.incomplete
    }

    private static func parseContentLength(_ raw: String) throws -> Int {
        let digits = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        // Only a plain run of ASCII digits is a valid length; Int(_:) alone would accept "-1" or "+5".
        guard !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }) else {
            throw HTTPCodecError.invalidFormat
        }
        // All digits but not representable as Int means it is far beyond any allowed size.
        guard let length = Int(digits), length <= maxBodySize else { throw HTTPCodecError.payloadTooLarge }
        return length
    }

    /// The body as standalone `Data` (never a slice), so callers always see a zero-based buffer.
    /// nil while some of it is missing.
    fileprivate static func body(of message: Data, _ head: Head) -> Data? {
        let received = message.dropFirst(head.length)
        guard let length = head.contentLength else { return Data(received) }
        return received.count < length ? nil : Data(received.prefix(length))
    }
}

/// Collects one request from the pieces a connection delivers. The head is parsed only once, and a
/// piece is only appended: a large body is not copied or searched again for each of them.
public struct HTTPRequestReader: Sendable {
    private var received = Data()
    private var head: HTTPCodec.Head?

    public init() {}

    /// Returns the request once it is complete.
    public mutating func append(_ piece: Data) throws -> HTTPRequest? {
        received.append(piece)
        if head == nil {
            do {
                head = try HTTPCodec.parseHead(received)
            } catch HTTPCodecError.incomplete {
                return nil
            }
        }
        guard let head else { return nil }
        guard head.start.count == 3 else { throw HTTPCodecError.invalidFormat }
        guard let body = HTTPCodec.body(of: received, head) else { return nil }
        return HTTPRequest(method: head.start[0], path: head.start[1], headers: head.headers, body: body)
    }
}
