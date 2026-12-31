import AVFoundation
import Cocoa
import CoreImage
import CoreImage.CIFilterBuiltins
import ScreenCaptureKit
import UserNotifications
import os

private let mLog = Logger(subsystem: "com.jaequery.Macaveli", category: "recorder")

/// `ScreenRecorder` is `@unchecked Sendable` because access is partitioned
/// across:
/// - Main thread (or `@MainActor` Tasks): `lifecycleState`, `isRecording`,
///   `isConverting`, `outputMP4URL`, `gifAutoStopItem`.
/// - `writerQueue` (serial): `assetWriter`, `videoInput`, `systemAudioInput`,
///   `micAudioInput`, `sessionStarted`, `videoAdaptor`, `discCache`.
/// - SCStream callback queue (always `writerQueue` here): reads `assetWriter`,
///   `*Input`, `sessionStarted`, composites the camera overlay.
///
/// New mutable state MUST be classified into one of these partitions and
/// `teardown()` MUST clear it.
final class ScreenRecorder: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    static let shared = ScreenRecorder()

    // P2: Lifecycle state replaces raw boolean to prevent re-entry during async teardown.
    private enum LifecycleState { case idle, countingDown, starting, recording, stopping }
    private var lifecycleState: LifecycleState = .idle {
        didSet {
            let recording = lifecycleState == .recording
            if isRecording != recording {
                isRecording = recording
            }
            if recording {
                recordingStartedAt = Date()
            } else if lifecycleState == .idle {
                recordingStartedAt = nil
            }
            let busy = lifecycleState != .idle
            DispatchQueue.main.async { ShareCard.shared.setHidden(busy, during: .recording) }
        }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var isConverting = false
    @Published private(set) var recordingStartedAt: Date?

    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var systemAudioInput: AVAssetWriterInput?
    /// Separate track for the microphone (macOS 15+, when enabled). Mixed down
    /// with system audio into a single track after recording stops.
    private var micAudioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var outputMP4URL: URL?

    // Camera overlay compositing (writerQueue partition). When the overlay is
    // active, screen frames are routed through `videoAdaptor` after the camera
    // bubble is drawn in; otherwise the raw sample buffer is appended directly.
    private var videoAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])
    /// Memoized circular white discs keyed by pixel diameter — reused as both
    /// the ring backdrop and the camera clip mask across frames.
    private var discCache: [CGFloat: CIImage] = [:]

    // P3: Work item for GIF max-duration auto-stop.
    private var gifAutoStopItem: DispatchWorkItem?

    private let writerQueue = DispatchQueue(label: "com.jaequery.Macaveli.recorder.writer", qos: .userInitiated)

    // Diagnostics: counts every SCStream frame callback. Reset on recording
    // start. Used only for logging.
    private static var frameCallbackCounter = 0

    // Demo Mode: cursor position samples captured during recording, used by
    // the post-process pass to auto-zoom/pan toward the cursor. Time is
    // seconds-since-recording-start; coords are in the *video* pixel space.
    struct CursorSample {
        let time: Double
        let x: Double
        let y: Double
    }
    private var cursorSamples: [CursorSample] = []
    private var cursorSampler: DispatchSourceTimer?
    private var recordingWallStart: Date?
    private var captureDisplayPointHeight: Int = 0  // for Y-flip
    private var captureScaleFactor: Double = 2.0    // for points→pixels
    private var captureVideoWidth: Int = 0
    private var captureVideoHeight: Int = 0

    // Demo Mode: timestamps (seconds-since-start) of mouse-down events. Used
    // by the post-process pass to trigger a brief "punch zoom" around clicks
    // — the signature professional screen-recorder effect.
    private var clickTimes: [Double] = []
    private var clickMonitor: Any?

    private override init() {}

    func toggle() {
        switch lifecycleState {
        case .idle:
            startRecording()
        case .countingDown:
            // Hotkey pressed during countdown → cancel.
            CountdownOverlay.shared.cancel()
            cancelCameraOverlay()
            lifecycleState = .idle
        case .recording:
            stopRecording()
        case .starting, .stopping:
            postNotification(title: "Screen Recording", body: "Recording is finishing up — try again in a moment.")
        }
    }

    private func startRecording() {
        // F5: Request notification auth lazily — only when the user actually starts recording.
        ensureNotificationAuth()
        guard checkPermissions() else { return }

        // macOS 14+: go straight to the picker. The countdown runs AFTER the
        // user picks what to share (see SCContentSharingPickerObserver below),
        // so they can pick → compose during 3-2-1 → recording starts. Showing
        // the countdown before the picker would just stall the picker.
        if #available(macOS 14, *) {
            beginCapture()
            return
        }

        // macOS 13 fallback: no picker, so the countdown still runs first.
        // Stored as Int seconds; 0 = disabled. Default 3 when key never set.
        let raw = UserDefaults.standard.object(forKey: PreferenceKey.recordingCountdownSeconds.rawValue) as? Int
        let countdownSeconds = raw ?? 3

        guard countdownSeconds > 0 else {
            beginCapture()
            return
        }

        prepareCameraOverlayIfEnabled()
        lifecycleState = .countingDown
        CountdownOverlay.shared.show(seconds: countdownSeconds) { [weak self] in
            guard let self else { return }
            // If the user (or another path) reset state during the countdown,
            // bail without starting capture.
            guard self.lifecycleState == .countingDown else { return }
            self.beginCapture()
        }
    }

    // Bundles everything the SCStream startup path needs, regardless of where
    // the SCContentFilter came from (system picker vs. legacy auto-pick).
    fileprivate struct StreamSetup {
        let filter: SCContentFilter
        let width: Int        // pixels
        let height: Int       // pixels
        let pointHeight: Int  // points — basis for cursor Y-flip in Demo Mode
        let scale: Double     // points → pixels factor
    }

    private func beginCapture() {
        lifecycleState = .starting
        Self.frameCallbackCounter = 0

        // macOS 14+: hand control to SCContentSharingPicker. The user picks
        // what to share via Apple's system UI, so we never "bypass the system
        // private window picker" — no scary privacy dialog on macOS 15+.
        if #available(macOS 14, *) {
            presentContentPicker()
            return
        }

        // macOS 13 fallback: build the filter ourselves (always the main
        // display, excluding our own windows). This path doesn't trigger the
        // bypass dialog because macOS 15 doesn't run there.
        Task { @MainActor in
            do {
                let setup = try await self.buildLegacySetup()
                await self.startStream(with: setup)
            } catch {
                // F6: Sanitize error messages to avoid leaking file paths.
                postNotification(title: "Screen Recording Failed", body: sanitizedBody(for: error))
                self.cancelCameraOverlay()
                self.lifecycleState = .idle
            }
        }
    }

    @MainActor
    private func buildLegacySetup() async throws -> StreamSetup {
        let content = try await SCShareableContent.current
        mLog.log("SCShareableContent: displays=\(content.displays.count, privacy: .public) windows=\(content.windows.count, privacy: .public) applications=\(content.applications.count, privacy: .public)")
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw RecorderError.noPrimaryDisplay
        }
        mLog.log("using display \(display.displayID, privacy: .public) size=\(display.width, privacy: .public)x\(display.height, privacy: .public)")

        let ownWindows = content.windows.filter {
            $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)

        // P9: SCDisplay.width/height are POINTS, SCStreamConfiguration is PIXELS.
        // Multiply by the screen scale or the Retina capture comes out at half
        // native resolution (the "blurry MP4" symptom).
        let scale = Int(NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == display.displayID
        }?.backingScaleFactor ?? 2.0)

        return StreamSetup(
            filter: filter,
            width: display.width * scale,
            height: display.height * scale,
            pointHeight: display.height,
            scale: Double(scale)
        )
    }

    @available(macOS 14, *)
    private func presentContentPicker() {
        let picker = SCContentSharingPicker.shared
        picker.add(self)
        picker.maximumStreamCount = 1

        var config = SCContentSharingPickerConfiguration()
        config.allowedPickerModes = [.singleDisplay, .singleWindow, .multipleApplications]
        // Hide our own UI (countdown overlay, menubar popover) from the picker
        // selection list — the user shouldn't be able to pick Macaveli itself.
        if let bundleID = Bundle.main.bundleIdentifier {
            config.excludedBundleIDs = [bundleID]
        }
        picker.defaultConfiguration = config

        picker.isActive = true
        picker.present()
    }

    @available(macOS 14, *)
    fileprivate func detachPicker() {
        let picker = SCContentSharingPicker.shared
        picker.isActive = false
        picker.remove(self)
    }

    @MainActor
    fileprivate func startStream(with setup: StreamSetup) async {
        do {
            mLog.log("starting stream \(setup.width, privacy: .public)x\(setup.height, privacy: .public) (scale=\(setup.scale, privacy: .public))")

            let fps = Self.preferredFps()
            let config = SCStreamConfiguration()
            config.width = setup.width
            config.height = setup.height
            config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(fps))
            config.queueDepth = 8
            config.capturesAudio = true
            config.sampleRate = 48000
            config.channelCount = 2

            let captureMic = await Self.resolveMicrophoneCapture()
            if #available(macOS 15, *), captureMic {
                config.captureMicrophone = true
            }
            // P8: Explicit pixel format and cursor visibility.
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true

            let mp4URL = RecordingFileNamer.nextURL(format: .mp4)
            self.outputMP4URL = mp4URL

            try self.setupAssetWriter(outputURL: mp4URL, width: setup.width, height: setup.height, fps: fps, includeMic: captureMic)

            let stream = SCStream(filter: setup.filter, configuration: config, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.writerQueue)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.writerQueue)
            if #available(macOS 15, *), captureMic {
                try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: self.writerQueue)
            }
            self.stream = stream

            try await stream.startCapture()
            mLog.log("stream.startCapture returned successfully; awaiting frames…")

            self.lifecycleState = .recording

            // Ensure the camera overlay is up (covers the countdown-disabled
            // path); idempotent if it was already started during the countdown.
            self.prepareCameraOverlayIfEnabled()

            // Demo Mode cursor sampling — accurate when the user picks the
            // entire screen; offset by the picked window's origin when they
            // pick a window (acceptable trade-off; the auto-zoom still tracks
            // the cursor's motion).
            self.captureDisplayPointHeight = setup.pointHeight
            self.captureScaleFactor = setup.scale
            self.captureVideoWidth = setup.width
            self.captureVideoHeight = setup.height
            self.startCursorSampling()
            self.startClickTracking()

            // P3: Schedule auto-stop for GIF max duration.
            let currentFormat = self.recordingFormat()
            if currentFormat == .gif {
                let maxSeconds = UserDefaults.standard.integer(forKey: PreferenceKey.recordingGifMaxSeconds.rawValue)
                let effectiveMax = maxSeconds > 0 ? maxSeconds : 30
                let item = DispatchWorkItem { [weak self] in
                    guard let self, self.lifecycleState == .recording, self.recordingFormat() == .gif else { return }
                    self.postNotification(
                        title: "Screen Recording",
                        body: "GIF max duration of \(effectiveMax) seconds reached."
                    )
                    self.stopRecording()
                }
                self.gifAutoStopItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(effectiveMax), execute: item)
            }
        } catch {
            // F6: Sanitize error messages to avoid leaking file paths.
            postNotification(title: "Screen Recording Failed", body: sanitizedBody(for: error))
            self.cancelCameraOverlay()
            self.lifecycleState = .idle
        }
    }

    /// Shared teardown helper called by both `stopRecording` (clean path) and
    /// `didStopWithError` (error path). Finalizes the AVAssetWriter, stops the
    /// mic session, nils all writer state, and optionally deletes the partial
    /// output file.
    ///
    /// - Parameters:
    ///   - deletePartialFile: When `true`, removes `outputMP4URL` after
    ///     `finishWriting` completes (used on the error path).
    ///   - completionBody: When non-nil, posts a "Screen Recording Stopped"
    ///     notification with this body after teardown (used on the error path).
    ///
    /// - Returns: The captured `outputMP4URL` before it is nilled, so the
    ///   success path in `stopRecording` can continue GIF conversion.
    @discardableResult
    private func teardown(deletePartialFile: Bool, completionBody: String?) async -> URL? {
        // Stop cursor sampling first so we don't capture spurious samples
        // after the user has hit stop.
        await MainActor.run {
            self.stopCursorSampling()
            self.stopClickTracking()
        }

        // Cancel the GIF auto-stop timer.
        gifAutoStopItem?.cancel()
        gifAutoStopItem = nil

        // Capture and nil out the stream reference so no more frames arrive.
        let capturedStream = self.stream
        self.stream = nil
        try? await capturedStream?.stopCapture()

        // Finalize the asset writer on writerQueue. Returns true iff a writing
        // session actually ran (at least one complete frame arrived).
        let hadSession: Bool = await withCheckedContinuation { continuation in
            self.writerQueue.async {
                guard let writer = self.assetWriter else {
                    mLog.error("teardown: no AVAssetWriter")
                    continuation.resume(returning: false)
                    return
                }
                let sessionRan = self.sessionStarted
                self.videoInput?.markAsFinished()
                self.systemAudioInput?.markAsFinished()
                self.micAudioInput?.markAsFinished()
                // F10: No session ever started → cancel; AVAssetWriter deletes
                // the 0-byte placeholder for us.
                guard sessionRan else {
                    mLog.error("teardown: cancelling — no session ever started (no .complete frames received)")
                    writer.cancelWriting()
                    continuation.resume(returning: false)
                    return
                }
                writer.finishWriting {
                    mLog.log("finishWriting status=\(writer.status.rawValue, privacy: .public) error=\(String(describing: writer.error), privacy: .public)")
                    continuation.resume(returning: true)
                }
            }
        }

        // Capture outputMP4URL before clearing writer state.
        let capturedMP4URL = self.outputMP4URL

        // Clear all writer state on writerQueue.
        self.writerQueue.sync {
            self.assetWriter = nil
            self.videoInput = nil
            self.systemAudioInput = nil
            self.micAudioInput = nil
            self.videoAdaptor = nil
            self.discCache.removeAll()
            self.sessionStarted = false
        }

        // Tear down the camera overlay regardless of how the recording ended.
        await MainActor.run {
            CameraOverlayWindow.shared.hide()
            CameraManager.shared.stop()
        }

        // Decide whether to KEEP the output file.
        //  - Error path (deletePartialFile=true): always delete.
        //  - No session: file was already cancelled by AVAssetWriter.
        //  - Session ran: keep the file, even if AVAssetWriter reported a
        //    non-.completed status — the partial MP4 is almost always playable.
        let url = capturedMP4URL
        let fileExists = url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let fileSize = url.flatMap { Self.fileSize(at: $0) } ?? 0
        mLog.log("teardown result hadSession=\(hadSession, privacy: .public) url=\(url?.path ?? "nil", privacy: .public) exists=\(fileExists, privacy: .public) size=\(fileSize, privacy: .public)")

        let shouldDelete = deletePartialFile || (!hadSession)
        if shouldDelete, let url = capturedMP4URL {
            try? FileManager.default.removeItem(at: url)
        }

        // F2: Transition to idle on main thread so @Published isRecording fires correctly.
        await MainActor.run {
            self.outputMP4URL = nil
            self.lifecycleState = .idle
        }

        // Post error notification if requested.
        if let body = completionBody {
            postNotification(title: "Screen Recording Stopped", body: body)
        }

        // Return nil only when there's nothing usable to surface to the caller.
        if shouldDelete { return nil }
        // Also nil out if the file genuinely doesn't exist or is empty — at
        // that point there's nothing the caller can reveal or convert.
        guard fileExists && fileSize > 0 else { return nil }
        return capturedMP4URL
    }

    private static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return attrs[.size] as? Int64
    }

    private func stopRecording() {
        lifecycleState = .stopping
        let clipboardCount = NSPasteboard.general.changeCount

        Task {
            let mp4URL = await teardown(deletePartialFile: false, completionBody: nil)

            let format = self.recordingFormat()
            guard let mp4URL else {
                // F10: Writer produced no usable file (stop pressed before any
                // complete frame, or AVAssetWriter failure). teardown already
                // cleared lifecycle.
                postNotification(
                    title: "Screen Recording Failed",
                    body: "Recording was too short to save. Try holding the recording for at least a second."
                )
                return
            }

            if format == .gif {
                await MainActor.run { self.isConverting = true }

                // Demo Mode for GIF: bake the auto-zoom into the source MP4 so
                // the GIF that ffmpeg generates from it inherits the effect.
                let demoOnGif = UserDefaults.standard.bool(forKey: PreferenceKey.recordingDemoMode.rawValue)
                let gifSamples = self.cursorSamples
                let gifClicks = self.clickTimes
                self.cursorSamples.removeAll()
                self.clickTimes.removeAll()
                mLog.log("GIF stop: demoOn=\(demoOnGif, privacy: .public) samples=\(gifSamples.count, privacy: .public) clicks=\(gifClicks.count, privacy: .public) video=\(self.captureVideoWidth, privacy: .public)x\(self.captureVideoHeight, privacy: .public)")
                if demoOnGif {
                    await withCheckedContinuation { continuation in
                        RecordingExporter.applyDemoMode(
                            input: mp4URL,
                            videoWidth: self.captureVideoWidth,
                            videoHeight: self.captureVideoHeight,
                            cursorSamples: gifSamples,
                            clickTimes: gifClicks
                        ) { _ in continuation.resume() }
                    }
                }

                let gifURL = mp4URL.deletingLastPathComponent()
                    .appendingPathComponent(mp4URL.deletingPathExtension().lastPathComponent)
                    .appendingPathExtension("gif")

                let gifMaxHeight = UserDefaults.standard.integer(forKey: PreferenceKey.recordingGifMaxHeight.rawValue)
                let effectiveMaxHeight = gifMaxHeight > 0 ? gifMaxHeight : 1080

                let gifFps = Self.preferredGifFps()
                let savedGIF: URL? = await withCheckedContinuation { continuation in
                    RecordingExporter.convertMP4ToGIF(
                        input: mp4URL,
                        output: gifURL,
                        fps: gifFps,
                        maxHeight: effectiveMaxHeight
                    ) { result in
                        switch result {
                        case .success(let url):
                            try? FileManager.default.removeItem(at: mp4URL)
                            continuation.resume(returning: url)
                        case .failure(let error):
                            // F6: Sanitize GIF export error messages.
                            self.postNotification(title: "GIF Export Failed", body: self.sanitizedBody(for: error))
                            continuation.resume(returning: nil)
                        }
                    }
                }
                if let savedGIF {
                    await self.deliver(savedGIF, format: .gif, clipboardCount: clipboardCount)
                }
                await MainActor.run {
                    self.isConverting = false
                    // lifecycleState was already set to .idle in teardown; this is a no-op
                    // but kept explicit for clarity.
                    self.lifecycleState = .idle
                }
            } else {
                let demoOn = UserDefaults.standard.bool(forKey: PreferenceKey.recordingDemoMode.rawValue)
                let optimizeOn = UserDefaults.standard.bool(forKey: PreferenceKey.recordingOptimizeMP4.rawValue)
                let samples = self.cursorSamples
                let clicks = self.clickTimes
                self.cursorSamples.removeAll()
                self.clickTimes.removeAll()

                await MainActor.run { self.isConverting = true }

                // Mic + system audio land on separate tracks; most players
                // (and the ffmpeg passes below) only pick up the first one,
                // so fold them into a single track before anything else.
                await withCheckedContinuation { continuation in
                    RecordingExporter.mixAudioTracks(input: mp4URL) { _ in continuation.resume() }
                }

                // Demo Mode: re-encode with auto-zoom toward cursor path.
                if demoOn {
                    await withCheckedContinuation { continuation in
                        RecordingExporter.applyDemoMode(
                            input: mp4URL,
                            videoWidth: self.captureVideoWidth,
                            videoHeight: self.captureVideoHeight,
                            cursorSamples: samples,
                            clickTimes: clicks
                        ) { _ in continuation.resume() }
                    }
                }

                // Optional optimize-for-sharing pass.
                if optimizeOn {
                    await withCheckedContinuation { continuation in
                        RecordingExporter.optimizeMP4(input: mp4URL) { _ in continuation.resume() }
                    }
                }

                await self.deliver(mp4URL, format: .mp4, clipboardCount: clipboardCount)

                await MainActor.run {
                    self.isConverting = false
                    self.lifecycleState = .idle
                }
            }
        }
    }

    /// Announces a finished recording. With automatic sharing on it is uploaded
    /// instead of being shown in Finder.
    private func deliver(_ url: URL, format: RecordingFormat, clipboardCount: Int) async {
        postNotification(title: "Recording Saved", body: url.lastPathComponent)
        let automatic = ShareManager.isAutomatic
        if !automatic { Self.revealInFinder(url: url) }
        guard automatic || !ShareManager.hasAsked else { return }

        let capture = await ShareCapture.recording(url, format: format, clipboardCount: clipboardCount)
        await MainActor.run {
            if automatic {
                ShareManager.shared.share(capture)
            } else {
                ShareManager.shared.ask(about: capture)
            }
        }
    }

    // MARK: - Camera overlay

    private static func cameraOverlayEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: PreferenceKey.recordingCameraOverlay.rawValue)
    }

    /// Whether composited frames should be produced for the current frame.
    /// Read from the writer queue; UserDefaults access is thread-safe.
    private func cameraOverlayActive() -> Bool {
        Self.cameraOverlayEnabled()
    }

    /// If the user enabled the camera overlay, request access (if needed),
    /// start the capture session, and show the draggable bubble. Idempotent —
    /// safe to call at countdown start and again at stream start.
    private func prepareCameraOverlayIfEnabled() {
        guard Self.cameraOverlayEnabled() else { return }
        CameraManager.requestAccess { [weak self] granted in
            guard granted else {
                self?.postNotification(
                    title: "Camera Access Needed",
                    body: "Grant camera access in System Settings to include your camera in recordings."
                )
                return
            }
            CameraManager.shared.start()
            CameraOverlayWindow.shared.show()
        }
    }

    /// Hides the bubble and stops the camera. Safe to call when inactive — used
    /// on the cancel/error paths that bypass `teardown`.
    private func cancelCameraOverlay() {
        DispatchQueue.main.async {
            CameraOverlayWindow.shared.hide()
            CameraManager.shared.stop()
        }
    }

    /// Composites the mirrored, circular camera bubble onto `screen` at the
    /// persisted normalized position and size. Returns nil on any failure so the caller
    /// can fall back to the untouched screen frame.
    private func compositeCameraOverlay(screen sampleBuffer: CMSampleBuffer, camera: CVPixelBuffer) -> CVPixelBuffer? {
        guard let screenBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              let pool = videoAdaptor?.pixelBufferPool else { return nil }

        let width = CVPixelBufferGetWidth(screenBuffer)
        let height = CVPixelBufferGetHeight(screenBuffer)
        guard width > 0, height > 0 else { return nil }

        let base = CIImage(cvPixelBuffer: screenBuffer)

        let diameter = (CGFloat(min(width, height)) * CGFloat(CameraOverlayDefaults.diameterFraction())).rounded()
        guard diameter >= 8, let bubble = cameraBubble(camera: camera, diameter: diameter) else { return nil }

        // Normalized center (top-left origin) → CoreImage bottom-left origin.
        let center = CameraOverlayDefaults.center()
        let cx = CGFloat(center.x) * CGFloat(width)
        let cyTop = CGFloat(center.y) * CGFloat(height)
        let cyBottom = CGFloat(height) - cyTop
        let tx = (cx - diameter / 2).rounded()
        let ty = (cyBottom - diameter / 2).rounded()

        let placed = bubble.transformed(by: CGAffineTransform(translationX: tx, y: ty))
        let composed = placed.composited(over: base).cropped(to: base.extent)

        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess,
              let outBuffer = out else { return nil }
        ciContext.render(composed, to: outBuffer)
        return outBuffer
    }

    /// Builds the bubble: a white disc (ring) with the mirrored, aspect-filled,
    /// circularly-clipped camera image centered on top. Extent is the disc at
    /// origin (0, 0) so the caller only has to translate it into place.
    private func cameraBubble(camera: CVPixelBuffer, diameter: CGFloat) -> CIImage? {
        let ring = max(2, (diameter * 0.025).rounded())
        let camDiameter = diameter - 2 * ring
        guard camDiameter > 0 else { return nil }

        var cam = CIImage(cvPixelBuffer: camera)
        let cw = cam.extent.width, ch = cam.extent.height
        guard cw > 0, ch > 0 else { return nil }

        // Selfie mirror, then aspect-fill into a centered square of camDiameter.
        cam = cam.transformed(by: CGAffineTransform(translationX: cw, y: 0).scaledBy(x: -1, y: 1))
        let scale = camDiameter / min(cw, ch)
        cam = cam.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ext = cam.extent
        let cropX = ext.minX + (ext.width - camDiameter) / 2
        let cropY = ext.minY + (ext.height - camDiameter) / 2
        cam = cam.cropped(to: CGRect(x: cropX, y: cropY, width: camDiameter, height: camDiameter))
        cam = cam.transformed(by: CGAffineTransform(translationX: -cropX, y: -cropY))

        // Clip to a circle, then sit it on the white ring backdrop.
        let camMask = whiteDisc(diameter: camDiameter)
        let clipped = cam.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage.empty(),
            kCIInputMaskImageKey: camMask
        ])
        let camPlaced = clipped.transformed(by: CGAffineTransform(translationX: ring, y: ring))
        let backdrop = whiteDisc(diameter: diameter)
        // A live resize asks for new diameters every frame; keep only this
        // frame's two discs so the cache can't grow with each size.
        if discCache.count > 2 {
            discCache = discCache.filter { $0.key == diameter || $0.key == camDiameter }
        }
        return camPlaced.composited(over: backdrop)
    }

    /// A white, antialiased circle of `diameter` px on a transparent field,
    /// extent (0, 0, diameter, diameter). Memoized while the size is in use.
    private func whiteDisc(diameter: CGFloat) -> CIImage {
        if let cached = discCache[diameter] { return cached }
        let gradient = CIFilter.radialGradient()
        gradient.center = CGPoint(x: diameter / 2, y: diameter / 2)
        gradient.radius0 = Float(diameter / 2 - 1)
        gradient.radius1 = Float(diameter / 2)
        gradient.color0 = CIColor.white
        gradient.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 0)
        let disc = (gradient.outputImage ?? CIImage.empty())
            .cropped(to: CGRect(x: 0, y: 0, width: diameter, height: diameter))
        discCache[diameter] = disc
        return disc
    }

    // MARK: - Cursor sampling (Demo Mode)

    private func startCursorSampling() {
        cursorSamples.removeAll(keepingCapacity: true)
        recordingWallStart = Date()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33))
        timer.setEventHandler { [weak self] in
            self?.sampleCursor()
        }
        timer.resume()
        cursorSampler = timer
    }

    private func stopCursorSampling() {
        cursorSampler?.cancel()
        cursorSampler = nil
        recordingWallStart = nil
    }

    private func startClickTracking() {
        clickTimes.removeAll(keepingCapacity: true)
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            guard let self, let start = self.recordingWallStart else { return }
            self.clickTimes.append(Date().timeIntervalSince(start))
        }
    }

    private func stopClickTracking() {
        if let monitor = clickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        clickMonitor = nil
    }

    private func sampleCursor() {
        guard let start = recordingWallStart else { return }
        // NSEvent.mouseLocation: screen points, bottom-left origin.
        let loc = NSEvent.mouseLocation
        let pointHeight = Double(captureDisplayPointHeight)
        let scale = captureScaleFactor
        // Flip to top-left origin, then convert points → video pixels.
        let pixelX = loc.x * scale
        let pixelY = (pointHeight - loc.y) * scale
        let t = Date().timeIntervalSince(start)
        cursorSamples.append(CursorSample(time: t, x: pixelX, y: pixelY))
    }

    /// Reads the user-selected quality preset, defaulting to `.high`.
    private static func preferredQuality() -> RecordingQuality {
        let raw = UserDefaults.standard.string(forKey: PreferenceKey.recordingQuality.rawValue) ?? ""
        return RecordingQuality(rawValue: raw) ?? .defaultValue
    }

    /// Reads the user-selected fps, defaulting to 30.
    private static func preferredFps() -> Int {
        let raw = UserDefaults.standard.integer(forKey: PreferenceKey.recordingFps.rawValue)
        return RecordingFps(rawValue: raw)?.rawValue ?? RecordingFps.defaultValue.rawValue
    }

    /// Reads the user-selected GIF fps, defaulting to 15.
    private static func preferredGifFps() -> Int {
        let raw = UserDefaults.standard.integer(forKey: PreferenceKey.recordingGifFps.rawValue)
        return GifFps(rawValue: raw)?.rawValue ?? GifFps.defaultValue.rawValue
    }

    /// Reveals the saved recording in Finder. Uses `activateFileViewerSelecting`
    /// so Finder opens the containing folder AND highlights the new file.
    private static func revealInFinder(url: URL) {
        DispatchQueue.main.async {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func setupAssetWriter(outputURL: URL, width: Int, height: Int, fps: Int, includeMic: Bool) throws {
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)

        // P10: Explicit H.264 bitrate derived from the user-selected quality
        // preset. The default AVAssetWriter bitrate is too low for screen
        // content, which is why text/UI looked soft in earlier versions.
        let quality = Self.preferredQuality()
        let bitsPerSecond = Double(width * height * fps) * quality.bitsPerPixelPerSecond
        let bitrate = max(4_000_000, min(80_000_000, Int(bitsPerSecond)))
        mLog.log("encoding \(width, privacy: .public)x\(height, privacy: .public)@\(fps, privacy: .public) quality=\(quality.rawValue, privacy: .public) bitrate=\(bitrate / 1_000_000, privacy: .public)Mbps")

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoExpectedSourceFrameRateKey: fps
            ]
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192000
        ]
        let sysAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        sysAudioInput.expectsMediaDataInRealTime = true

        guard writer.canAdd(vInput),
              writer.canAdd(sysAudioInput) else {
            throw RecorderError.cannotAddInputs
        }

        writer.add(vInput)
        writer.add(sysAudioInput)

        var micInput: AVAssetWriterInput?
        if includeMic {
            let micSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: micSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                micInput = input
            } else {
                mLog.error("cannot add mic input; recording without microphone")
            }
        }

        // Pixel-buffer adaptor used only when the camera overlay is active —
        // its pool supplies the destination buffers for composited frames.
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )

        writer.startWriting()

        self.assetWriter = writer
        self.videoInput = vInput
        self.systemAudioInput = sysAudioInput
        self.micAudioInput = micInput
        self.videoAdaptor = adaptor
        self.sessionStarted = false
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        Self.frameCallbackCounter += 1
        if Self.frameCallbackCounter == 1 || Self.frameCallbackCounter % 30 == 0 {
            mLog.log("frame callback #\(Self.frameCallbackCounter, privacy: .public) type=\(type.rawValue, privacy: .public) dataReady=\(CMSampleBufferDataIsReady(sampleBuffer), privacy: .public) writerStatus=\(self.assetWriter?.status.rawValue ?? -1, privacy: .public)")
        }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        guard let writer = assetWriter, writer.status == .writing else { return }

        switch type {
        case .screen:
            // SCStream delivers SCStreamFrameInfo.status on the FIRST SAMPLE's
            // attachment dictionary (via CMSampleBufferGetSampleAttachmentsArray),
            // NOT as a buffer-level attachment (CMGetAttachment). Using the wrong
            // API silently returns nil and every frame gets rejected — which is
            // exactly what was happening before this fix.
            guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let attachments = attachmentsArray.first else {
                if Self.frameCallbackCounter <= 3 {
                    mLog.log("screen frame #\(Self.frameCallbackCounter, privacy: .public) no attachments array")
                }
                return
            }
            let statusValue = (attachments[SCStreamFrameInfo.status] as? Int)
                ?? (attachments[SCStreamFrameInfo.status] as? NSNumber)?.intValue
            if Self.frameCallbackCounter <= 3 {
                mLog.log("screen frame #\(Self.frameCallbackCounter, privacy: .public) status=\(statusValue ?? -1, privacy: .public)")
            }
            guard let statusValue,
                  let frameStatus = SCFrameStatus(rawValue: statusValue),
                  frameStatus == .complete else {
                return
            }

            if !sessionStarted {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                writer.startSession(atSourceTime: pts)
                sessionStarted = true
                mLog.log("first frame received, session started at pts=\(CMTimeGetSeconds(pts), privacy: .public)s")
            }

            if videoInput?.isReadyForMoreMediaData == true {
                // Camera overlay: composite the bubble into the frame and append
                // the result through the adaptor. Any failure falls back to the
                // untouched screen frame so a recording is never lost.
                if cameraOverlayActive(),
                   let camera = CameraManager.shared.latestPixelBuffer(),
                   let composited = compositeCameraOverlay(screen: sampleBuffer, camera: camera) {
                    let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                    videoAdaptor?.append(composited, withPresentationTime: pts)
                } else {
                    videoInput?.append(sampleBuffer)
                }
            }

        case .audio:
            if !sessionStarted { return }
            if systemAudioInput?.isReadyForMoreMediaData == true {
                systemAudioInput?.append(sampleBuffer)
            }

        case .microphone:
            if !sessionStarted { return }
            if micAudioInput?.isReadyForMoreMediaData == true {
                micAudioInput?.append(sampleBuffer)
            }

        @unknown default:
            break
        }
    }

    // F1 + F2: Error path now delegates to teardown, which handles all resource
    // cleanup and posts to main before mutating @Published state.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task {
            // F6: Sanitize error body to avoid leaking file paths.
            await teardown(deletePartialFile: true, completionBody: sanitizedBody(for: error))
        }
    }

    // Screen recording permission is the only hard gate. System audio comes
    // through the SCStream under the same permission; the microphone is
    // optional (see `resolveMicrophoneCapture`) and never blocks a recording.
    /// Whether this recording should capture the microphone. Requires macOS 15
    /// (`SCStreamConfiguration.captureMicrophone`), MP4 output (GIFs have no
    /// audio), the Microphone setting on (default), and mic access. Prompts
    /// for access the first time; if denied, records without the mic and
    /// points the user at System Settings instead of failing.
    @MainActor
    private static func resolveMicrophoneCapture() async -> Bool {
        guard #available(macOS 15, *) else { return false }
        let enabled = UserDefaults.standard.object(forKey: PreferenceKey.recordingMicrophone.rawValue) as? Bool ?? true
        guard enabled, shared.recordingFormat() == .mp4 else { return false }

        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            shared.postNotification(
                title: "Recording Without Microphone",
                body: "Allow Macaveli under Privacy & Security → Microphone, or turn Microphone off in Record settings."
            )
            return false
        }
    }

    private func checkPermissions() -> Bool {
        guard PermissionsManager.hasScreenRecordingPermission() else {
            PermissionsManager.requestScreenRecordingPermission {
                PermissionsManager.openPreferences(at: .screenRecording)
            }
            postNotification(
                title: "Screen Recording Permission Required",
                body: "Grant Screen Recording access in System Settings, then relaunch Macaveli."
            )
            return false
        }
        return true
    }

    private func recordingFormat() -> RecordingFormat {
        let raw = UserDefaults.standard.string(forKey: PreferenceKey.recordingFormat.rawValue) ?? ""
        return RecordingFormat(rawValue: raw) ?? .mp4
    }

    private func postNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // F5: Lazy notification auth — only requested on first recording attempt.
    private func ensureNotificationAuth() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    // F6: Sanitize error bodies so system errors with POSIX paths are not exposed.
    private func sanitizedBody(for error: Error) -> String {
        if let recorderError = error as? RecorderError {
            return recorderError.errorDescription ?? "Unknown error."
        }
        if let exporterError = error as? RecordingExporter.ExporterError {
            return exporterError.errorDescription ?? "Unknown error."
        }
        return "An error occurred. See Console for details."
    }

    enum RecorderError: LocalizedError {
        case cannotAddInputs
        case noPrimaryDisplay

        var errorDescription: String? {
            switch self {
            case .cannotAddInputs:
                return "Cannot add inputs to AVAssetWriter."
            case .noPrimaryDisplay:
                return "Could not find the primary display."
            }
        }
    }
}

// MARK: - SCContentSharingPickerObserver (macOS 14+)

@available(macOS 14, *)
extension ScreenRecorder: SCContentSharingPickerObserver {
    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        detachPicker()

        // Warm up the camera + bubble now so it's visible during the countdown
        // and the user can position it before frames hit disk.
        prepareCameraOverlayIfEnabled()

        // filter.contentRect is in POINTS; multiply by pointPixelScale for the
        // SCStreamConfiguration pixel dimensions.
        let scale = Double(filter.pointPixelScale)
        let setup = StreamSetup(
            filter: filter,
            width: Int(filter.contentRect.width * CGFloat(scale)),
            height: Int(filter.contentRect.height * CGFloat(scale)),
            pointHeight: Int(filter.contentRect.height),
            scale: scale
        )

        DispatchQueue.main.async {
            // Now that the user has chosen what to share, run the countdown
            // (if configured) and *then* start the stream — giving them a
            // moment to compose the screen before frames hit disk.
            let raw = UserDefaults.standard.object(forKey: PreferenceKey.recordingCountdownSeconds.rawValue) as? Int
            let countdownSeconds = raw ?? 3

            guard countdownSeconds > 0 else {
                Task { @MainActor in
                    await self.startStream(with: setup)
                }
                return
            }

            self.lifecycleState = .countingDown
            CountdownOverlay.shared.show(seconds: countdownSeconds) { [weak self] in
                guard let self else { return }
                // Bail if the user cancelled during countdown — `toggle()`
                // would have flipped lifecycleState to .idle.
                guard self.lifecycleState == .countingDown else { return }
                self.lifecycleState = .starting
                Task { @MainActor in
                    await self.startStream(with: setup)
                }
            }
        }
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        detachPicker()
        cancelCameraOverlay()
        Task { @MainActor in
            self.lifecycleState = .idle
        }
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        detachPicker()
        cancelCameraOverlay()
        postNotification(title: "Screen Recording Failed", body: sanitizedBody(for: error))
        Task { @MainActor in
            self.lifecycleState = .idle
        }
    }
}
