import AppKit
import AVFoundation
import ScreenCaptureKit

/// Records a whole display to a movie file at its native pixel size, with the cursor, for making product films.
/// Frames are written as the window server produces them, so the file has a variable frame rate; resample it to a
/// constant one (ffmpeg `-fps_mode cfr -r 60`) before editing. Run through `Splits --record`, so the permission used
/// is Splits's own.
final class ScreenRecorder: NSObject, SCStreamOutput {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var started = false
    private(set) var frames = 0

    init(url: URL, width: Int, height: Int) throws {
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 60_000_000],
        ])
        input.expectsMediaDataInRealTime = true
        super.init()
        writer.add(input)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid, CMSampleBufferGetImageBuffer(buffer) != nil else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let status = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: status) != .complete { return }
        if !started {
            guard writer.startWriting() else { return }
            writer.startSession(atSourceTime: CMSampleBufferGetPresentationTimeStamp(buffer))
            started = true
        }
        if input.isReadyForMoreMediaData, input.append(buffer) { frames += 1 }
    }

    func finish() async {
        guard started else { return }
        input.markAsFinished()
        await writer.finishWriting()
    }

    /// Records `display` (matched by name) for `seconds`, saving to `path`. Returns a one-line report.
    static func record(displayNamed name: String, seconds: Double, to path: String, fps: Int) async -> String {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let screen = NSScreen.screens.first(where: { $0.localizedName.contains(name) }),
                  let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id })
            else { return "no display matches \(name)" }
            let scale = Int(screen.backingScaleFactor)
            let width = display.width * scale, height = display.height * scale
            let recorder = try ScreenRecorder(url: URL(fileURLWithPath: path), width: width, height: height)

            let configuration = SCStreamConfiguration()
            configuration.width = width
            configuration.height = height
            configuration.pixelFormat = kCVPixelFormatType_32BGRA
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            configuration.queueDepth = 6
            configuration.showsCursor = true
            let stream = SCStream(filter: SCContentFilter(display: display, excludingWindows: []), configuration: configuration, delegate: nil)
            try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: DispatchQueue(label: "us.taur.splits.record"))
            try await stream.startCapture()
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            try await stream.stopCapture()
            await recorder.finish()
            return "recorded \(recorder.frames) frames, \(width)x\(height), to \(path)"
        } catch { return "error: \(error)" }
    }
}
