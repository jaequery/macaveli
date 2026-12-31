import AppKit
import AVFoundation
import Combine
import ImageIO
import Security
import os

private let sLog = Logger(subsystem: "com.jaequery.Macaveli", category: "share")

// MARK: - Captures

/// A file that is deleted once nothing refers to it any more.
final class TemporaryFile: Sendable {
    let url: URL

    /// Emptied on first use, in case an earlier run quit in the middle of an upload.
    private static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MacaveliShare", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return folder
    }()

    init(extension ext: String) {
        url = Self.folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// A finished screenshot or recording that could become a link.
struct ShareCapture {
    let kind: ShareKind
    let contentType: String
    let file: URL
    /// Set when `file` is ours to delete. Recordings belong to the user.
    let temporary: TemporaryFile?
    let preview: CGImage?
    let duration: Double?
    /// The clipboard's `changeCount` when the capture ended. The link may only
    /// replace what was there then.
    let clipboardCount: Int
    let takenAt = Date()

    static func image(png: Data, clipboardCount: Int) -> ShareCapture? {
        let temporary = TemporaryFile(extension: "png")
        do {
            try png.write(to: temporary.url)
        } catch {
            sLog.error("could not write the image to share: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        return ShareCapture(kind: .screenshot, contentType: "image/png", file: temporary.url,
                            temporary: temporary, preview: thumbnail(of: temporary.url),
                            duration: nil, clipboardCount: clipboardCount)
    }

    static func recording(_ file: URL, format: RecordingFormat, clipboardCount: Int) async -> ShareCapture {
        var preview: CGImage?
        var duration: Double?
        switch format {
        case .gif:
            preview = thumbnail(of: file)
        case .mp4:
            let asset = AVURLAsset(url: file)
            duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds)
            if duration?.isFinite != true { duration = nil } // Unknown lengths come back as NaN.
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: thumbnailSize, height: thumbnailSize)
            preview = try? await generator.image(at: .zero).image
        }
        return ShareCapture(kind: .recording, contentType: format == .gif ? "image/gif" : "video/mp4",
                            file: file, temporary: nil, preview: preview,
                            duration: duration, clipboardCount: clipboardCount)
    }

    private static let thumbnailSize = 720

    private static func thumbnail(of file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailSize,
        ] as CFDictionary)
    }
}

/// One capture on its way to becoming a link. The corner card and the menu
/// both show it.
@MainActor
final class ShareJob: ObservableObject, Identifiable {
    enum Phase: Equatable {
        /// The one-time question, asked with the capture that prompted it.
        case asking
        /// Making a smaller copy of a big recording.
        case preparing
        case uploading
        case done(SharedLink)
        case failed(ShareFailure)
        case deleted
    }

    let id = UUID()
    let capture: ShareCapture
    let preview: NSImage?
    @Published fileprivate(set) var phase: Phase
    @Published fileprivate(set) var progress = 0.0

    fileprivate var needsSmallerCopy: Bool
    fileprivate var smallerCopy: TemporaryFile?
    fileprivate var upload: ShareUpload?
    fileprivate var task: Task<Void, Never>?
    fileprivate var revealed = false

    var isActive: Bool { phase == .preparing || phase == .uploading }

    fileprivate init(_ capture: ShareCapture, phase: Phase) {
        self.capture = capture
        self.phase = phase
        preview = capture.preview.map { NSImage(cgImage: $0, size: .zero) }
        needsSmallerCopy = capture.contentType == "video/mp4"
            && !UserDefaults.standard.bool(forKey: PreferenceKey.recordingOptimizeMP4.rawValue)
            && RecordingExporter.fileSize(of: capture.file) > ShareManager.shrinkAboveBytes
    }
}

/// A link that works until it expires. Its delete token is in the Keychain.
struct SharedLink: Codable, Identifiable, Equatable {
    let id: String
    let url: URL
    let kind: ShareKind
    let createdAt: Date
    let expiresAt: Date
    let duration: Double?

    /// `macaveli.com/s/…`, for showing.
    var address: String {
        let address = url.absoluteString.replacingOccurrences(of: "https://", with: "")
        return address.hasPrefix("www.") ? String(address.dropFirst(4)) : address
    }
}

// MARK: - Manager

/// Uploads captures to macaveli.com and keeps the list of links. Nothing here
/// touches the network until the user has agreed: automatic uploads need the
/// preference, which is off until they turn it on, and every other way in goes
/// through `confirmNotice`.
@MainActor
final class ShareManager: ObservableObject {
    static let shared = ShareManager()

    /// Recordings above this get a smaller copy to upload.
    nonisolated static let shrinkAboveBytes: Int64 = 100_000_000

    static let notice = "Anyone with the link can view it, and links expire after 30 days."

    /// Uploads under way, and failed ones that can be tried again. Newest first.
    @Published private(set) var jobs: [ShareJob] = []
    /// Working links, newest first.
    @Published private(set) var links: [SharedLink] = []
    @Published private(set) var deleting: Set<String> = []
    /// Why a link could not be deleted, by link ID.
    @Published private(set) var deleteErrors: [String: String] = [:]
    @Published private var copied: (id: String, clipboardCount: Int)?

    /// The last link that was put on the clipboard without a click.
    private var automaticCopy: (takenAt: Date, clipboardCount: Int)?

    private let client = ShareClient()
    /// Delete tokens the Keychain would not take. They last until the app quits.
    private var unsavedTokens: [String: String] = [:]

    private init() {
        loadLinks()
        refresh()
    }

    // MARK: Consent

    nonisolated static var isAutomatic: Bool {
        UserDefaults.standard.bool(forKey: PreferenceKey.shareAutomatically.rawValue)
    }

    nonisolated static var hasAsked: Bool {
        UserDefaults.standard.bool(forKey: PreferenceKey.shareAsked.rawValue)
    }

    /// Asks once, on the corner card, whether to share captures from now on.
    /// "Turn on" also shares this one.
    func ask(about capture: ShareCapture) {
        ShareCard.shared.show(ShareJob(capture, phase: .asking))
    }

    func answer(_ job: ShareJob, turnOn: Bool) {
        UserDefaults.standard.set(true, forKey: PreferenceKey.shareAsked.rawValue)
        UserDefaults.standard.set(turnOn, forKey: PreferenceKey.shareAutomatically.rawValue)
        if turnOn {
            start(job)
        } else {
            ShareCard.shared.hide()
        }
    }

    /// The menu's switch.
    func setAutomatic(_ on: Bool) {
        guard !on || confirmNotice(button: "Turn On") else { return }
        if on { UserDefaults.standard.set(true, forKey: PreferenceKey.shareAsked.rawValue) }
        UserDefaults.standard.set(on, forKey: PreferenceKey.shareAutomatically.rawValue)
        if ShareCard.shared.job?.phase == .asking { ShareCard.shared.hide() }
    }

    /// Explains what sharing does, unless the user has been told already.
    /// Returns whether to go ahead.
    func confirmNotice(button: String) -> Bool {
        let defaults = UserDefaults.standard
        if Self.hasAsked || defaults.bool(forKey: PreferenceKey.shareNoticeAccepted.rawValue) { return true }
        let alert = NSAlert()
        alert.messageText = "Share captures with a link?"
        alert.informativeText = "Shared captures are uploaded to macaveli.com. \(Self.notice)"
        alert.addButton(withTitle: button)
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        defaults.set(true, forKey: PreferenceKey.shareNoticeAccepted.rawValue)
        return true
    }

    // MARK: Uploading

    /// Uploads a capture. Only call this once the user has agreed.
    func share(_ capture: ShareCapture) {
        start(ShareJob(capture, phase: .uploading))
    }

    func retry(_ job: ShareJob) {
        guard case .failed = job.phase else { return }
        start(job)
    }

    /// Stops an upload. The capture itself stays where it was.
    func cancel(_ job: ShareJob) {
        guard job.isActive else { return }
        job.task?.cancel()
        remove(job)
        revealOnce(job)
    }

    /// Clears a failed upload from the menu.
    func dismiss(_ job: ShareJob) {
        remove(job)
    }

    private func remove(_ job: ShareJob) {
        jobs.removeAll { $0 === job }
        ShareCard.shared.hide(job)
        let task = job.task
        Task {
            await task?.value // By then it is known whether the server set anything aside.
            await job.upload?.abandon()
        }
    }

    private func start(_ job: ShareJob) {
        job.progress = 0
        job.phase = job.needsSmallerCopy ? .preparing : .uploading
        if !jobs.contains(where: { $0 === job }) { jobs.insert(job, at: 0) }
        ShareCard.shared.show(job)
        job.task = Task { await run(job) }
    }

    private func run(_ job: ShareJob) async {
        // Keeps App Nap and idle sleep from stalling a long upload.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Uploading a capture")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        do {
            if job.needsSmallerCopy {
                job.smallerCopy = await RecordingExporter.smallerCopy(of: job.capture.file)
                try Task.checkCancellation()
                job.needsSmallerCopy = false
                job.phase = .uploading
            }
            let upload = job.upload ?? ShareUpload(client: client,
                                                   file: job.smallerCopy?.url ?? job.capture.file,
                                                   contentType: job.capture.contentType,
                                                   kind: job.capture.kind)
            job.upload = upload
            let receipt = try await upload.run { fraction in
                DispatchQueue.main.async { job.progress = fraction }
            }
            try Task.checkCancellation()
            finish(job, receipt)
        } catch is CancellationError {
            // `cancel` has already tidied up.
        } catch {
            fail(job, error as? ShareFailure ?? .unavailable)
        }
    }

    private func finish(_ job: ShareJob, _ receipt: ShareReceipt) {
        let link = SharedLink(id: receipt.id, url: receipt.url, kind: job.capture.kind,
                              createdAt: Date(), expiresAt: receipt.expiresAt, duration: job.capture.duration)
        if !ShareTokens.save(receipt.deleteToken, for: link.id) {
            unsavedTokens[link.id] = receipt.deleteToken
        }
        saveThumbnail(job.capture.preview, for: link)
        links.insert(link, at: 0)
        saveLinks()

        jobs.removeAll { $0 === job }
        job.smallerCopy = nil
        if mayReplaceClipboard(job.capture) {
            copy(link)
            automaticCopy = (job.capture.takenAt, NSPasteboard.general.changeCount)
        }
        job.phase = .done(link)
        ShareCard.shared.update(job)
    }

    /// Something the user copied in the meantime matters more than the link. The
    /// link of an earlier capture, put there by us, does not.
    private func mayReplaceClipboard(_ capture: ShareCapture) -> Bool {
        let count = NSPasteboard.general.changeCount
        if count == capture.clipboardCount { return true }
        guard let automaticCopy else { return false }
        return count == automaticCopy.clipboardCount && automaticCopy.takenAt < capture.takenAt
    }

    private func fail(_ job: ShareJob, _ failure: ShareFailure) {
        sLog.error("upload failed: \(String(describing: failure), privacy: .public)")
        job.phase = .failed(failure)
        ShareCard.shared.update(job)
        revealOnce(job)
    }

    /// What went wrong, and where the capture still is. Worked out when shown,
    /// because the clipboard moves on.
    func explain(_ failure: ShareFailure, for capture: ShareCapture) -> String {
        switch (capture.kind, failure) {
        case (_, .fileMissing): return failure.message
        case (.recording, .recordingTooLarge): return "\(failure.message) It's saved on your Mac."
        case (.recording, _): return "\(failure.message) Your recording is saved on your Mac."
        case (.screenshot, _):
            return NSPasteboard.general.changeCount == capture.clipboardCount
                ? "\(failure.message) Your image is still on the clipboard."
                : "\(failure.message) Your image is safe: choose Annotate to copy or save it."
        }
    }

    /// Without a link, a recording is shown in Finder as it always was.
    private func revealOnce(_ job: ShareJob) {
        guard job.capture.kind == .recording, !job.revealed else { return }
        job.revealed = true
        NSWorkspace.shared.activateFileViewerSelecting([job.capture.file])
    }

    // MARK: Links

    func copy(_ link: SharedLink) {
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        clipboard.setString(link.url.absoluteString, forType: .string)
        copied = (link.id, clipboard.changeCount)
    }

    /// Whether the clipboard holds this link right now.
    func isCopied(_ link: SharedLink) -> Bool {
        copied?.id == link.id && copied?.clipboardCount == NSPasteboard.general.changeCount
    }

    func delete(_ link: SharedLink) {
        guard !deleting.contains(link.id) else { return }
        deleteErrors[link.id] = nil
        guard let token = unsavedTokens[link.id] ?? ShareTokens.load(for: link.id) else {
            deleteErrors[link.id] = "This link can't be deleted from here. It will expire by itself."
            return
        }
        deleting.insert(link.id)
        Task {
            defer { deleting.remove(link.id) }
            do {
                try await client.delete(id: link.id, token: token)
                forget([link])
                if let job = ShareCard.shared.job, job.phase == .done(link) {
                    job.phase = .deleted
                    ShareCard.shared.update(job)
                }
            } catch {
                deleteErrors[link.id] = "Couldn't delete the link, so it still works. Try again."
            }
        }
    }

    /// Drops expired links. Called whenever the menu opens.
    func refresh() {
        let now = Date()
        let expired = links.filter { $0.expiresAt <= now }
        if !expired.isEmpty { forget(expired) }
        objectWillChange.send() // "Days left" and "Link copied" go stale by themselves.
    }

    private func forget(_ gone: [SharedLink]) {
        let ids = Set(gone.map(\.id))
        links.removeAll { ids.contains($0.id) }
        saveLinks()
        for id in ids {
            ShareTokens.remove(for: id)
            unsavedTokens[id] = nil
            deleteErrors[id] = nil
            try? FileManager.default.removeItem(at: Self.thumbnailURL(id))
        }
    }

    // MARK: Storage

    private static let folder = (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        ?? FileManager.default.temporaryDirectory).appendingPathComponent("Macaveli/SharedLinks", isDirectory: true)
    private static let listURL = folder.appendingPathComponent("links.json")

    private static func thumbnailURL(_ id: String) -> URL {
        folder.appendingPathComponent("\(id).png")
    }

    func thumbnail(for link: SharedLink) -> NSImage? {
        NSImage(contentsOf: Self.thumbnailURL(link.id))
    }

    private func loadLinks() {
        guard let data = try? Data(contentsOf: Self.listURL) else { return }
        do {
            links = try JSONDecoder().decode([SharedLink].self, from: data)
        } catch {
            sLog.error("could not read the list of links: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveLinks() {
        do {
            try Self.write(try JSONEncoder().encode(links), to: Self.listURL)
        } catch {
            sLog.error("could not save the list of links: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveThumbnail(_ image: CGImage?, for link: SharedLink) {
        guard let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            return
        }
        try? Self.write(png, to: Self.thumbnailURL(link.id))
    }

    private static func write(_ data: Data, to url: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

// MARK: - Delete tokens

/// Whoever holds a link's token can delete it, so tokens live in the Keychain.
private enum ShareTokens {
    private static func query(_ id: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "com.jaequery.Macaveli.SharedLinks",
            kSecAttrAccount: id,
        ]
    }

    static func save(_ token: String, for id: String) -> Bool {
        var item = query(id)
        item[kSecAttrLabel] = "Macaveli shared link"
        item[kSecValueData] = Data(token.utf8)
        let status = SecItemAdd(item as CFDictionary, nil)
        if status != errSecSuccess { sLog.error("Keychain refused a token: \(status, privacy: .public)") }
        return status == errSecSuccess
    }

    static func load(for id: String) -> String? {
        var item = query(id)
        item[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func remove(for id: String) {
        SecItemDelete(query(id) as CFDictionary)
    }
}
