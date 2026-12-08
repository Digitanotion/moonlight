import AVFoundation
let t = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1])).tracks(withMediaType: .video)[0]
let fd = t.formatDescriptions[0] as! CMFormatDescription
let ext = CMFormatDescriptionGetExtensions(fd) as? [String: Any] ?? [:]
print(CMFormatDescriptionGetMediaSubType(fd) == kCMVideoCodecType_HEVC ? "hevc" : "other", "bits:", ext["BitsPerComponent"] ?? "?", "depth:", ext["Depth"] ?? "?", "rate:", t.estimatedDataRate)
