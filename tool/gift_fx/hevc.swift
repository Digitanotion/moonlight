// hevc <in.mp4> <out.mp4> <bitrate>: re-encode video as HEVC, copy audio as AAC.
import AVFoundation
import VideoToolbox
let a = CommandLine.arguments
let src = AVURLAsset(url: URL(fileURLWithPath: a[1]))
let out = URL(fileURLWithPath: a[2]); try? FileManager.default.removeItem(at: out)
let factor = Double(a[3])!
let vt = src.tracks(withMediaType: .video)[0]
let size = vt.naturalSize; let br = Int(Double(vt.estimatedDataRate) * factor)
let reader = try! AVAssetReader(asset: src)
let vo = AVAssetReaderTrackOutput(track: vt, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
reader.add(vo)
var ao: AVAssetReaderTrackOutput? = nil
if let at = src.tracks(withMediaType: .audio).first {
  ao = AVAssetReaderTrackOutput(track: at, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM]); reader.add(ao!)
}
let w = try! AVAssetWriter(outputURL: out, fileType: .mp4)
let vi = AVAssetWriterInput(mediaType: .video, outputSettings: [
  AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
  AVVideoCompressionPropertiesKey: [AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel, AVVideoAverageBitRateKey: br, AVVideoExpectedSourceFrameRateKey: 24]])
vi.expectsMediaDataInRealTime = false; w.add(vi)
var ai: AVAssetWriterInput? = nil
if ao != nil { ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: 44100, AVEncoderBitRateKey: 96000]); w.add(ai!) }
reader.startReading(); w.startWriting(); w.startSession(atSourceTime: .zero)
let g = DispatchGroup()
func pump(_ i: AVAssetWriterInput, _ o: AVAssetReaderTrackOutput, _ q: String) {
  g.enter()
  i.requestMediaDataWhenReady(on: DispatchQueue(label: q)) {
    while i.isReadyForMoreMediaData {
      if let s = o.copyNextSampleBuffer() { i.append(s) } else { i.markAsFinished(); g.leave(); return }
    }
  }
}
pump(vi, vo, "v"); if let ai, let ao { pump(ai, ao, "a") }
g.wait(); let d = DispatchSemaphore(value: 0); w.finishWriting { d.signal() }; d.wait()
if w.status != .completed { print("failed", w.error ?? ""); exit(1) }
