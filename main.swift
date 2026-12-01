import AppKit
import AVFoundation
import CoreMedia

// MARK: - Logging

/// Diagnostics go to ~/Library/Logs/CaptureView.log. An app launched from a
/// bundle has nowhere to print stderr, and we still need to see what the stream
/// is doing.
let logURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/CaptureView.log")

/// The log restarts on every launch. Diagnostics are about the current session,
/// and the startup lines used to drown in the once-a-second measurements.
func startFreshLog() {
    try? "".data(using: .utf8)?.write(to: logURL)
}

func logLine(_ message: String) {
    NSLog("%@", message)
    let stamp = ISO8601DateFormatter().string(from: Date())
    guard let data = "\(stamp) \(message)\n".data(using: .utf8) else { return }
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: logURL)
    }
}

func fourCCString(_ code: FourCharCode) -> String {
    let bytes = [UInt8((code >> 24) & 255), UInt8((code >> 16) & 255),
                 UInt8((code >> 8) & 255), UInt8(code & 255)]
    return String(bytes: bytes, encoding: .ascii) ?? "????"
}

// MARK: - Resolution

/// Resolution is chosen with a session preset, but a preset alone is not enough.
///
/// The card remembers its format and frame duration BETWEEN launches: that state
/// lives in the system capture layer, not in the app. A preset only lowers the
/// minimum frame duration and leaves the maximum alone. If the maximum is still
/// 1/30, the stream stays at 30 fps whatever preset you ask for. And if the card
/// was left in a non-16:9 format (it has 2048x1080), the system repacks it into
/// a 16:9 buffer and the picture comes out squashed.
///
/// So both are pinned explicitly once the session is running - see `tuneDevice()`.
/// Setting `activeFormat` drops the card to 20 fps not out of some curse, but
/// because it resets the frame duration to the factory 1/20. Change the format,
/// and set the frame rate right after it.
struct PresetOption {
    let preset: AVCaptureSession.Preset
    let title: String
    /// The size the preset asks for. nil for "auto", where the system decides.
    let dimensions: CMVideoDimensions?
}

let presetOptions: [PresetOption] = [
    PresetOption(preset: .hd1920x1080, title: "1920 × 1080",
                 dimensions: CMVideoDimensions(width: 1920, height: 1080)),
    PresetOption(preset: .hd1280x720,  title: "1280 × 720",
                 dimensions: CMVideoDimensions(width: 1280, height: 720)),
    PresetOption(preset: .vga640x480,  title: "640 × 480",
                 dimensions: CMVideoDimensions(width: 640, height: 480)),
    PresetOption(preset: .high,        title: "Maximum (auto)", dimensions: nil),
]

func formatDimensions(_ format: AVCaptureDevice.Format) -> CMVideoDimensions {
    CMVideoFormatDescriptionGetDimensions(format.formatDescription)
}

func isWidescreen(_ dims: CMVideoDimensions) -> Bool {
    abs(Double(dims.width) / Double(dims.height) - 16.0 / 9.0) < 0.01
}

// MARK: - Volume slider

/// Vertical scale: a track, a fill up to the current level, and a round knob.
private final class VolumeBar: NSView {
    var value: Float = 1 { didSet { needsDisplay = true } }

    private let inset: CGFloat = 8

    /// Converts a point into a 0...1 value, allowing for the knob's margins.
    func value(at point: NSPoint) -> Float {
        let usable = max(bounds.height - inset * 2, 1)
        return Float(min(max((point.y - inset) / usable, 0), 1))
    }

    override func draw(_ dirtyRect: NSRect) {
        let usable = bounds.height - inset * 2
        let knobY = inset + usable * CGFloat(value)
        let trackRect = NSRect(x: bounds.midX - 3, y: inset, width: 6, height: usable)

        NSColor(white: 1, alpha: 0.22).setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: 3, yRadius: 3).fill()

        let fillRect = NSRect(x: trackRect.minX, y: inset, width: 6, height: knobY - inset)
        NSColor(white: 1, alpha: 0.92).setFill()
        NSBezierPath(roundedRect: fillRect, xRadius: 3, yRadius: 3).fill()

        let knob = NSRect(x: bounds.midX - 7, y: knobY - 7, width: 14, height: 14)
        NSGraphicsContext.saveGraphicsState()
        NSShadow.knobShadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}

private extension NSShadow {
    static var knobShadow: NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0, alpha: 0.45)
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        return shadow
    }
}

/// Volume panel in the top-right corner: shows and hides itself.
final class VolumeHUD: NSView {
    static let size = NSSize(width: 46, height: 200)

    var onChange: ((Float) -> Void)?
    var value: Float = 1 {
        didSet {
            bar.value = value
            percent.stringValue = "\(Int((value * 100).rounded()))"
            icon.image = Self.icon(for: value)
        }
    }

    private let blur = NSVisualEffectView()
    private let bar = VolumeBar()
    private let percent = NSTextField(labelWithString: "100")
    private let icon = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        blur.material = .hudWindow
        blur.blendingMode = .withinWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 15
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 1
        blur.layer?.borderColor = NSColor(white: 1, alpha: 0.12).cgColor
        blur.frame = bounds
        blur.autoresizingMask = [.width, .height]
        addSubview(blur)

        percent.font = .systemFont(ofSize: 11, weight: .medium)
        percent.textColor = NSColor(white: 1, alpha: 0.85)
        percent.alignment = .center
        percent.frame = NSRect(x: 0, y: bounds.height - 26, width: bounds.width, height: 15)
        percent.autoresizingMask = [.width, .minYMargin]
        addSubview(percent)

        bar.frame = NSRect(x: 0, y: 42, width: bounds.width, height: bounds.height - 42 - 32)
        bar.autoresizingMask = [.width, .height]
        addSubview(bar)

        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = NSColor(white: 1, alpha: 0.85)
        icon.frame = NSRect(x: (bounds.width - 20) / 2, y: 13, width: 20, height: 20)
        icon.autoresizingMask = [.maxYMargin]
        addSubview(icon)

        value = 1
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func icon(for value: Float) -> NSImage? {
        let name: String
        switch value {
        case ..<0.01: name = "speaker.slash.fill"
        case ..<0.34: name = "speaker.fill"
        case ..<0.67: name = "speaker.wave.1.fill"
        default:      name = "speaker.wave.2.fill"
        }
        return NSImage(systemSymbolName: name, accessibilityDescription: "volume")
    }

    // MARK: Mouse handling

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { apply(event) }
    override func mouseDragged(with event: NSEvent) { apply(event) }

    override func scrollWheel(with event: NSEvent) {
        let step = Float(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.004 : 0.03)
        onChange?(min(max(value + step, 0), 1))
    }

    private func apply(_ event: NSEvent) {
        onChange?(bar.value(at: bar.convert(event.locationInWindow, from: nil)))
    }
}

// MARK: - Preview view

final class PreviewView: NSView {
    /// Normal path: the session decides when to show a frame.
    let previewLayer = AVCaptureVideoPreviewLayer()
    /// Direct path: we enqueue frames ourselves, flagged "display immediately".
    let displayLayer = AVSampleBufferDisplayLayer()

    private let videoViewport = CALayer()
    var sourceSize: CGSize? { didSet { needsLayout = true } }
    var cropEnabled = false { didSet { needsLayout = true } }

    var lowLatency = true {
        didSet {
            previewLayer.isHidden = lowLatency
            displayLayer.isHidden = !lowLatency
        }
    }

    /// Any mouse movement over the picture, and the cursor leaving it.
    var onMouseActivity: (() -> Void)?
    var onMouseExited: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        previewLayer.videoGravity = .resizeAspect
        previewLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        videoViewport.masksToBounds = true
        layer?.addSublayer(videoViewport)
        videoViewport.addSublayer(previewLayer)
        videoViewport.addSublayer(displayLayer)
        previewLayer.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutVideoLayers()
        CATransaction.commit()
    }

    /// The layers were added by hand, so their scale has to be updated by hand too.
    /// Without this, a window moved from a Retina display to a regular one (or back)
    /// keeps drawing at the old scale and the picture turns soft or aliased.
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        layer?.contentsScale = scale
        previewLayer.contentsScale = scale
        displayLayer.contentsScale = scale
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .mouseMoved,
                                                 .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { onMouseActivity?() }
    override func mouseMoved(with event: NSEvent) { onMouseActivity?() }
    override func mouseExited(with event: NSEvent) { onMouseExited?() }
}

// MARK: - Controller

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate,
                        AVCaptureVideoDataOutputSampleBufferDelegate {

    private var window: NSWindow!
    private var preview: PreviewView!

    private let videoSession = AVCaptureSession()
    private var videoInput: AVCaptureDeviceInput?
    private var videoDevice: AVCaptureDevice?

    // Frame counter: makes it obvious whether the rate is holding.
    private var frameOutput: AVCaptureVideoDataOutput?
    private let frameQueue = DispatchQueue(label: "captureview.frames")
    // Main thread owns the menu state. Only frameQueue reads or replaces the processing closure.
    private var enhancementID: UUID?
    private var enhancementReady = false
    private var enhanceFrame: ((CMSampleBuffer) -> Bool)?
    private var captureMonitor: CaptureMonitor?  // frameQueue only
    private let monitorLabel = NSTextField(wrappingLabelWithString: "")
    private var monitorGeneration: UInt = 0
    private var monitorEnabled: Bool { defaults.bool(forKey: "captureMonitor") }
    private var frameCount = 0
    private var lastTick = CFAbsoluteTimeGetCurrent()
    private var lastLoggedFPS = -100.0
    private var lastPixelFormat: FourCharCode?
    private var usesNativeVideoOutput = false
    private var lastDims: CMVideoDimensions?
    private var baseTitle = ""

    private let hud = VolumeHUD(frame: NSRect(origin: .zero, size: VolumeHUD.size))
    private var hudTimer: Timer?
    private var effectsWarning = ""
    private var arrivalSum = 0.0
    private var arrivalCount = 0
    private var lastLoggedArrival = -100.0
    private var tuneWork: DispatchWorkItem?
    private var lowLatency: Bool {
        get { defaults.object(forKey: "lowLatency") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "lowLatency") }
    }

    // Audio runs in a SEPARATE session. Put it in the same session as video and
    // AVFoundation starts synchronising the two, and the video frame rate collapses.
    private var audioSession: AVCaptureSession?
    private var audioPreview: AVCaptureAudioPreviewOutput?
    private var audioDevice: AVCaptureDevice?

    private let defaults = UserDefaults.standard
    private var audioEnabled: Bool {
        get { defaults.object(forKey: "audioEnabled") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "audioEnabled") }
    }
    private var volume: Float {
        get { defaults.object(forKey: "volume") as? Float ?? 1.0 }
        set { defaults.set(newValue, forKey: "volume") }
    }

    // MARK: Startup

    func applicationDidFinishLaunching(_ notification: Notification) {
        startFreshLog()
        logLine("CaptureView started, macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        buildWindow()
        buildMenu()

        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async {
                guard granted else {
                    self.showError("No camera access",
                                   "Grant access in System Settings > Privacy & Security > Camera.")
                    return
                }
                logLine("reactions allowed by system: \(AVCaptureDevice.reactionEffectsEnabled), gestures: \(AVCaptureDevice.reactionEffectGesturesEnabled)")
                self.startVideo()
                if self.audioEnabled { self.requestAudio() }
            }
        }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(deviceConnected),
                           name: AVCaptureDevice.wasConnectedNotification, object: nil)
        center.addObserver(self, selector: #selector(deviceDisconnected),
                           name: AVCaptureDevice.wasDisconnectedNotification, object: nil)

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// The starting size is derived from the screen's working area, not hardcoded.
    /// 960x540 looks fine on a 14-inch Mac, but fills most of a 13-inch Air and
    /// looks like a postage stamp on an external 27-inch display.
    private func initialContentSize() -> NSSize {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(visible.width * 0.6, visible.height * 0.6 * 16 / 9, 1280)
        let clamped = max(480, width.rounded())
        return NSSize(width: clamped, height: (clamped * 9 / 16).rounded())
    }

    private func buildWindow() {
        let size = initialContentSize()
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = "CaptureView"
        window.delegate = self
        window.backgroundColor = .black
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        preview = PreviewView(frame: NSRect(origin: .zero, size: size))
        preview.autoresizingMask = [.width, .height]
        preview.lowLatency = lowLatency
        if !lowLatency { preview.previewLayer.session = videoSession }
        preview.onMouseActivity = { [weak self] in self?.showVolumeHUD() }
        preview.onMouseExited = { [weak self] in self?.hideVolumeHUD() }
        window.contentView = preview
        window.acceptsMouseMovedEvents = true

        hud.frame = NSRect(x: size.width - VolumeHUD.size.width - 16,
                           y: size.height - VolumeHUD.size.height - 16,
                           width: VolumeHUD.size.width, height: VolumeHUD.size.height)
        hud.autoresizingMask = [.minXMargin, .minYMargin]   // sticks to the top-right corner
        hud.alphaValue = 0
        hud.value = volume
        hud.onChange = { [weak self] newValue in
            guard let self else { return }
            self.volume = newValue
            self.audioPreview?.volume = newValue
            self.hud.value = newValue
            self.showVolumeHUD()
            self.rebuildAudioMenu()
        }
        preview.addSubview(hud)
        configureMonitorLabel()
        window.center()
        window.setFrameAutosaveName("CaptureViewWindow")
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: Video

    private func findVideoDevice() -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera],
            mediaType: .video, position: .unspecified)
        let devices = discovery.devices
        if let saved = defaults.string(forKey: "videoDeviceID"),
           let match = devices.first(where: { $0.uniqueID == saved }) {
            return match
        }
        // Default to an external capture input rather than the built-in camera.
        return devices.first { $0.localizedName.contains("USB") }
            ?? devices.first { !$0.localizedName.lowercased().contains("macbook") }
            ?? devices.first
    }

    private func startVideo() {
        stopEnhancement()
        guard let device = findVideoDevice() else {
            window.title = "CaptureView - no capture card found"
            logLine("no capture card found")
            return
        }
        videoDevice = device
        // An automatic pick is NOT remembered: otherwise unplugging the card once
        // would leave the app stuck on whatever fallback camera it happened to find.
        // Only an explicit choice from the menu is stored.
        disableCenterStage(for: device)
        logEffectState(for: device)

        videoSession.beginConfiguration()
        if let existing = videoInput { videoSession.removeInput(existing) }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard videoSession.canAddInput(input) else {
                videoSession.commitConfiguration()
                showError("Could not open the capture card", device.localizedName)
                return
            }
            videoSession.addInput(input)
            videoInput = input
        } catch {
            videoSession.commitConfiguration()
            showError("Could not open the capture card", error.localizedDescription)
            return
        }
        if frameOutput == nil {
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = nil          // AVFoundation’s default uncompressed output
            output.setSampleBufferDelegate(self, queue: frameQueue)
            if videoSession.canAddOutput(output) {
                videoSession.addOutput(output)
                frameOutput = output
            }
        }
        videoSession.commitConfiguration()

        let savedPreset = defaults.string(forKey: "preset").map { AVCaptureSession.Preset(rawValue: $0) }
        applyPreset(savedPreset ?? .hd1920x1080)

        if videoSession.isRunning {
            tuneDevice()
        } else {
            DispatchQueue.global(qos: .userInitiated).async {
                self.videoSession.startRunning()
                DispatchQueue.main.async { self.tuneDevice() }
            }
        }
    }

    // MARK: Device format and frame rate

    /// Brings the card to the wanted format and its highest frame rate.
    ///
    /// Call this ONLY with the session running, and strictly outside
    /// beginConfiguration/commitConfiguration: commit rolls back both activeFormat
    /// and the frame duration. The half second gives the session time to apply the
    /// preset - right after startRunning it still holds the previous format.
    private func tuneDevice() {
        // Cancel any pending call: switching resolution quickly would otherwise
        // stack them up and have them race each other tuning the card.
        tuneWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let device = self.videoDevice, self.videoSession.isRunning else { return }
            let target = self.formatToFix(for: device) ?? device.activeFormat
            let chosen = self.preferredPixelFormat(for: device).flatMap {
                self.nativeFormats(for: device, matching: target)[$0]
            }
            let wanted = chosen ?? target
            if wanted !== device.activeFormat { self.setActiveFormat(wanted, on: device) }
            // An empty dictionary requests the device's native buffers. nil selects
            // AVFoundation's default uncompressed format, which may have a different FourCC.
            let native = chosen != nil && device.activeFormat === wanted
            if native != self.usesNativeVideoOutput, let output = self.frameOutput {
                output.videoSettings = native ? [:] : nil
                self.usesNativeVideoOutput = native
            }
            self.pinFrameRate(on: device)
            self.rebuildVideoMenu()
            let interval = self.fixedFrameInterval(device)
            self.frameQueue.async { self.captureMonitor?.measurements.frameInterval = interval }
        }
        tuneWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    /// The format to move the card to, or nil if it is already there.
    /// A wrong aspect ratio is the only cause of the "squashed" picture: the system
    /// repacks the foreign raster into the preset's size and the frame gets squeezed.
    private func formatToFix(for device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let current = formatDimensions(device.activeFormat)
        let wanted = presetOptions.first { $0.preset == videoSession.sessionPreset }?.dimensions

        if let wanted {
            guard current.width != wanted.width || current.height != wanted.height else { return nil }
            return device.formats.first {
                let dims = formatDimensions($0)
                return dims.width == wanted.width && dims.height == wanted.height
            }
        }

        // "Auto": the system picks the size, we only insist it is 16:9.
        guard !isWidescreen(current) else { return nil }
        return device.formats
            .filter { isWidescreen(formatDimensions($0))
                      && $0.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.9 } }
            .max { formatDimensions($0).width < formatDimensions($1).width }
    }

    private func setActiveFormat(_ format: AVCaptureDevice.Format, on device: AVCaptureDevice) {
        let dims = formatDimensions(format)
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
            logLine("card format switched to \(dims.width)x\(dims.height)")
        } catch {
            logLine("could not switch format: \(error.localizedDescription)")
        }
    }

    /// Pins both frame-duration bounds to the fastest the format supports.
    private func pinFrameRate(on device: AVCaptureDevice) {
        guard let fastest = device.activeFormat.videoSupportedFrameRateRanges
                .max(by: { $0.maxFrameRate < $1.maxFrameRate }) else { return }
        // Take the duration from the range itself, never compute it: this card
        // measures 60 fps as 1000000/60000240 and rejects a clean CMTime(1, 60)
        // with an exception, which terminates the app.
        let duration = fastest.minFrameDuration
        guard device.activeVideoMinFrameDuration != duration
                || device.activeVideoMaxFrameDuration != duration else { return }
        do {
            try device.lockForConfiguration()
            // Lower bound first, upper bound second: the reverse order is refused
            // while min is still greater than the new max.
            device.activeVideoMinFrameDuration = duration
            device.activeVideoMaxFrameDuration = duration
            device.unlockForConfiguration()
            let minFPS = 1.0 / CMTimeGetSeconds(device.activeVideoMaxFrameDuration)
            let maxFPS = 1.0 / CMTimeGetSeconds(device.activeVideoMinFrameDuration)
            logLine(String(format: "frame rate pinned to %.0f fps (bounds %.1f...%.1f)",
                           fastest.maxFrameRate, minFPS, maxFPS))
        } catch {
            logLine("could not set frame rate: \(error.localizedDescription)")
        }
    }

    private func applyPreset(_ preset: AVCaptureSession.Preset) {
        guard let device = videoDevice else { return }
        videoSession.beginConfiguration()
        if videoSession.canSetSessionPreset(preset) {
            videoSession.sessionPreset = preset
        } else {
            videoSession.sessionPreset = .high
        }
        videoSession.commitConfiguration()
        defaults.set(videoSession.sessionPreset.rawValue, forKey: "preset")
        resetCaptureMonitor(awaitingTuning: true)
        // Do NOT read the real resolution here: the preset is applied asynchronously
        // and activeFormat still holds the previous value at this point.
        // The true dimensions arrive with the first frame, see captureOutput.
        logLine("requested preset \(videoSession.sessionPreset.rawValue)")
        // A preset resets the card's format and rate, so tune them again.
        if videoSession.isRunning { tuneDevice() }
        rebuildVideoMenu()
    }

    private func displayImmediately(_ sampleBuffer: CMSampleBuffer) {
        // Flag the frame "display immediately": without it the layer queues
        // frames by timestamp and holds the picture back for smoothness.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer,
                                                                    createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let item = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0),
                                     to: CFMutableDictionary.self)
            CFDictionarySetValue(item,
                                 Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = preview.displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            renderer.flush()
            logLine("direct output failed, stream restarted: "
                    + (renderer.error?.localizedDescription ?? "no description"))
        }
        renderer.enqueue(sampleBuffer)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let captured = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        // Output timestamps use the capture session's synchronization clock.
        let arrival = videoSession.synchronizationClock.map { (CMClockGetTime($0) - captured).seconds } ?? .nan
        captureMonitor?.measurements.receive(pts: captured.seconds, latency: arrival)
        if let description = CMSampleBufferGetFormatDescription(sampleBuffer) {
            let dims = CMVideoFormatDescriptionGetDimensions(description)
            let sizeChanged = dims.width != lastDims?.width || dims.height != lastDims?.height
            let code = CMFormatDescriptionGetMediaSubType(description)
            if sizeChanged || code != lastPixelFormat {
                lastPixelFormat = code
                logLine("frame \(dims.width)x\(dims.height) \(fourCCString(code))")
            }
            if sizeChanged {
                lastDims = dims
                let name = videoDevice?.localizedName ?? "CaptureView"
                DispatchQueue.main.async {
                    // The pixel format stays in the log: the FourCC means nothing
                    // to a user, and the title bar is not the place for it.
                    self.baseTitle = "\(name) — \(dims.width)×\(dims.height)"
                    self.preview.sourceSize = CGSize(width: Int(dims.width), height: Int(dims.height))
                    self.updateWindowAspectRatio()
                    if self.enhancementID != nil {
                        if self.canEnhanceInput { self.startEnhancement() } else { self.stopEnhancement() }
                    }
                    self.rebuildVideoMenu()
                }
            }
        }
        if lowLatency, enhanceFrame?(sampleBuffer) != true { displayImmediately(sampleBuffer) }

        // Time from the capture timestamp to the frame reaching us: the share
        // belonging to the card, USB and the system, which no app can shorten.
        if arrival.isFinite, arrival > 0, arrival < 1 {
            arrivalSum += arrival
            arrivalCount += 1
        }

        frameCount += 1
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastTick
        guard elapsed >= 1.0 else { return }
        checkSystemEffects()
        if arrivalCount > 0 {
            let ms = arrivalSum / Double(arrivalCount) * 1000
            if abs(ms - lastLoggedArrival) > 5 {
                lastLoggedArrival = ms
                logLine(String(format: "to the app: %.1f ms (average over %d frames)", ms, arrivalCount))
            }
            arrivalSum = 0
            arrivalCount = 0
        }
        let fps = Double(frameCount) / elapsed
        frameCount = 0
        lastTick = now
        // Log only noticeable changes, or the file grows by a line every second.
        if abs(fps - lastLoggedFPS) > 2 {
            lastLoggedFPS = fps
            logLine(String(format: "stream: %.1f fps", fps))
        }
        DispatchQueue.main.async {
            guard self.videoDevice != nil else { return }
            self.window.title = self.baseTitle + self.effectsWarning
        }
    }

    /// The only effect the system lets an app take away from the user.
    /// It reframes and zooms the picture, and processing every frame costs frame
    /// rate - for a capture card it is pure harm.
    private func disableCenterStage(for device: AVCaptureDevice) {
        guard device.formats.contains(where: { $0.isCenterStageSupported }) else {
            logLine("center stage: not supported by this card, nothing to do")
            return
        }
        AVCaptureDevice.centerStageControlMode = .app
        AVCaptureDevice.isCenterStageEnabled = false
        logLine("center stage forced off")
    }

    /// A full snapshot of effect state, so the log shows who is spoiling the picture.
    private func logEffectState(for device: AVCaptureDevice) {
        let format = device.activeFormat
        logLine("effects enabled by system: center=\(AVCaptureDevice.isCenterStageEnabled) "
                + "portrait=\(AVCaptureDevice.isPortraitEffectEnabled) "
                + "light=\(AVCaptureDevice.isStudioLightEnabled) "
                + "background=\(AVCaptureDevice.isBackgroundReplacementEnabled)")
        logLine("active right now: center=\(device.isCenterStageActive) "
                + "portrait=\(device.isPortraitEffectActive) "
                + "light=\(device.isStudioLightActive) "
                + "background=\(device.isBackgroundReplacementActive)")
        logLine("format allows effects: center=\(format.isCenterStageSupported) "
                + "portrait=\(format.isPortraitEffectSupported) "
                + "light=\(format.isStudioLightSupported)")
    }

    /// Portrait, Studio Light and Background cannot be switched off by an app -
    /// they belong to the user in Control Center. But if one is enabled the picture
    /// changes, and saying so in the title beats leaving the user to guess.
    private func checkSystemEffects() {
        guard let device = videoDevice else { return }
        var active: [String] = []
        if device.isCenterStageActive { active.append("Center Stage") }
        if device.isPortraitEffectActive { active.append("Portrait") }
        if device.isStudioLightActive { active.append("Studio Light") }
        if device.isBackgroundReplacementActive { active.append("Background") }
        let warning = active.isEmpty ? "" : "  \u{26A0}\u{FE0E} on: \(active.joined(separator: ", "))"
        guard warning != effectsWarning else { return }
        effectsWarning = warning
        if !active.isEmpty { logLine("system effect: \(active.joined(separator: ", "))") }
    }

    // MARK: Audio

    private func requestAudio() {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async {
                if granted {
                    self.startAudio()
                } else {
                    self.audioEnabled = false
                    self.rebuildAudioMenu()
                    self.showError("No audio input access",
                                   "Grant access in System Settings > Privacy & Security > Microphone. "
                                   + "The player only uses the capture card's input; it never touches the built-in microphone.")
                }
            }
        }
    }

    private func findAudioDevice() -> AVCaptureDevice? {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
        let devices = discovery.devices
        if let saved = defaults.string(forKey: "audioDeviceID"),
           let match = devices.first(where: { $0.uniqueID == saved }) {
            return match
        }
        // The card's audio is a separate USB device sitting next to the video one.
        return devices.first { $0.localizedName.contains("USB") && $0.localizedName.contains("Audio") }
            ?? devices.first { $0.localizedName.contains("USB") }
    }

    private func startAudio() {
        stopAudio()
        guard let device = findAudioDevice() else {
            showError("Card audio input not found", "Check that the card is connected.")
            return
        }
        audioDevice = device
        defaults.set(device.uniqueID, forKey: "audioDeviceID")

        let session = AVCaptureSession()
        session.beginConfiguration()
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                showError("Could not open the audio input", device.localizedName)
                return
            }
            session.addInput(input)
        } catch {
            session.commitConfiguration()
            showError("Could not open the audio input", error.localizedDescription)
            return
        }
        let output = AVCaptureAudioPreviewOutput()
        output.volume = volume
        output.outputDeviceUniqueID = nil   // system output device
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            return
        }
        session.addOutput(output)
        session.commitConfiguration()

        audioSession = session
        audioPreview = output
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        logLine("audio: \(device.localizedName)")
        rebuildAudioMenu()
    }

    private func stopAudio() {
        audioSession?.stopRunning()
        audioSession = nil
        audioPreview = nil
    }

    // MARK: Card reconnection

    @objc private func deviceConnected(_ notification: Notification) {
        guard let device = notification.object as? AVCaptureDevice else { return }
        if device.hasMediaType(.video), videoDevice == nil {
            startVideo()
        }
        if device.hasMediaType(.audio), audioEnabled, audioSession == nil {
            startAudio()
        }
    }

    @objc private func deviceDisconnected(_ notification: Notification) {
        guard let device = notification.object as? AVCaptureDevice else { return }
        if device.uniqueID == videoDevice?.uniqueID {
            stopEnhancement()
            if let input = videoInput { videoSession.removeInput(input) }
            videoInput = nil
            videoDevice = nil
            resetCaptureMonitor()
            rebuildVideoMenu()
            baseTitle = "CaptureView - card disconnected"
            window.title = baseTitle
        }
        if device.uniqueID == audioDevice?.uniqueID {
            stopAudio()
            audioDevice = nil
        }
    }

    // MARK: Menus

    private var videoMenu: NSMenu!
    private var audioMenu: NSMenu!

    private func buildMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About CaptureView", action: #selector(about), keyEquivalent: "")
            .target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let videoItem = NSMenuItem()
        videoMenu = NSMenu(title: "Video")
        videoItem.submenu = videoMenu
        main.addItem(videoItem)

        let audioItem = NSMenuItem()
        audioMenu = NSMenu(title: "Audio")
        audioItem.submenu = audioMenu
        main.addItem(audioItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Enter Full Screen", action: #selector(toggleFullScreen), keyEquivalent: "f")
            .target = self
        windowMenu.addItem(withTitle: "Actual Size (1:1)", action: #selector(actualSize), keyEquivalent: "0")
            .target = self
        windowMenu.addItem(withTitle: "Keep on Top", action: #selector(toggleOnTop), keyEquivalent: "t")
            .target = self
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        NSApp.mainMenu = main
        rebuildVideoMenu()
        rebuildAudioMenu()
    }

    private func rebuildVideoMenu() {
        guard videoMenu != nil else { return }
        videoMenu.removeAllItems()

        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .builtInWideAngleCamera],
            mediaType: .video, position: .unspecified).devices
        videoMenu.addItem(header("Source"))
        for device in devices {
            let item = NSMenuItem(title: device.localizedName,
                                  action: #selector(selectVideoDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uniqueID
            item.state = device.uniqueID == videoDevice?.uniqueID ? .on : .off
            videoMenu.addItem(item)
        }

        videoMenu.addItem(.separator())
        let latency = NSMenuItem(title: "Low latency (direct output)",
                                 action: #selector(toggleLowLatency), keyEquivalent: "l")
        latency.target = self
        latency.state = lowLatency ? .on : .off
        videoMenu.addItem(latency)
        addCropMenuItem()
        addEnhancementMenuItem()
        addMonitorMenuItem()
        if let device = videoDevice { addPixelFormatMenu(for: device) }

        videoMenu.addItem(.separator())
        videoMenu.addItem(header("Resolution"))
        for option in presetOptions where videoSession.canSetSessionPreset(option.preset) {
            let item = NSMenuItem(title: option.title,
                                  action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option.preset.rawValue
            item.state = option.preset == videoSession.sessionPreset ? .on : .off
            videoMenu.addItem(item)
        }
    }

    private func rebuildAudioMenu() {
        guard audioMenu != nil else { return }
        audioMenu.removeAllItems()

        let toggle = NSMenuItem(title: "Card audio", action: #selector(toggleAudio), keyEquivalent: "m")
        toggle.target = self
        toggle.state = (audioEnabled && audioSession != nil) ? .on : .off
        audioMenu.addItem(toggle)

        let louder = NSMenuItem(title: "Louder", action: #selector(volumeUp), keyEquivalent: "+")
        louder.target = self
        audioMenu.addItem(louder)
        let quieter = NSMenuItem(title: "Quieter", action: #selector(volumeDown), keyEquivalent: "-")
        quieter.target = self
        audioMenu.addItem(quieter)
        audioMenu.addItem(header("Volume: \(Int(volume * 100))%"))

        audioMenu.addItem(.separator())
        audioMenu.addItem(header("Input"))
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        for device in devices {
            let item = NSMenuItem(title: device.localizedName,
                                  action: #selector(selectAudioDevice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = device.uniqueID
            item.state = device.uniqueID == audioDevice?.uniqueID ? .on : .off
            audioMenu.addItem(item)
        }
    }

    private func header(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    // MARK: Actions

    @objc private func selectVideoDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        defaults.set(id, forKey: "videoDeviceID")
        startVideo()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        applyPreset(AVCaptureSession.Preset(rawValue: raw))
    }

    @objc private func selectAudioDevice(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        defaults.set(id, forKey: "audioDeviceID")
        audioEnabled = true
        startAudio()
    }

    @objc private func toggleAudio() {
        if audioSession != nil {
            audioEnabled = false
            stopAudio()
            rebuildAudioMenu()
        } else {
            audioEnabled = true
            requestAudio()
        }
    }

    @objc private func toggleLowLatency() {
        stopEnhancement()
        lowLatency.toggle()
        preview.lowLatency = lowLatency
        // Keep the normal-path layer attached only while it is actually visible,
        // otherwise the session drives a second rendering route for nothing.
        preview.previewLayer.session = lowLatency ? nil : videoSession
        if lowLatency { preview.displayLayer.sampleBufferRenderer.flush() }
        logLine("output mode: \(lowLatency ? "direct" : "normal")")
        rebuildVideoMenu()
    }

    @objc private func volumeUp() { setVolume(volume + 0.1) }
    @objc private func volumeDown() { setVolume(volume - 0.1) }

    private func setVolume(_ newValue: Float) {
        volume = min(max(newValue, 0), 1)
        audioPreview?.volume = volume
        hud.value = volume
        showVolumeHUD()
        rebuildAudioMenu()
    }

    // MARK: Showing the volume panel

    /// Shows the panel and restarts the three-second timer before hiding it.
    private func showVolumeHUD() {
        hudTimer?.invalidate()
        if hud.alphaValue < 1 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                hud.animator().alphaValue = 1
            }
        }
        hudTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { [weak self] _ in
            self?.hideVolumeHUD()
        }
    }

    private func hideVolumeHUD() {
        hudTimer?.invalidate()
        hudTimer = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            hud.animator().alphaValue = 0
        }
    }

    @objc private func toggleFullScreen() { window.toggleFullScreen(nil) }

    @objc private func toggleOnTop() {
        window.level = (window.level == .floating) ? .normal : .floating
    }

    /// Sizes the window so one source pixel lands on exactly one screen pixel.
    @objc private func actualSize() {
        guard let visibleSize = preview.visibleSourceSize else { return }
        let scale = window.screen?.backingScaleFactor ?? 2.0
        var size = NSSize(width: visibleSize.width / scale, height: visibleSize.height / scale)
        // On a scale-1 display a 1920x1080 frame takes 1920x1080 points and does
        // not fit the working area, so the window would run off the edges. Scale it.
        if let visible = window.screen?.visibleFrame {
            let fit = min(visible.width / size.width, visible.height / size.height, 1)
            size = NSSize(width: (size.width * fit).rounded(),
                          height: (size.height * fit).rounded())
        }
        window.setContentSize(size)
        window.center()
    }

    @objc private func about() {
        let alert = NSAlert()
        alert.messageText = "CaptureView"
        alert.informativeText = "Capture card viewer.\n"
            + "Video and audio run in separate sessions; the microphone is never used."
        alert.runModal()
    }

    private func showError(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}

// MARK: - 11-inch iPad Pro mirror crop

extension PreviewView {
    // Measured on the mirrored HDMI signal: the tablet image occupies the
    // central 90% of the frame height, with the same margin above and below.
    var visibleSourceSize: CGSize? {
        guard let source = sourceSize else { return nil }
        let aspect: CGFloat = 2388.0 / 1668
        guard cropEnabled, source.width > source.height * aspect else { return source }
        let height = source.height * 0.90
        return CGSize(width: height * aspect, height: height)
    }

    private var fullScreenVideoArea: CGRect? {
        guard let window, window.styleMask.contains(.fullScreen), let screen = window.screen else {
            return nil
        }
        let frame = screen.frame
        let insets = screen.safeAreaInsets
        let safeFrame = CGRect(x: frame.minX + insets.left, y: frame.minY + insets.bottom,
                               width: frame.width - insets.left - insets.right,
                               height: frame.height - insets.top - insets.bottom)
        // Intersect in view coordinates because AppKit may already have reserved the camera strip.
        return safeAreaRect.intersection(convert(window.convertFromScreen(safeFrame), from: nil))
    }

    private func layoutVideoLayers() {
        let fullScreenArea = fullScreenVideoArea
        let area = fullScreenArea ?? bounds
        guard !area.isEmpty else {
            videoViewport.frame = .zero
            return
        }
        var viewport = area
        var video = CGRect(origin: .zero, size: area.size)
        if let source = sourceSize, let visible = visibleSourceSize, visible != source,
           visible.height > 0 {
            let heightScale = area.height / visible.height
            let scale = fullScreenArea != nil ? min(heightScale, area.width / visible.width) : heightScale
            let width = min(area.width, visible.width * scale)
            let height = visible.height * scale
            viewport = CGRect(x: area.midX - width / 2, y: area.midY - height / 2,
                              width: width, height: height)
            let videoSize = CGSize(width: source.width * scale, height: source.height * scale)
            video = CGRect(x: (width - videoSize.width) / 2,
                           y: (height - videoSize.height) / 2,
                           width: videoSize.width, height: videoSize.height)
        }
        videoViewport.frame = viewport
        previewLayer.frame = video
        displayLayer.frame = video
    }
}

extension Controller {
    func windowDidEnterFullScreen(_ notification: Notification) { preview.needsLayout = true }
    func windowDidExitFullScreen(_ notification: Notification) { preview.needsLayout = true }
    func windowDidChangeScreen(_ notification: Notification) { preview?.needsLayout = true }
    func applicationDidChangeScreenParameters(_ notification: Notification) { preview?.needsLayout = true }

    private func addCropMenuItem() {
        let crop = videoMenu.addItem(withTitle: "Crop", action: #selector(toggleCrop(_:)), keyEquivalent: "")
        crop.target = self
        crop.state = preview.cropEnabled ? .on : .off
        crop.toolTip = "Crop the HDMI padding around an 11-inch iPad Pro mirror."
    }

    private func updateWindowAspectRatio() {
        if let size = preview.visibleSourceSize { window.contentAspectRatio = size }
    }

    @objc private func toggleCrop(_ sender: NSMenuItem) {
        preview.cropEnabled.toggle()
        updateWindowAspectRatio()
        if enhancementID != nil { startEnhancement() }
        rebuildVideoMenu()
    }
}

// MARK: - Native capture pixel formats

private func pixelFormatName(_ code: FourCharCode) -> String? {
    switch code {
    case kCVPixelFormatType_422YpCbCr8_yuvs: return "YUY2 · 4:2:2 (yuvs)"
    case kCVPixelFormatType_422YpCbCr8: return "UYVY · 4:2:2 (2vuy)"
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return "NV12 · 4:2:0 (420v)"
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return "NV12 · 4:2:0 (420f)"
    default: return nil
    }
}

extension Controller {
    private func nativeFormats(for device: AVCaptureDevice, matching target: AVCaptureDevice.Format)
        -> [FourCharCode: AVCaptureDevice.Format] {
        let dims = formatDimensions(target)
        var choices: [FourCharCode: AVCaptureDevice.Format] = [:]
        for format in device.formats {
            let size = formatDimensions(format)
            let code = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            guard size.width == dims.width, size.height == dims.height, pixelFormatName(code) != nil else { continue }
            if let existing = choices[code] {
                let fps = format.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                let previous = existing.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
                if previous > fps || (previous == fps && format !== device.activeFormat) { continue }
            }
            choices[code] = format
        }
        return choices
    }

    private func preferredPixelFormat(for device: AVCaptureDevice) -> FourCharCode? {
        (defaults.object(forKey: "pixelFormat.\(device.uniqueID)") as? NSNumber)?.uint32Value
    }

    private func addPixelFormatMenu(for device: AVCaptureDevice) {
        let target = formatToFix(for: device) ?? device.activeFormat
        let formats = nativeFormats(for: device, matching: target)
        guard !formats.isEmpty else { return }
        let item = videoMenu.addItem(withTitle: "Pixel Format", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title)
        item.submenu = menu
        let preferred = preferredPixelFormat(for: device)
        let selected = preferred.flatMap { formats[$0] == nil ? nil : $0 }
        let automatic = menu.addItem(withTitle: "Automatic", action: #selector(selectPixelFormat(_:)), keyEquivalent: "")
        automatic.target = self
        automatic.state = selected == nil ? .on : .off
        for code in formats.keys.sorted(by: { fourCCString($0) > fourCCString($1) }) {
            guard let name = pixelFormatName(code) else { continue }
            let option = menu.addItem(withTitle: name, action: #selector(selectPixelFormat(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = NSNumber(value: code)
            option.state = selected == code ? .on : .off
        }
    }

    @objc private func selectPixelFormat(_ sender: NSMenuItem) {
        guard let device = videoDevice else { return }
        defaults.set(sender.representedObject as? NSNumber, forKey: "pixelFormat.\(device.uniqueID)")
        resetCaptureMonitor(awaitingTuning: true)
        tuneDevice()
        rebuildVideoMenu()
    }
}

// MARK: - Capture monitor

extension Controller {
    private func configureMonitorLabel() {
        monitorLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        monitorLabel.textColor = .white
        monitorLabel.maximumNumberOfLines = 3
        monitorLabel.wantsLayer = true
        monitorLabel.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.75).cgColor
        monitorLabel.layer?.cornerRadius = 4
        monitorLabel.translatesAutoresizingMaskIntoConstraints = false
        preview.addSubview(monitorLabel)
        NSLayoutConstraint.activate([
            monitorLabel.leadingAnchor.constraint(equalTo: preview.safeAreaLayoutGuide.leadingAnchor, constant: 10),
            monitorLabel.bottomAnchor.constraint(equalTo: preview.safeAreaLayoutGuide.bottomAnchor, constant: -10)
        ])
        resetCaptureMonitor()
    }

    private func addMonitorMenuItem() {
        let item = videoMenu.addItem(withTitle: "Capture Monitor", action: #selector(toggleCaptureMonitor), keyEquivalent: "")
        item.target = self
        item.state = monitorEnabled ? .on : .off
    }

    @objc private func toggleCaptureMonitor(_ sender: NSMenuItem) {
        defaults.set(!monitorEnabled, forKey: "captureMonitor")
        sender.state = monitorEnabled ? .on : .off
        resetCaptureMonitor()
    }

    private func fixedFrameInterval(_ device: AVCaptureDevice?) -> Double? {
        guard let device else { return nil }
        let min = device.activeVideoMinFrameDuration
        let max = device.activeVideoMaxFrameDuration
        guard min == max, min.seconds.isFinite, min.seconds > 0 else { return nil }
        return min.seconds
    }

    private func resetCaptureMonitor(awaitingTuning: Bool = false) {
        monitorGeneration &+= 1
        let generation = monitorGeneration
        let enabled = monitorEnabled
        let connected = videoDevice != nil
        let interval = awaitingTuning ? nil : fixedFrameInterval(videoDevice)
        monitorLabel.isHidden = !enabled
        if enabled { monitorLabel.stringValue = connected ? "Measuring capture…" : "Waiting for capture…" }
        frameQueue.async { [weak self] in
            guard let self else { return }
            self.captureMonitor = nil
            guard enabled && connected else { return }
            self.captureMonitor = CaptureMonitor(queue: self.frameQueue, frameInterval: interval) { [weak self] text in
                DispatchQueue.main.async {
                    guard let self, self.monitorGeneration == generation else { return }
                    self.monitorLabel.stringValue = text
                }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let captureMonitor else { return }
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason,
                                     attachmentModeOut: nil) as? String
        captureMonitor.measurements.drop(pts: CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds,
                                         discontinuity: reason == kCMSampleBufferDroppedFrameReason_Discontinuity as String)
    }
}

// MARK: - Optional Apple super resolution

extension Controller {
    private var canEnhanceInput: Bool {
        guard #available(macOS 26.0, *), let size = preview.sourceSize else { return false }
        return videoDevice != nil && lowLatency && MirrorScaler.supportsInput(size)
    }

    private func addEnhancementMenuItem() {
        var title = "Apple AI Super Resolution (1.5×)"
        var available = false
        if #available(macOS 26.0, *), MirrorEnhancement.isSupported {
            if !canEnhanceInput {
                title += " — requires 720p or 1080p and Low latency"
            } else {
                available = true
                if enhancementID != nil, !enhancementReady { title += " — warming up…" }
            }
        } else {
            title += " — unavailable on this Mac"
        }
        let item = videoMenu.addItem(withTitle: title,
                                     action: available ? #selector(toggleEnhancement) : nil, keyEquivalent: "")
        item.target = self
        item.state = enhancementID == nil ? .off : .on
    }

    private func stopEnhancement() {
        guard enhancementID != nil else { return }
        enhancementID = nil
        enhancementReady = false
        frameQueue.async { self.enhanceFrame = nil }
    }

    @objc private func toggleEnhancement() {
        if enhancementID != nil {
            stopEnhancement()
        } else {
            startEnhancement()
        }
        rebuildVideoMenu()
    }

    private func startEnhancement() {
        guard #available(macOS 26.0, *), canEnhanceInput, let source = preview.sourceSize,
              let visible = preview.visibleSourceSize else { return }
        enhancementReady = false
        let id = UUID()
        enhancementID = id
        let enhancement = MirrorEnhancement(source: source, visible: visible, captureQueue: frameQueue, ready: {
            DispatchQueue.main.async {
                guard self.enhancementID == id else { return }
                self.enhancementReady = true
                self.rebuildVideoMenu()
            }
        }, display: { [weak self] enhanced in
            guard let self else { return }
            self.displayImmediately(enhanced)
            self.captureMonitor?.measurements.aiOutputFrames += 1
        }, dropped: { [weak self] in
            self?.captureMonitor?.measurements.aiDrops += 1
        }, failed: { error in
            DispatchQueue.main.async {
                guard self.enhancementID == id else { return }
                self.stopEnhancement()
                self.rebuildVideoMenu()
                logLine("AI super resolution: \(error.localizedDescription)")
                self.showError("AI Super Resolution unavailable", error.localizedDescription)
            }
        })
        frameQueue.async { self.enhanceFrame = enhancement.submit }
    }
}

// MARK: - main

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let controller = Controller()
app.delegate = controller
app.run()
