import CoreMedia
import Foundation
import VideoToolbox

/// Hardware H.264 encoder (VideoToolbox). Emits Annex-B access units; keyframes are prefixed with
/// SPS/PPS so a decoder can join at any keyframe. Not thread-safe: use it from one queue.
final class Encoder {
    let width: Int32
    let height: Int32
    private var session: VTCompressionSession?
    private var forceKey = false
    private let onPacket: (Data, Bool) -> Void

    init?(width: Int32, height: Int32, fps: Int, bitrate: Int, onPacket: @escaping (Data, Bool) -> Void) {
        self.width = width
        self.height = height
        self.onPacket = onPacket
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { return nil }
        session = s
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        // No B-frames: receiver.py decodes with low_delay and shows each frame as it arrives.
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrate))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2))
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    deinit { stop() }

    func requestKeyFrame() { forceKey = true }

    func stop() {
        guard let s = session else { return }
        session = nil
        VTCompressionSessionInvalidate(s)
    }

    func encode(_ sample: CMSampleBuffer) {
        guard let s = session, let image = CMSampleBufferGetImageBuffer(sample) else { return }
        var props: CFDictionary?
        if forceKey {
            forceKey = false
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
        }
        let onPacket = self.onPacket
        VTCompressionSessionEncodeFrame(
            s, imageBuffer: image, presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sample),
            duration: .invalid, frameProperties: props, infoFlagsOut: nil
        ) { status, _, buffer in
            guard status == noErr, let buffer, let packet = Encoder.annexB(buffer) else { return }
            onPacket(packet.0, packet.1)
        }
    }

    /// VideoToolbox emits AVCC ([4-byte length][NAL]...); the receiver wants Annex-B (00 00 00 01 NAL...).
    private static func annexB(_ buffer: CMSampleBuffer) -> (Data, Bool)? {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[String: Any]]
        let key = !((attachments?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool) ?? false)
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data()

        if key, let format = CMSampleBufferGetFormatDescription(buffer) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                let st = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if st == noErr, let ptr {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        }

        let total = CMBlockBufferGetDataLength(block)
        var avcc = [UInt8](repeating: 0, count: total)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: &avcc) == kCMBlockBufferNoErr
        else { return nil }
        var i = 0
        while i + 4 <= total {
            let n = Int(avcc[i]) << 24 | Int(avcc[i + 1]) << 16 | Int(avcc[i + 2]) << 8 | Int(avcc[i + 3])
            i += 4
            guard n > 0, i + n <= total else { break }
            out.append(contentsOf: startCode)
            out.append(contentsOf: avcc[i..<(i + n)])
            i += n
        }
        return out.isEmpty ? nil : (out, key)
    }
}
