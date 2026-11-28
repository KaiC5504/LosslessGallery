import Foundation
import GalleryCore

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let usage = """
usage: ssim-cal <reference.raw> <distorted.raw> <width> <height>
       ssim-cal --chroma <reference.raw> <distorted.raw> <width> <height>
the first form reads raw gray10le frames and prints the luma SSIM mean and worst frame;
the second reads raw yuv420p10le frames and prints the CbCr difference mean and worst frame
"""

var arguments = Array(CommandLine.arguments.dropFirst())
let chromaMode = arguments.first == "--chroma"
if chromaMode { arguments.removeFirst() }
guard arguments.count == 4, let width = Int(arguments[2]), let height = Int(arguments[3]),
      width > 0, height > 0, !chromaMode || (width % 2 == 0 && height % 2 == 0) else {
    fail(usage)
}

let lumaCount = width * height
let chromaCount = lumaCount / 2
let pixelCount = chromaMode ? lumaCount + chromaCount : lumaCount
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

/// yuv420p10le keeps Cb and Cr in separate planes after luma; the phone sees them interleaved.
func interleavedChroma(_ frame: [UInt16]) -> [UInt16] {
    let planeSize = chromaCount / 2
    var interleaved = [UInt16](repeating: 0, count: chromaCount)
    for index in 0..<planeSize {
        interleaved[2 * index] = frame[lumaCount + index]
        interleaved[2 * index + 1] = frame[lumaCount + planeSize + index]
    }
    return interleaved
}

func score(_ referenceFrame: [UInt16], _ distortedFrame: [UInt16]) -> Double {
    if chromaMode {
        return ChromaDifference.mean(reference: interleavedChroma(referenceFrame),
                                     distorted: interleavedChroma(distortedFrame))
    }
    return SSIM.mean(reference: referenceFrame, distorted: distortedFrame, width: width, height: height)
}

let reference = openFile(arguments[0])
let distorted = openFile(arguments[1])

var frames = 0
var sum = 0.0
var worst = chromaMode ? -Double.infinity : Double.infinity

while let referenceFrame = readFrame(reference, name: "reference") {
    guard let distortedFrame = readFrame(distorted, name: "distorted") else {
        fail("distorted has fewer frames than reference (\(frames) matched)")
    }
    let value = score(referenceFrame, distortedFrame)
    sum += value
    worst = chromaMode ? max(worst, value) : min(worst, value)
    frames += 1
}

if readFrame(distorted, name: "distorted") != nil {
    fail("distorted has more frames than reference (\(frames) matched)")
}
guard frames > 0 else { fail("reference holds no frames") }

print(String(format: "frames=%d mean=%.6f worst=%.6f", frames, sum / Double(frames), worst))
