import XCTest
import GalleryCore

final class SSIMTests: XCTestCase {
    private func flat(_ value: UInt16, width: Int = 16, height: Int = 16) -> [UInt16] {
        [UInt16](repeating: value, count: width * height)
    }

    private func gradient(width: Int, height: Int) -> [UInt16] {
        (0..<height).flatMap { y in (0..<width).map { x in UInt16(200 + (x + y) * 5) } }
    }

    private func noisy(_ pixels: [UInt16], amplitude: Int) -> [UInt16] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        return pixels.map { pixel in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let offset = Int((state >> 33) % UInt64(2 * amplitude + 1)) - amplitude
            return UInt16(min(1023, max(0, Int(pixel) + offset)))
        }
    }

    func testIdenticalFlatImagesScoreOne() {
        XCTAssertEqual(SSIM.mean(reference: flat(500), distorted: flat(500), width: 16, height: 16), 1.0, accuracy: 1e-9)
    }

    func testFlatImagesOfDifferentBrightnessScoreOnlyOnLuminance() {
        XCTAssertEqual(SSIM.mean(reference: flat(100), distorted: flat(900), width: 16, height: 16), 0.21961, accuracy: 1e-4)
    }

    func testGradientAgainstItselfScoresOne() {
        let image = gradient(width: 64, height: 64)
        XCTAssertEqual(SSIM.mean(reference: image, distorted: image, width: 64, height: 64), 1.0, accuracy: 1e-9)
    }

    func testNoiseLowersTheScoreButNotToZero() {
        let image = gradient(width: 64, height: 64)
        let score = SSIM.mean(reference: image, distorted: noisy(image, amplitude: 40), width: 64, height: 64)
        XCTAssertLessThan(score, 0.99)
        XCTAssertGreaterThan(score, 0.2)
    }

    func testMoreNoiseScoresLower() {
        let image = gradient(width: 64, height: 64)
        let mild = SSIM.mean(reference: image, distorted: noisy(image, amplitude: 10), width: 64, height: 64)
        let heavy = SSIM.mean(reference: image, distorted: noisy(image, amplitude: 60), width: 64, height: 64)
        XCTAssertGreaterThan(mild, heavy)
    }

    func testScoreIsSymmetric() {
        let image = gradient(width: 32, height: 32)
        let other = noisy(image, amplitude: 30)
        XCTAssertEqual(SSIM.mean(reference: image, distorted: other, width: 32, height: 32),
                       SSIM.mean(reference: other, distorted: image, width: 32, height: 32),
                       accuracy: 1e-12)
    }

    func testMaxValueScalesTheStabilityConstants() {
        let eightBit = SSIM.mean(reference: flat(25), distorted: flat(225), width: 16, height: 16, maxValue: 255)
        XCTAssertEqual(eightBit, 0.21961, accuracy: 1e-4)
    }

    func testEdgeRemaindersAreIgnored() {
        // 20 is two windows plus 4 leftover pixels; the leftover columns and rows must not count.
        let width = 20, height = 20
        let reference = flat(300, width: width, height: height)
        var distorted = reference
        for y in 0..<height {
            for x in 16..<width { distorted[y * width + x] = 900 }
        }
        for y in 16..<height {
            for x in 0..<width { distorted[y * width + x] = 900 }
        }
        XCTAssertEqual(SSIM.mean(reference: reference, distorted: distorted, width: width, height: height), 1.0, accuracy: 1e-9)
    }

    func testBuffersThatDoNotMatchTheDimensionsFailClosed() {
        XCTAssertEqual(SSIM.mean(reference: flat(500), distorted: flat(500, width: 8, height: 8), width: 16, height: 16), 0)
        XCTAssertEqual(SSIM.mean(reference: flat(500, width: 4, height: 4), distorted: flat(500, width: 4, height: 4), width: 4, height: 4), 0)
    }
}
