import AVFoundation
import VideoToolbox

// The capture queue keeps only the newest pending frame while the worker processes one.
// Releasing the processing closure invalidates outstanding results.
@available(macOS 26.0, *)
final class MirrorEnhancement {
    static var isSupported: Bool { VTLowLatencySuperResolutionScalerConfiguration.isSupported }
    private static let worker = DispatchQueue(label: "captureview.super-resolution", qos: .userInitiated)
    private let captureQueue: DispatchQueue
    private let display: (CMSampleBuffer) -> Void
    private let dropped: () -> Void
    private let failed: (Error) -> Void
    private var scaler: MirrorScaler?
    private var busy = false
    private var pending: CMSampleBuffer?

    init(source: CGSize, visible: CGSize, captureQueue: DispatchQueue, ready: @escaping () -> Void,
         display: @escaping (CMSampleBuffer) -> Void, dropped: @escaping () -> Void,
         failed: @escaping (Error) -> Void) {
        self.captureQueue = captureQueue
        self.display = display
        self.dropped = dropped
        self.failed = failed
        Self.worker.async { [weak self] in
            guard self != nil else { return }
            let result = Result { try MirrorScaler(source: source, visible: visible) }
            captureQueue.async { [weak self] in
                guard let self else { return }
                switch result {
                case .success(let scaler):
                    self.scaler = scaler
                    ready()
                case .failure(let error):
                    failed(error)
                }
            }
        }
    }

    // Show raw capture during warm-up. Once ready, consume every supported input here.
    func submit(_ sample: CMSampleBuffer) -> Bool {
        guard let scaler else { return false }
        guard let image = CMSampleBufferGetImageBuffer(sample),
              scaler.accepts(image) else {
            self.scaler = nil
            pending = nil
            return false
        }
        if busy {
            if pending != nil { dropped() }
            pending = sample
        } else {
            process(sample, with: scaler)
        }
        return true
    }

    private func process(_ sample: CMSampleBuffer, with scaler: MirrorScaler) {
        busy = true
        let queue = captureQueue
        Self.worker.async { [weak self] in
            guard self != nil else { return }
            let result = Result { try scaler.process(sample) }
            queue.async { [weak self] in
                guard let self, self.scaler != nil else { return }
                self.busy = false
                switch result {
                case .success(let enhanced):
                    if let enhanced { self.display(enhanced) } else { self.dropped() }
                    if let next = self.pending {
                        self.pending = nil
                        self.process(next, with: scaler)
                    }
                case .failure(let error):
                    self.scaler = nil
                    self.dropped()
                    if self.pending != nil { self.dropped() }
                    self.pending = nil
                    self.failed(error)
                }
            }
        }
    }
}

private struct ScalerError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Each tile has independent buffers and a completion signal. Only its callback
// writes the error, and the worker reads it after waiting on the semaphore.
@available(macOS 26.0, *)
private final class TileInference {
    let input: CVPixelBuffer
    let output: CVPixelBuffer?
    private let done = DispatchSemaphore(value: 0)
    private var failure: Error?

    init(input: CVPixelBuffer, output: CVPixelBuffer?) {
        self.input = input
        self.output = output
    }

    func submit(_ params: VTLowLatencySuperResolutionScalerParameters, to processor: VTFrameProcessor) {
        processor.process(parameters: params) { _, error in
            self.failure = error
            self.done.signal()
        }
    }

    func wait() -> Error? {
        done.wait()
        return failure
    }
}

@available(macOS 26.0, *)
final class MirrorScaler {
    private let processors: [VTFrameProcessor]
    private let transfer: VTPixelTransferSession
    private let converted: CVPixelBuffer
    private let tiles: [TileInference]
    private let direct: Bool
    private let outputPool: CVPixelBufferPool
    private let source: CGSize
    private let originX, originY, segmentWidth, height, tileWidth: Int
    private let context = 32  // source pixels beyond the central seam
    private static let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    static func supportsInput(_ size: CGSize) -> Bool {
        size == CGSize(width: 1280, height: 720) || size == CGSize(width: 1920, height: 1080)
    }

    func accepts(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetWidth(buffer) == Int(source.width) && CVPixelBufferGetHeight(buffer) == Int(source.height)
    }

    init(source: CGSize, visible: CGSize) throws {
        guard Self.supportsInput(source), (128...source.width).contains(visible.width),
              (96...source.height).contains(visible.height) else {
            throw ScalerError("The processing area must fit a 720p or 1080p input.")
        }
        self.source = source
        let width = Int(source.width), sourceHeight = Int(source.height)
        // Align both source and 1.5× output to even NV12 chroma coordinates.
        originX = Int((source.width - visible.width) / 2) / 4 * 4
        originY = Int((source.height - visible.height) / 2) / 4 * 4
        let visibleWidth = width - 2 * originX
        height = sourceHeight - 2 * originY
        func canScale(_ w: Int, _ h: Int) -> Bool {
            VTLowLatencySuperResolutionScalerConfiguration.supportedScaleFactors(
                frameWidth: w, frameHeight: h).contains(1.5)
        }
        let tileCount: Int
        if canScale(visibleWidth, height) {
            tileCount = 1
            segmentWidth = visibleWidth
            tileWidth = visibleWidth
        } else {
            tileCount = 2
            segmentWidth = visibleWidth / 2
            tileWidth = segmentWidth + context
            guard canScale(tileWidth, height) else {
                throw ScalerError("This Mac cannot upscale the selected area at 1.5×.")
            }
        }
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: tileWidth,
                                                                   frameHeight: height, scaleFactor: 1.5)
        func attributes(_ w: Int, _ h: Int) -> [String: Any] {
            [kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
             kCVPixelBufferPixelFormatTypeKey as String: Self.format,
             kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
        }
        func buffer(_ attrs: [String: Any]) throws -> CVPixelBuffer {
            var pool: CVPixelBufferPool?
            var image: CVPixelBuffer?
            guard CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == 0, let pool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &image) == 0, let image,
                  CVPixelBufferGetPixelFormatType(image) == Self.format else {
                throw ScalerError("Could not allocate an NV12 working buffer.")
            }
            return image
        }
        let wholeFrame = tileCount == 1 && originX == 0 && originY == 0
        direct = wholeFrame
        tiles = try (0..<tileCount).map { _ in
            try TileInference(input: buffer(config.sourcePixelBufferAttributes),
                              output: wholeFrame ? nil : buffer(config.destinationPixelBufferAttributes))
        }
        converted = direct ? tiles[0].input : try buffer(attributes(width, sourceHeight))
        let outputAttributes: [String: Any] = direct ? config.destinationPixelBufferAttributes
            : attributes(width * 3 / 2, sourceHeight * 3 / 2)
        var session: VTPixelTransferSession?
        var pool: CVPixelBufferPool?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == 0, let session,
              CVPixelBufferPoolCreate(nil, nil, outputAttributes as CFDictionary, &pool) == 0,
              let pool else { throw ScalerError("Could not prepare video buffers.") }
        transfer = session
        outputPool = pool
        let primary = VTFrameProcessor()
        try primary.startSession(configuration: config)
        var sessions = [primary]
        if tileCount > 1 {
            let secondary = VTFrameProcessor()
            do {
                try secondary.startSession(configuration: config)
                sessions.append(secondary)
            } catch {
                NSLog("Super resolution will share one tile session: %@", error.localizedDescription)
            }
        }
        processors = sessions
    }

    deinit { for processor in processors { processor.endSession() } }

    // Both buffers are video-range NV12. For chroma, each pair of horizontal pixels
    // occupies two interleaved bytes, so the horizontal byte offset stays the same.
    private func copy(_ src: CVPixelBuffer, x: Int, y: Int, width: Int, height: Int,
                      into dst: CVPixelBuffer, atX: Int = 0, atY: Int = 0) throws {
        guard CVPixelBufferLockBaseAddress(src, .readOnly) == 0 else { throw ScalerError("Source lock failed.") }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == 0 else { throw ScalerError("Destination lock failed.") }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        for p in 0..<2 {
            let divisor = p + 1
            let sourceStride = CVPixelBufferGetBytesPerRowOfPlane(src, p)
            let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
            guard let sourceBase = CVPixelBufferGetBaseAddressOfPlane(src, p),
                  let destinationBase = CVPixelBufferGetBaseAddressOfPlane(dst, p) else {
                throw ScalerError("Missing NV12 plane.")
            }
            for row in 0..<(height / divisor) {
                let sourceRow = sourceBase + (y / divisor + row) * sourceStride + x
                let destinationRow = destinationBase + (atY / divisor + row) * destinationStride + atX
                memcpy(destinationRow, sourceRow, width)
            }
        }
    }

    func process(_ sample: CMSampleBuffer) throws -> CMSampleBuffer? {
        guard let src = CMSampleBufferGetImageBuffer(sample),
              accepts(src) else {
            throw ScalerError("The capture dimensions changed during super resolution.")
        }
        let input: CVPixelBuffer
        if CVPixelBufferGetPixelFormatType(src) == Self.format, !direct || CVPixelBufferGetIOSurface(src) != nil {
            input = src
        } else {
            let status = VTPixelTransferSessionTransferImage(transfer, from: src, to: converted)
            guard status == noErr else { throw ScalerError("Pixel format conversion failed (\(status)).") }
            input = converted
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        var output: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey as String: 5] as CFDictionary
        let allocation = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, outputPool, limit, &output)
        if allocation == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard allocation == 0, let output else { throw ScalerError("Could not allocate an output frame.") }
        // Preserve the HDMI canvas used by both the existing crop layout and raw fallback.
        // Seed its borders once per pooled buffer. The center is overwritten every frame.
        let initialized = "CaptureViewMirrorCanvas" as CFString
        if (originX > 0 || originY > 0), CVBufferCopyAttachment(output, initialized, nil) == nil {
            guard CVPixelBufferLockBaseAddress(output, []) == 0 else { throw ScalerError("Canvas lock failed.") }
            for p in 0..<2 {
                memset(CVPixelBufferGetBaseAddressOfPlane(output, p)!, p == 0 ? 16 : 128,
                       CVPixelBufferGetBytesPerRowOfPlane(output, p) * CVPixelBufferGetHeightOfPlane(output, p))
            }
            CVPixelBufferUnlockBaseAddress(output, [])
            CVBufferSetAttachment(output, initialized, kCFBooleanTrue, .shouldNotPropagate)
        }
        // Only propagate color metadata. Source clean aperture and pixel geometry belong to the input.
        for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey,
                    kCVImageBufferCGColorSpaceKey] {
            if let value = CVBufferCopyAttachment(input, key, nil) {
                CVBufferSetAttachment(output, key, value, .shouldPropagate)
                for tile in tiles { CVBufferSetAttachment(tile.input, key, value, .shouldPropagate) }
            } else {
                CVBufferRemoveAttachment(output, key)
                for tile in tiles { CVBufferRemoveAttachment(tile.input, key) }
            }
        }
        // Prepare all parameters before submitting work, so a setup failure leaves
        // no outstanding calls using this scaler's scratch buffers.
        var parameters: [VTLowLatencySuperResolutionScalerParameters] = []
        for (side, tile) in tiles.enumerated() {
            if !direct {
                try copy(input, x: originX + side * (segmentWidth - context), y: originY,
                         width: tileWidth, height: height, into: tile.input)
            }
            guard let sf = VTFrameProcessorFrame(buffer: direct ? input : tile.input, presentationTimeStamp: pts),
                  let df = VTFrameProcessorFrame(buffer: tile.output ?? output, presentationTimeStamp: pts) else {
                throw ScalerError("Apple Super Resolution requires IOSurface-backed frames.")
            }
            parameters.append(VTLowLatencySuperResolutionScalerParameters(sourceFrame: sf, destinationFrame: df))
        }
        // Separate sessions can work on both halves of this frame concurrently.
        for (index, tile) in tiles.enumerated() {
            let processor = index == 0 ? processors[0] : processors.last!
            tile.submit(parameters[index], to: processor)
        }
        var failure: Error?
        for tile in tiles {
            if let error = tile.wait() { failure = error }
        }
        if let failure { throw failure }
        for (side, tile) in tiles.enumerated() {
            if let enlarged = tile.output {
                try copy(enlarged, x: side * context * 3 / 2, y: 0, width: segmentWidth * 3 / 2,
                         height: height * 3 / 2, into: output,
                         atX: (originX + side * segmentWidth) * 3 / 2, atY: originY * 3 / 2)
            }
        }
        var desc: CMVideoFormatDescription?
        var result: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMSampleBufferGetDuration(sample),
                                        presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: output,
                                                          formatDescriptionOut: &desc) == 0, let desc,
              CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: output,
                                                       formatDescription: desc, sampleTiming: &timing,
                                                       sampleBufferOut: &result) == 0, let result else {
            throw ScalerError("Could not prepare the enhanced frame for display.")
        }
        return result
    }
}
