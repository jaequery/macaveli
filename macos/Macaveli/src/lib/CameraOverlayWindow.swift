import AppKit
import AVFoundation
import os

private let coLog = Logger(subsystem: "com.jaequery.Macaveli", category: "camera-overlay")

/// Floating camera bubble shown during a recording. It is the WYSIWYG handle:
/// the user drags it to place the camera, or drags its rim to resize it, and
/// the recorder composites its own copy of the same camera frame at the
/// matching spot and size on the recorded canvas (this panel is a Macaveli window, so SCStream's
/// `excludingWindows` / `excludedBundleIDs` pass keeps it out of the capture —
/// no double image).
///
/// Position (normalized center, top-left origin) and size (fraction of the
/// shorter screen side) are persisted via `CameraOverlayDefaults`, so they
/// survive across sessions and map cleanly into the recorded video's pixel
/// space.
final class CameraOverlayWindow {
    static let shared = CameraOverlayWindow()

    private var panel: NSPanel?
    private var bubble: CameraBubbleView?

    private init() {}

    /// Shows the bubble at the persisted (or default bottom-right) position.
    /// Idempotent. The caller is responsible for starting `CameraManager`.
    func show() {
        DispatchQueue.main.async {
            guard self.panel == nil else {
                self.panel?.orderFrontRegardless()
                return
            }
            guard let screen = NSScreen.main else { return }

            let diameter = Self.diameter(on: screen)
            let origin = Self.origin(for: CameraOverlayDefaults.center(), diameter: diameter, on: screen)
            let rect = NSRect(origin: origin, size: CGSize(width: diameter, height: diameter))

            let panel = NSPanel(
                contentRect: rect,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.isReleasedWhenClosed = false

            let bubble = CameraBubbleView(frame: NSRect(origin: .zero, size: rect.size))
            bubble.onMoved = { [weak self] in self?.persistCenter() }
            bubble.onResize = { [weak self] diameter, center in
                self?.resize(to: diameter, around: center)
            }
            panel.contentView = bubble
            panel.orderFrontRegardless()

            self.panel = panel
            self.bubble = bubble
            coLog.log("camera overlay shown diameter=\(Int(diameter), privacy: .public)")
        }
    }

    /// Hides and tears down the bubble.
    func hide() {
        DispatchQueue.main.async {
            self.panel?.orderOut(nil)
            self.bubble?.detachPreview()
            self.bubble = nil
            self.panel = nil
        }
    }

    // MARK: - Geometry

    private static func diameter(on screen: NSScreen) -> CGFloat {
        let shortest = min(screen.frame.width, screen.frame.height)
        return (shortest * CGFloat(CameraOverlayDefaults.diameterFraction())).rounded()
    }

    /// The screen a bubble centered at `center` (global coordinates) sits on.
    private static func screen(containing center: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.main
    }

    /// Resizes the bubble around a fixed `center`. The size is saved on every
    /// call, not just at the end of the drag, because the recorder reads it per
    /// frame — that is what makes a mid-recording resize smooth in the video.
    private func resize(to requested: CGFloat, around center: CGPoint) {
        guard let panel, let screen = Self.screen(containing: center) else { return }
        let shortest = min(screen.frame.width, screen.frame.height)
        CameraOverlayDefaults.setDiameterFraction(Double(requested / shortest))

        // Read back so the on-screen size is the clamped one the video uses.
        let diameter = Self.diameter(on: screen)
        guard diameter != panel.frame.width else { return }
        let frame = NSRect(
            x: center.x - diameter / 2,
            y: center.y - diameter / 2,
            width: diameter,
            height: diameter
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.setFrame(frame, display: true)
        CATransaction.commit()
        panel.invalidateShadow()
    }

    /// Converts a normalized center (top-left origin) into the window's
    /// bottom-left origin in global screen coordinates.
    private static func origin(for center: (x: Double, y: Double), diameter: CGFloat, on screen: NSScreen) -> CGPoint {
        let f = screen.frame
        let cxTop = CGFloat(center.x) * f.width
        let cyTop = CGFloat(center.y) * f.height
        let globalCenterX = f.minX + cxTop
        let globalCenterY = f.minY + (f.height - cyTop) // flip top-left → bottom-left
        return CGPoint(x: globalCenterX - diameter / 2, y: globalCenterY - diameter / 2)
    }

    /// Persists the bubble's current center as a normalized top-left fraction
    /// of the screen it sits on.
    private func persistCenter() {
        guard let panel else { return }
        let frame = panel.frame
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let screen = Self.screen(containing: center) else { return }
        let f = screen.frame
        let cxTop = center.x - f.minX
        let cyTop = f.height - (center.y - f.minY) // bottom-left → top-left
        CameraOverlayDefaults.setCenter(x: Double(cxTop / f.width), y: Double(cyTop / f.height))
    }
}

/// Circular, mirrored live-camera view. Dragging inside moves its host window;
/// dragging the rim asks the owner to resize it around its center.
private final class CameraBubbleView: NSView {
    var onMoved: (() -> Void)?

    /// Requested diameter and the fixed center, in global screen coordinates.
    var onResize: ((_ diameter: CGFloat, _ center: CGPoint) -> Void)?

    /// Width of the band along the circle's edge that resizes instead of moves.
    private static let rimWidth: CGFloat = 12

    private enum Drag {
        /// `offset`: cursor position within the window at drag start.
        case move(offset: CGPoint)
        /// `grabOffset`: gap between the circle's edge and the cursor at drag start.
        case resize(center: CGPoint, grabOffset: CGFloat)
    }

    private let previewLayer = CameraManager.shared.previewLayer
    private var drag: Drag?
    private var showsResizeCursor = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        guard let host = layer else { return }
        host.masksToBounds = true
        host.borderWidth = 3
        host.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
        host.backgroundColor = NSColor.black.cgColor

        previewLayer.masksToBounds = true
        // Mirror like a selfie — matches the compositor's mirrored overlay.
        if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        host.addSublayer(previewLayer)
        updateLayerGeometry()

        // `.activeAlways` because another app is normally active while recording.
        // `.cursorUpdate` isn't delivered with it, so track the mouse instead.
        addTrackingArea(NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        ))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateLayerGeometry()
    }

    override func layout() {
        super.layout()
        updateLayerGeometry()
    }

    /// Fits the preview and both corner radii to the current bounds in one
    /// step, without implicit animations, so a live resize stays round.
    private func updateLayerGeometry() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = bounds.width / 2
        previewLayer.frame = bounds
        previewLayer.cornerRadius = bounds.width / 2
        CATransaction.commit()
    }

    /// Detaches the shared preview layer so it can be re-attached on the next
    /// show without AVFoundation complaining about a layer with two superlayers.
    func detachPreview() {
        previewLayer.removeFromSuperlayer()
        setResizeCursor(nil)
    }

    // MARK: - Rim

    /// The cursor's offset from the bubble's center.
    private func offsetFromCenter(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x - bounds.midX, y: point.y - bounds.midY)
    }

    private func isOnRim(_ offset: CGPoint) -> Bool {
        let radius = bounds.width / 2
        let distance = hypot(offset.x, offset.y)
        // The extra point covers the antialiased edge; past it is the window's
        // transparent corner.
        return distance >= radius - Self.rimWidth && distance <= radius + 1
    }

    /// Shows the resize cursor matching the side of the bubble at `offset`, or
    /// restores the arrow when nil. Only restores a cursor this view changed.
    private func setResizeCursor(_ offset: CGPoint?) {
        if let offset {
            let horizontal = abs(offset.x) >= abs(offset.y)
            (horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
            showsResizeCursor = true
        } else if showsResizeCursor {
            NSCursor.arrow.set()
            showsResizeCursor = false
        }
    }

    private func updateCursor(with event: NSEvent) {
        let offset = offsetFromCenter(event)
        setResizeCursor(isOnRim(offset) ? offset : nil)
    }

    override func mouseEntered(with event: NSEvent) { updateCursor(with: event) }

    override func mouseMoved(with event: NSEvent) { updateCursor(with: event) }

    override func mouseExited(with event: NSEvent) {
        // A resize drag can outrun the edge; keep its cursor until mouse-up.
        if case .resize = drag { return }
        setResizeCursor(nil)
    }

    // MARK: - Dragging

    // Borderless non-activating panels don't drag from the background reliably,
    // so move the host window by hand.
    override func mouseDown(with event: NSEvent) {
        // Both drags remember where the cursor grabbed the bubble, so it tracks
        // the pointer without jumping.
        let offset = offsetFromCenter(event)
        if let window, isOnRim(offset) {
            drag = .resize(
                center: CGPoint(x: window.frame.midX, y: window.frame.midY),
                grabOffset: bounds.width / 2 - hypot(offset.x, offset.y)
            )
            setResizeCursor(offset)
        } else {
            drag = .move(offset: event.locationInWindow)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let drag else { return }
        let mouseOnScreen = NSEvent.mouseLocation
        switch drag {
        case .move(let offset):
            let newOrigin = CGPoint(x: mouseOnScreen.x - offset.x, y: mouseOnScreen.y - offset.y)
            window.setFrameOrigin(newOrigin)
        case .resize(let center, let grabOffset):
            let offset = CGPoint(x: mouseOnScreen.x - center.x, y: mouseOnScreen.y - center.y)
            onResize?(2 * (hypot(offset.x, offset.y) + grabOffset), center)
            setResizeCursor(offset)
        }
    }

    override func mouseUp(with event: NSEvent) {
        // A resize keeps the center fixed and saves its size as it goes.
        if case .move = drag { onMoved?() }
        drag = nil
        updateCursor(with: event)
    }
}
