import Foundation

/// Talks to the share API on macaveli.com (see `web/README.md`, "Share links").
/// Foundation only: no UI, no preferences. `ShareManager` decides when to use it.

enum ShareKind: String, Codable {
    case screenshot, recording
}

/// Why a capture did not become a link, in terms the person can act on.
enum ShareFailure: Error, Equatable {
    case offline, connectionLost, imageTooLarge, recordingTooLarge
    case dailyLimit, serviceFull, fileMissing, unavailable

    var message: String {
        switch self {
        case .offline: return "You're offline."
        case .connectionLost: return "The connection to macaveli.com dropped."
        case .imageTooLarge: return "This image is over 25 MB, so it can't be shared as a link."
        case .recordingTooLarge: return "This recording is over 5 GB, so it can't be shared as a link."
        case .dailyLimit: return "You've reached today's sharing limit. Try again tomorrow."
        case .serviceFull: return "Sharing is full for today. Try again tomorrow."
        case .fileMissing: return "The file was moved or deleted before it could be uploaded."
        case .unavailable: return "Sharing isn't working right now. Try again in a moment."
        }
    }

    var canRetry: Bool {
        switch self {
        case .imageTooLarge, .recordingTooLarge, .fileMissing: return false
        default: return true
        }
    }
}

/// A finished upload.
struct ShareReceipt {
    let id: String
    let url: URL
    let expiresAt: Date
    let deleteToken: String
}

// MARK: - Client

struct ShareClient {
    /// What the server set aside for one upload: a single URL for small files,
    /// parts for big ones.
    struct Reservation: Decodable {
        struct Multipart: Decodable {
            let partSize: Int
            let partCount: Int
        }
        let id: String
        let url: URL
        let expiresAt: String
        let deleteToken: String
        let uploadUrl: URL?
        let uploadHeaders: [String: String]?
        let multipart: Multipart?
    }

    struct Part: Decodable {
        let partNumber: Int
        let size: Int
        let uploadUrl: URL
    }

    struct UploadedPart: Encodable {
        let partNumber: Int
        let etag: String
    }

    /// Any answer other than success. `code` is the API's own error name, nil
    /// when the storage server answered.
    struct Refusal: Error {
        let status: Int
        let code: String?
    }

    enum Source {
        case file(URL)
        case data(Data)
    }

    var baseURL = URL(string: "https://www.macaveli.com")!
    /// Seconds before the first retry; doubles each time.
    var retryDelay = 1.0

    private static let attempts = 4

    private static let session: URLSession = {
        // Ephemeral: no cookies and no cache on disk.
        let config = URLSessionConfiguration.ephemeral
        // Without progress. Longer than the 60 s the server may take to join parts.
        config.timeoutIntervalForRequest = 75
        return URLSession(configuration: config)
    }()

    // MARK: Calls

    func reserve(contentType: String, size: Int64, kind: ShareKind) async throws -> Reservation {
        struct Body: Encodable { let contentType: String; let size: Int64; let kind: ShareKind }
        let data = try await call("POST", "api/share", body: Body(contentType: contentType, size: size, kind: kind))
        let reservation = try JSONDecoder().decode(Reservation.self, from: data)
        // The ID becomes a file name and part of request paths.
        guard reservation.id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil,
              reservation.url.scheme == "https" else {
            throw ShareFailure.unavailable
        }
        return reservation
    }

    func parts(_ numbers: [Int], of reservation: Reservation) async throws -> [Part] {
        struct Body: Encodable { let partNumbers: [Int] }
        struct Answer: Decodable { let parts: [Part] }
        let data = try await call("POST", "api/share/\(reservation.id)/parts",
                                  token: reservation.deleteToken, body: Body(partNumbers: numbers))
        return try JSONDecoder().decode(Answer.self, from: data).parts
    }

    func complete(_ reservation: Reservation, parts: [UploadedPart]) async throws {
        struct Body: Encodable { let parts: [UploadedPart] }
        _ = try await call("POST", "api/share/\(reservation.id)/complete",
                           token: reservation.deleteToken, body: Body(parts: parts))
    }

    /// Stops the link working. A link the server no longer knows counts as deleted.
    func delete(id: String, token: String) async throws {
        do {
            _ = try await call("DELETE", "api/share/\(id)", token: token)
        } catch let refusal as Refusal where refusal.status == 404 {}
    }

    /// Sends bytes straight to storage and returns their ETag.
    func put(_ source: Source, to url: URL, headers: [String: String] = [:],
             onSent: @escaping @Sendable (Int64) -> Void) async throws -> String? {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let watcher = UploadWatcher(onSent: onSent)
        let (_, response): (Data, URLResponse)
        switch source {
        case .file(let file):
            (_, response) = try await Self.session.upload(for: request, fromFile: file, delegate: watcher)
        case .data(let data):
            (_, response) = try await Self.session.upload(for: request, from: data, delegate: watcher)
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw Refusal(status: status, code: nil) }
        return http?.value(forHTTPHeaderField: "ETag")
    }

    private func call(_ method: String, _ path: String, token: String? = nil,
                      body: (any Encodable)? = nil) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        let prepared = request
        return try await retrying { _ in
            let (data, response) = try await Self.session.data(for: prepared)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                struct Answer: Decodable { let error: String }
                let code = (try? JSONDecoder().decode(Answer.self, from: data))?.error
                throw Refusal(status: status, code: code ?? "unknown")
            }
            return data
        }
    }

    // MARK: Retrying

    /// Runs `operation` again after brief trouble. It is told which attempt it is.
    func retrying<T>(_ operation: (Int) async throws -> T) async throws -> T {
        var delay = retryDelay
        for attempt in 1..<Self.attempts {
            do {
                return try await operation(attempt)
            } catch {
                try Task.checkCancellation()
                guard Self.isBrief(error) else { throw error }
            }
            try await Task.sleep(nanoseconds: UInt64(delay * Double.random(in: 1...1.3) * 1_000_000_000))
            delay *= 2
        }
        return try await operation(Self.attempts)
    }

    private static func isBrief(_ error: Error) -> Bool {
        if let error = error as? URLError {
            // Everything else can be a passing problem: a drop mid-upload is
            // sometimes reported as just "unknown".
            switch error.code {
            case .cancelled, .badURL, .unsupportedURL, .fileDoesNotExist, .fileIsDirectory,
                 .noPermissionsToReadFile, .appTransportSecurityRequiresSecureConnection,
                 .serverCertificateUntrusted, .serverCertificateHasBadDate:
                return false
            default:
                return true
            }
        }
        guard let refusal = error as? Refusal else { return false }
        // Storage says 403 when a part's URL has run out; a retry asks for a new one.
        if refusal.code == nil { return [403, 408, 429].contains(refusal.status) || refusal.status >= 500 }
        return refusal.status >= 500 && refusal.code != "service_full"
    }
}

/// Reports how much of one request has been sent.
private final class UploadWatcher: NSObject, URLSessionTaskDelegate {
    private let onSent: @Sendable (Int64) -> Void

    init(onSent: @escaping @Sendable (Int64) -> Void) {
        self.onSent = onSent
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onSent(totalBytesSent)
    }
}

// MARK: - One upload

/// Takes one file from disk to a working link. `run` can be called again after
/// a failure: a big recording then carries on with the parts already sent.
actor ShareUpload {
    static let maxImageBytes: Int64 = 25_000_000
    static let maxRecordingBytes: Int64 = 5_000_000_000
    /// At most this many 16 MB parts are in memory and on the wire at once.
    private static let partsAtOnce = 4
    /// Part URLs last an hour, so ask for a few at a time.
    private static let partsPerRequest = 20

    private let client: ShareClient
    private let file: URL
    private let contentType: String
    private let kind: ShareKind

    private var reservation: ShareClient.Reservation?
    private var reservedSize: Int64 = 0
    private var etags: [Int: String] = [:]

    init(client: ShareClient, file: URL, contentType: String, kind: ShareKind) {
        self.client = client
        self.file = file
        self.contentType = contentType
        self.kind = kind
    }

    /// Throws `ShareFailure`, or `CancellationError` when its task was cancelled.
    /// `progress` goes from 0 to 1 and is called in order, on any thread.
    func run(progress: @escaping @Sendable (Double) -> Void) async throws -> ShareReceipt {
        do {
            return try await attempt(progress)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw failure(for: error)
        }
    }

    /// Tells the server to forget this upload, finished or not. Best effort:
    /// an upload that is never completed never becomes a link.
    func abandon() async {
        guard let reservation else { return }
        forget()
        try? await client.delete(id: reservation.id, token: reservation.deleteToken)
    }

    private func forget() {
        reservation = nil
        etags = [:]
    }

    private func attempt(_ progress: @escaping @Sendable (Double) -> Void) async throws -> ShareReceipt {
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        guard let size = (attributes?[.size] as? NSNumber)?.int64Value, size > 0 else {
            throw ShareFailure.fileMissing
        }
        if contentType == "image/png", size > Self.maxImageBytes { throw ShareFailure.imageTooLarge }
        if size > Self.maxRecordingBytes { throw ShareFailure.recordingTooLarge }

        // Only parts can be picked up again; a single upload's URL is short-lived.
        if reservation?.multipart == nil || reservedSize != size { await abandon() }
        let current: ShareClient.Reservation
        if let reservation {
            current = reservation
        } else {
            current = try await client.reserve(contentType: contentType, size: size, kind: kind)
            reservation = current
            reservedSize = size
        }

        let meter = ProgressMeter(total: size, report: progress)
        if let multipart = current.multipart {
            try await sendParts(of: current, multipart, meter)
        } else {
            try await sendWhole(current, meter)
        }
        let parts = etags.sorted { $0.key < $1.key }
            .map { ShareClient.UploadedPart(partNumber: $0.key, etag: $0.value) }
        try await client.complete(current, parts: parts)

        return ShareReceipt(id: current.id, url: current.url,
                            expiresAt: Self.date(current.expiresAt) ?? Date().addingTimeInterval(30 * 86_400),
                            deleteToken: current.deleteToken)
    }

    private func sendWhole(_ reservation: ShareClient.Reservation, _ meter: ProgressMeter) async throws {
        guard let url = reservation.uploadUrl else { throw ShareFailure.unavailable }
        let client = self.client, file = self.file
        try await client.retrying { _ in
            do {
                _ = try await client.put(.file(file), to: url, headers: reservation.uploadHeaders ?? [:]) {
                    meter.set($0, for: 0)
                }
            } catch let refusal as ShareClient.Refusal where refusal.status == 412 {
                // Already there: an earlier try got through and only its answer was lost.
            }
        }
    }

    private func sendParts(of reservation: ShareClient.Reservation,
                           _ multipart: ShareClient.Reservation.Multipart,
                           _ meter: ProgressMeter) async throws {
        let client = self.client, file = self.file, partSize = multipart.partSize
        guard partSize > 0, multipart.partCount > 0 else { throw ShareFailure.unavailable }
        for number in etags.keys {
            meter.set(min(Int64(partSize), reservedSize - Int64(number - 1) * Int64(partSize)), for: number)
        }
        let missing = (1...multipart.partCount).filter { etags[$0] == nil }

        for start in stride(from: 0, to: missing.count, by: Self.partsPerRequest) {
            let numbers = Array(missing[start..<min(start + Self.partsPerRequest, missing.count)])
            var waiting = try await client.parts(numbers, of: reservation)[...]

            try await withThrowingTaskGroup(of: (Int, String).self) { group in
                func sendNext() {
                    guard let part = waiting.popFirst() else { return }
                    group.addTask {
                        let offset = UInt64(part.partNumber - 1) * UInt64(partSize)
                        let etag = try await Self.send(part, at: offset, in: file, of: reservation, client, meter)
                        return (part.partNumber, etag)
                    }
                }
                for _ in 0..<Self.partsAtOnce { sendNext() }
                while let (number, etag) = try await group.next() {
                    etags[number] = etag
                    sendNext()
                }
            }
        }
    }

    /// Sends one part, again on its own if it fails.
    private static func send(_ part: ShareClient.Part, at offset: UInt64, in file: URL,
                             of reservation: ShareClient.Reservation, _ client: ShareClient,
                             _ meter: ProgressMeter) async throws -> String {
        try await client.retrying { attempt in
            var url = part.uploadUrl
            if attempt > 1, let fresh = try await client.parts([part.partNumber], of: reservation).first {
                url = fresh.uploadUrl
            }
            let etag = try await client.put(.data(try read(file, at: offset, count: part.size)), to: url) {
                meter.set($0, for: part.partNumber)
            }
            guard let etag else { throw ShareFailure.unavailable }
            meter.set(Int64(part.size), for: part.partNumber)
            return etag
        }
    }

    private static func read(_ file: URL, at offset: UInt64, count: Int) throws -> Data {
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw ShareFailure.fileMissing }
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw ShareFailure.fileMissing
        }
        return data
    }

    private func failure(for error: Error) -> ShareFailure {
        if let failure = error as? ShareFailure { return failure }
        if let error = error as? URLError {
            switch error.code {
            case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff: return .offline
            case .fileDoesNotExist, .fileIsDirectory, .noPermissionsToReadFile: return .fileMissing
            default: return .connectionLost
            }
        }
        guard let refusal = error as? ShareClient.Refusal else { return .unavailable }
        switch refusal.code {
        case "daily_limit": return .dailyLimit
        case "service_full": return .serviceFull
        case "too_large": return contentType == "image/png" ? .imageTooLarge : .recordingTooLarge
        // The server gave up on this upload or its parts, so trying again must start over.
        case "not_found", "invalid_request": forget()
        default: break
        }
        return .unavailable
    }

    private static func date(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }
}

/// Adds up the bytes of parts that are sent at the same time.
private final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64
    private let report: @Sendable (Double) -> Void
    private var sent: [Int: Int64] = [:]
    private var reported = -1.0

    init(total: Int64, report: @escaping @Sendable (Double) -> Void) {
        self.total = total
        self.report = report
    }

    func set(_ bytes: Int64, for part: Int) {
        lock.lock()
        defer { lock.unlock() }
        sent[part] = bytes
        let fraction = min(1, Double(sent.values.reduce(0, +)) / Double(total))
        guard abs(fraction - reported) >= 0.005 || (fraction == 1 && reported != 1) else { return }
        reported = fraction
        report(fraction) // Under the lock, so reports stay in order.
    }
}
