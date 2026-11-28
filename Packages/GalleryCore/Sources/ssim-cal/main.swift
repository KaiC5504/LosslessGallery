import Foundation
import GalleryCore

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 5, let width = Int(arguments[3]), let height = Int(arguments[4]),
      width > 0, height > 0 else {
    fail("usage: ssim-cal <reference.raw> <distorted.raw> <width> <height>\n"
         + "both files hold raw gray10le frames, e.g. from ffmpeg -pix_fmt gray10le -f rawvideo")
}

let pixelCount = width * height
let frameBytes = pixelCount * MemoryLayout<UInt16>.size

func openFile(_ path: String) -> FileHandle {
    do {
        return try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
    } catch {
        fail("cannot open \(path): \(error.localizedDescription)")
    }
}

/// Nil at a clean end of file. A file that stops mid-frame is a mistake worth stopping for.
func readFrame(_ handle: FileHandle, name: String) -> [UInt16]? {
    var data = Data()
    while data.count < frameBytes {
        let chunk: Data?
        do {
            chunk = try handle.read(upToCount: frameBytes - data.count)
        } catch {
            fail("cannot read \(name): \(error.localizedDescription)")
        }
        guard let chunk, !chunk.isEmpty else { break }
        data.append(chunk)
    }
    if data.isEmpty { return nil }
    guard data.count == frameBytes else {
        fail("\(name) ends in the middle of a frame (frame size is \(frameBytes) bytes)")
    }
    var pixels = [UInt16](repeating: 0, count: pixelCount)
    data.withUnsafeBytes { source in
        pixels.withUnsafeMutableBytes { $0.copyMemory(from: source) }
    }
    return pixels.map { UInt16(littleEndian: $0) }
}

let reference = openFile(arguments[1])
let distorted = openFile(arguments[2])

var frames = 0
var sum = 0.0
var worst = Double.infinity

while let referenceFrame = readFrame(reference, name: "reference") {
    guard let distortedFrame = readFrame(distorted, name: "distorted") else {
        fail("distorted has fewer frames than reference (\(frames) matched)")
    }
    let score = SSIM.mean(reference: referenceFrame, distorted: distortedFrame, width: width, height: height)
    sum += score
    worst = min(worst, score)
    frames += 1
}

if readFrame(distorted, name: "distorted") != nil {
    fail("distorted has more frames than reference (\(frames) matched)")
}
guard frames > 0 else { fail("reference holds no frames") }

print(String(format: "frames=%d mean=%.6f worst=%.6f", frames, sum / Double(frames), worst))
