import CoreMedia
import Foundation
import QuartzCore

// All callbacks and the reporting timer run on the video output's serial queue.
struct CaptureMeasurements {
    var frameInterval: Double? {
        didSet { if oldValue != frameInterval { previousPTS = nil } }
    }
    private var previousPTS: Double?
    var aiOutputFrames = 0
    var aiDrops = 0
    private var delivered = 0
    private var latencySum = 0.0
    private var latencyCount = 0
    private(set) var drops = 0
    private(set) var gaps = 0
    private var since: Double

    init(now: Double, frameInterval: Double?) {
        since = now
        self.frameInterval = frameInterval
    }

    mutating func receive(pts: Double, latency: Double) {
        observe(pts)
        delivered += 1
        if latency.isFinite && latency >= 0 {
            latencySum += latency
            latencyCount += 1
        }
    }

    mutating func drop(pts: Double, discontinuity: Bool) {
        if discontinuity {
            // AVFoundation reports an unknown number of lost frames in this case.
            gaps += 1
            previousPTS = nil
        } else {
            observe(pts)
            drops += 1
        }
    }

    private mutating func observe(_ pts: Double) {
        defer { previousPTS = pts.isFinite ? pts : nil }
        guard pts.isFinite, let previousPTS, let frameInterval, frameInterval > 0 else { return }
        // Observe drop callbacks too, so a reported missing frame does not also create a gap.
        if pts - previousPTS > 1.5 * frameInterval { gaps += 1 }
    }

    mutating func report(now: Double) -> String {
        let elapsed = now - since
        let fps = elapsed > 0 ? Double(delivered) / elapsed : 0
        let aiFPS = elapsed > 0 ? Double(aiOutputFrames) / elapsed : 0
        let latency = latencyCount == 0 ? "—" : String(format: "%.1f ms", 1000 * latencySum / Double(latencyCount))
        since = now
        delivered = 0
        aiOutputFrames = 0
        latencySum = 0
        latencyCount = 0
        return String(format: "Capture %.1f fps", fps) + "   To app \(latency)\nCapture drops \(drops)   Gaps \(gaps)"
            + String(format: "\nAI %.1f fps", aiFPS) + "   AI drops \(aiDrops)"
    }
}

final class CaptureMonitor {
    var measurements: CaptureMeasurements
    private let timer: DispatchSourceTimer

    init(queue: DispatchQueue, frameInterval: Double?, publish: @escaping (String) -> Void) {
        measurements = CaptureMeasurements(now: CACurrentMediaTime(), frameInterval: frameInterval)
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            publish(self.measurements.report(now: CACurrentMediaTime()))
        }
        timer.resume()
    }

    deinit { timer.cancel() }
}
