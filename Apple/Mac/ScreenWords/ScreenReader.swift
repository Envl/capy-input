import AppKit
import CoreML
import CoreText
import os
import ScreenCaptureKit
import Vision

enum Recognition {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.capyinput.companion",
        category: "ScreenReader"
    )
    private static let lock = NSLock()
    private static let cpuDevice: MLComputeDevice? = MLComputeDevice.allComputeDevices.first {
        if case .cpu = $0 { return true }
        return false
    }
    private static var prepared = false
    private static var preferCPU = false
    private static var consecutiveDefaultFailures = 0

    private static var isScreenLocked: Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        if (dict["CGSSessionScreenIsLocked"] as? Bool) == true { return true }
        if let onConsole = dict[kCGSessionOnConsoleKey as String] as? Bool, !onConsole { return true }
        return false
    }

    static func prepare() {
        guard !isScreenLocked else { return }
        DispatchQueue.global(qos: .utility).async {
            lock.lock()
            let alreadyPrepared = prepared
            lock.unlock()
            guard !alreadyPrepared, !isScreenLocked else { return }
            // Initialize Vision's models without capturing the user's screen.
            guard let context = CGContext(data: nil, width: 256, height: 96, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 96))
            let font = CTFontCreateWithName("Helvetica" as CFString, 26, nil)
            let text = NSAttributedString(string: "Screen 屏幕 螢幕", attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            context.textPosition = CGPoint(x: 8, y: 38)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            guard let image = context.makeImage() else { return }
            if (try? lines(makeHandler: { VNImageRequestHandler(cgImage: image) })) != nil {
                lock.lock()
                prepared = true
                lock.unlock()
            }
        }
    }

    static func lines(pixelBuffer: CVPixelBuffer) throws -> [String] {
        try lines(makeHandler: { VNImageRequestHandler(cvPixelBuffer: pixelBuffer) })
    }

    private static func lines(makeHandler: () -> VNImageRequestHandler) throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if preferCPU, let cpuDevice {
            return try recognize(using: makeHandler(), computeDevice: cpuDevice)
        }
        do {
            let result = try recognize(using: makeHandler(), computeDevice: nil)
            consecutiveDefaultFailures = 0
            return result
        } catch {
            // Vision's Neural Engine session can wedge with CRImageReaderError after sleep or lock;
            // retry on CPU with a fresh handler so CJK accurate recognition keeps working.
            guard let cpuDevice else { throw error }
            logger.warning("Vision default recognition failed (\(error.localizedDescription, privacy: .public)); retrying on CPU")
            let result = try recognize(using: makeHandler(), computeDevice: cpuDevice)
            consecutiveDefaultFailures += 1
            if consecutiveDefaultFailures >= 3 {
                preferCPU = true
                logger.warning("Switching Vision recognition to CPU after repeated default-device failures")
            }
            return result
        }
    }

    private static func recognize(using handler: VNImageRequestHandler,
                                  computeDevice: MLComputeDevice?) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        // Keep Vision on the supported languages. Automatic detection can take
        // longer than the composition that requested the screen words.
        request.automaticallyDetectsLanguage = false
        if let computeDevice {
            request.setComputeDevice(computeDevice, for: .main)
        }
        try handler.perform([request])
        return (request.results ?? []).compactMap { result in
            guard let match = result.topCandidates(1).first, match.confidence >= 0.45 else { return nil }
            return match.string
        }
    }
}

// Each capture session owns its queue and tokenizer. Drop results from stopped sessions in the UI.
private final class DisplayReader: NSObject, SCStreamOutput, SCStreamDelegate {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.capyinput.companion",
        category: "ScreenReader"
    )
    private let queue = DispatchQueue(label: "RimeScreenWords.recognition", qos: .utility)
    private let index = WordIndex()
    private var lastLines: [String]?
    private var stream: SCStream?
    private var starting = false
    let update: ([Entry]) -> Void
    let failure: (Error) -> Void

    init(update: @escaping ([Entry]) -> Void, failure: @escaping (Error) -> Void) {
        self.update = update
        self.failure = failure
    }

    @MainActor func start(filter: SCContentFilter) async throws {
        let config = SCStreamConfiguration()
        let scale = min(CGFloat(filter.pointPixelScale), 3072 / max(1, filter.contentRect.width))
        config.width = max(1, Int(filter.contentRect.width * scale))
        config.height = max(1, Int(filter.contentRect.height * scale))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        config.queueDepth = 3
        config.showsCursor = false
        config.capturesAudio = false
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        stream = capture
        starting = true
        defer { starting = false }
        try await capture.startCapture()
        // Commit or Escape may arrive before ScreenCaptureKit finishes starting.
        if stream == nil { try? await capture.stopCapture() }
    }

    @MainActor func stop() async {
        let capture = stream
        stream = nil
        if !starting { try? await capture?.stopCapture() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.failure(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let data = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = data.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return }
        if status == .idle { return }
        do {
            let lines: [String]
            if status == .complete || status == .started {
                guard let buffer = sample.imageBuffer,
                      CVPixelBufferGetWidth(buffer) > 0,
                      CVPixelBufferGetHeight(buffer) > 0
                else { return }
                lines = try Recognition.lines(pixelBuffer: buffer)
            } else {
                lines = []
            }
            guard lines != lastLines else { return }
            lastLines = lines
            let entries = index.entries(lines: lines)
            DispatchQueue.main.async { self.update(entries) }
        } catch {
            // Drop failed OCR frames instead of tearing down capture or disabling the user's setting.
            Self.logger.error("Screen text recognition failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// Keep each display's most recent result until that display changes or leaves.
@MainActor
final class ScreenReader {
    private struct Capture {
        let id: UUID
        let reader: DisplayReader
        let size: CGSize
        let scale: Float
    }

    private let update: ([Entry]) -> Void
    private let status: (Int, Error?) -> Void
    private var captures: [CGDirectDisplayID: Capture] = [:]
    private var words: [CGDirectDisplayID: [Entry]] = [:]
    private var errors: [CGDirectDisplayID: Error] = [:]
    private var refreshing = false
    private var needsRefresh = false
    private var stopped = false

    init(update: @escaping ([Entry]) -> Void, status: @escaping (Int, Error?) -> Void) {
        self.update = update
        self.status = status
    }

    // Coalesce notifications received while ScreenCaptureKit is enumerating or starting.
    func refresh(retryFailed: Bool = true) {
        guard !stopped else { return }
        if retryFailed { errors.removeAll() }
        needsRefresh = true
        guard !refreshing else { return }
        refreshing = true
        Task {
            while needsRefresh && !stopped {
                needsRefresh = false
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    if stopped || needsRefresh { continue }
                    await reconcile(content)
                    if !stopped && !needsRefresh { status(captures.count, errors.values.first) }
                } catch {
                    if !stopped && !needsRefresh { status(captures.count, error) }
                }
            }
            refreshing = false
        }
    }

    private func reconcile(_ content: SCShareableContent) async {
        let displays = content.displays.filter { CGDisplayMirrorsDisplay($0.displayID) == kCGNullDirectDisplay }
        let connected = Set(displays.map(\.displayID))
        errors = errors.filter { connected.contains($0.key) }
        for id in Set(captures.keys).subtracting(connected) { remove(id) }
        let excluded = content.applications.filter {
            $0.bundleIdentifier == SquirrelMaintenance.bundleID || $0.bundleIdentifier == Bundle.main.bundleIdentifier
        }
        for display in displays {
            guard !stopped && !needsRefresh else { return }
            let id = display.displayID
            let filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            if let existing = captures[id] {
                if existing.size == filter.contentRect.size && existing.scale == filter.pointPixelScale { continue }
                remove(id)
            }
            guard errors[id] == nil else { continue }
            let token = UUID()
            let reader = DisplayReader(update: { [weak self] entries in
                guard let self, self.captures[id]?.id == token else { return }
                self.words[id] = entries
                self.publish()
            }, failure: { [weak self] error in
                guard let self, self.captures[id]?.id == token else { return }
                self.errors[id] = error
                self.remove(id)
                self.refresh(retryFailed: false)
            })
            captures[id] = Capture(id: token, reader: reader, size: filter.contentRect.size, scale: filter.pointPixelScale)
            do { try await reader.start(filter: filter) }
            catch {
                if captures[id]?.id == token {
                    errors[id] = error
                    remove(id)
                }
            }
        }
    }

    private func publish() { update(words.values.flatMap { $0 }) }

    private func remove(_ id: CGDirectDisplayID) {
        guard let capture = captures.removeValue(forKey: id) else { return }
        if words.removeValue(forKey: id) != nil && !stopped { publish() }
        Task { await capture.reader.stop() }
    }

    func stop() {
        stopped = true
        for id in Array(captures.keys) { remove(id) }
    }
}
