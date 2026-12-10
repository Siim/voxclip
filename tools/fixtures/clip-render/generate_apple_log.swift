import AVFoundation
import VideoToolbox

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
let tagged = !CommandLine.arguments.dropFirst(2).contains("--untagged")
let width = 512, height = 64
let writer = try AVAssetWriter(outputURL: destination, fileType: .mov)
var settings: [String: Any] = [
    AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel,
                                      AVVideoAverageBitRateKey: 8_000_000]
]
if tagged {
    settings[AVVideoColorPropertiesKey] = [AVVideoLogTransferFunctionKey: AVVideoLogTransferFunction_AppleLog,
                                          AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                                          AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
}
let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                 kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                                 kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
writer.add(input)
precondition(writer.startWriting())
writer.startSession(atSourceTime: .zero)
var storage: CVPixelBuffer?
precondition(CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, adaptor.pixelBufferPool!, &storage) == kCVReturnSuccess)
let buffer = storage!
if tagged {
    CVBufferSetAttachment(buffer, kCVImageBufferLogTransferFunctionKey, kCVImageBufferLogTransferFunction_AppleLog, .shouldPropagate)
}
CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
CVPixelBufferLockBaseAddress(buffer, [])
for plane in 0..<2 {
    let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) / 2
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!.assumingMemoryBound(to: UInt16.self)
    for row in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
        for column in 0..<width {
            base[row * stride + column] = UInt16(plane == 0 ? 110 + column * 3 / 4 : 512) << 6
        }
    }
}
CVPixelBufferUnlockBaseAddress(buffer, [])
for index in 0..<12 {
    let deadline = Date().addingTimeInterval(10)
    while !input.isReadyForMoreMediaData {
        precondition(writer.status == .writing && Date() < deadline)
        Thread.sleep(forTimeInterval: 0.001)
    }
    precondition(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(index), timescale: 30)))
}
input.markAsFinished()
let finished = DispatchSemaphore(value: 0)
writer.finishWriting { finished.signal() }
precondition(finished.wait(timeout: .now() + 10) == .success && writer.status == .completed)
let hasLogAtom = try Data(contentsOf: destination).range(of: Data("logscom.apple.rec2020.apple-log".utf8)) != nil
precondition(hasLogAtom == tagged)
