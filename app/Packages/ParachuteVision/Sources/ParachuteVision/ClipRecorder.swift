import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ParachuteKit
import UniformTypeIdentifiers
import VideoToolbox

/// Rolling H.264 recording of one display, in RAM: hardware-scaled to `maxSide`, hardware-encoded
/// at `fps` with a keyframe every 2 s, trimmed to the last `seconds` (whole GOPs). `exportClip`
/// muxes the requested tail into a fragmented MP4 without touching the disk.
public final class ClipRecorder: @unchecked Sendable {
    public let width: Int, height: Int
    private let fps: Double
    private let seconds: Double
    private let lock = NSLock()
    private var samples: [(sample: CMSampleBuffer, time: Double, key: Bool)] = []
    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var lastAccepted = -Double.infinity
    /// Time of the last scale + submit on the recorder queue, seconds.
    public private(set) var lastOfferDuration = 0.0
    private let queue = DispatchQueue(label: "app.parachute.vision.ring", qos: .utility)
    private var inFlight = false

    public init?(sourceWidth: Int, sourceHeight: Int, maxSide: Int = 1280, fps: Double = 10, bitrate: Int = 1_000_000, seconds: Double = 30) {
        let s = min(1, Double(maxSide) / Double(max(sourceWidth, sourceHeight)))
        width = Int((Double(sourceWidth) * s / 2).rounded()) * 2
        height = Int((Double(sourceHeight) * s / 2).rounded()) * 2
        self.fps = fps
        self.seconds = seconds
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        var vt: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true] as CFDictionary
        guard pool != nil, transfer != nil,
              VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: spec, imageBufferAttributes: nil, compressedDataAllocator: nil,
                                         outputCallback: nil, refcon: nil, compressionSessionOut: &vt) == noErr, let vt
        else { return nil }
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(vt, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(vt)
        session = vt
    }

    deinit {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
    }

    private struct Frame: @unchecked Sendable { let pb: CVPixelBuffer }

    /// Offer a frame (any rate); keeps about `fps` frames per second. Scaling and encoding run on
    /// the recorder's queue; at most one SCK buffer is held, and only until it has been scaled into
    /// our own pool (a frame is skipped rather than queued if the previous one is still in flight).
    func offer(_ pb: CVPixelBuffer, time: Double) {
        let accept: Bool = lock.withLock {
            guard time - lastAccepted >= 1 / fps - 0.004, !inFlight else { return false }
            lastAccepted = time
            inFlight = true
            return true
        }
        guard accept else { return }
        let frame = Frame(pb: pb)
        queue.async { [self] in
            encode(frame.pb, time: time)
            lock.withLock { inFlight = false }
        }
    }

    private func encode(_ pb: CVPixelBuffer, time: Double) {
        guard let session, let transfer, let pool else { return }
        let t0 = HostClock.now()
        defer { lastOfferDuration = HostClock.now() - t0 }
        var dst: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst)
        guard let dst, VTPixelTransferSessionTransferImage(transfer, from: pb, to: dst) == noErr else { return }
        let pts = CMTime(seconds: time, preferredTimescale: 90_000)
        VTCompressionSessionEncodeFrame(session, imageBuffer: dst, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.store(sample)
        }
    }

    private func store(_ sample: CMSampleBuffer) {
        let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = !((att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)
        let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        lock.lock()
        defer { lock.unlock() }
        samples.append((sample, t, key))
        // Drop whole GOPs that end before the window.
        let cutoff = t - seconds
        if let k = samples.indices.last(where: { $0 > 0 && samples[$0].key && samples[$0].time <= cutoff }) {
            samples.removeFirst(k)
        }
    }

    /// A synthetic clock can advance faster than the scaler. Wait until the offered buffer
    /// has been submitted to VideoToolbox without forcing an encoder flush or a new GOP.
    func waitForSubmission() {
        queue.sync {}
    }

    /// Wait for frames still being scaled or encoded.
    func flush() {
        waitForSubmission()
        if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) }
    }

    /// Bytes of encoded video currently held.
    public var bytes: Int {
        lock.withLock { samples.reduce(0) { $0 + CMSampleBufferGetTotalSampleSize($1.sample) } }
    }

    /// Seconds of video currently held.
    public var duration: Double {
        lock.withLock { (samples.last?.time ?? 0) - (samples.first?.time ?? 0) }
    }

    public enum ExportError: Error { case empty, writer(String) }

    /// The last `lastSeconds` (starting at the preceding keyframe) as a fragmented MP4.
    public func exportClip(lastSeconds: Double) async throws -> Data {
        flush()
        let picked: [CMSampleBuffer] = lock.withLock {
            guard let end = samples.last?.time else { return [] }
            let start = samples.lastIndex { $0.key && $0.time <= end - lastSeconds } ?? samples.firstIndex { $0.key } ?? 0
            return samples[start...].map(\.sample)
        }
        guard let first = picked.first, let fmt = CMSampleBufferGetFormatDescription(first) else { throw ExportError.empty }
        return try await Self.mux(picked, format: fmt)
    }

    private final class Collector: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
        var data = Data()
        func assetWriter(_ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType) {
            data.append(segmentData)
        }
    }

    /// Rebase timestamps so the clip starts at 0 (they are host time).
    private static func rebased(_ s: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(s, at: 0, timingInfoOut: &timing) == noErr else { return nil }
        timing.presentationTimeStamp = timing.presentationTimeStamp - offset
        if timing.decodeTimeStamp.isValid { timing.decodeTimeStamp = timing.decodeTimeStamp - offset }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                              sampleBufferOut: &out)
        return out
    }

    private static func mux(_ original: [CMSampleBuffer], format: CMFormatDescription) async throws -> Data {
        let offset = CMSampleBufferGetPresentationTimeStamp(original[0])
        let samples = original.compactMap { rebased($0, by: offset) }
        let writer = AVAssetWriter(contentType: UTType(AVFileType.mp4.rawValue)!)
        let collector = Collector()
        let start = CMTime.zero
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = .indefinite
        writer.initialSegmentStartTime = start
        writer.delegate = collector
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw ExportError.writer("cannot add input") }
        writer.add(input)
        guard writer.startWriting() else { throw ExportError.writer(writer.error?.localizedDescription ?? "startWriting") }
        writer.startSession(atSourceTime: start)
        for s in samples {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 200_000) }
            if !input.append(s) { throw ExportError.writer(writer.error?.localizedDescription ?? "append") }
        }
        input.markAsFinished()
        writer.flushSegment()
        await writer.finishWriting()
        if writer.status == .failed { throw ExportError.writer(writer.error?.localizedDescription ?? "finish") }
        return collector.data
    }
}
