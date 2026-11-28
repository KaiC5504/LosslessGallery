import Foundation

public enum SSIM {
    /// Mean structural similarity of two luma planes over their non-overlapping 8x8 windows.
    /// Edge rows and columns that do not fill a window are skipped. Buffers that do not match
    /// `width` x `height`, or planes smaller than one window, score 0 so a verdict built on
    /// them fails.
    public static func mean(reference: [UInt16], distorted: [UInt16], width: Int, height: Int,
                            maxValue: Double = 1023) -> Double {
        let side = 8
        let columns = width / side
        let rows = height / side
        guard width > 0, height > 0, columns > 0, rows > 0,
              reference.count == width * height, distorted.count == width * height else { return 0 }

        let c1 = (0.01 * maxValue) * (0.01 * maxValue)
        let c2 = (0.03 * maxValue) * (0.03 * maxValue)
        let count = side * side
        let countSquared = Double(count * count)
        let meanDivisor = Double(count)

        var total = 0.0
        reference.withUnsafeBufferPointer { ref in
            distorted.withUnsafeBufferPointer { dis in
                for row in 0..<rows {
                    for column in 0..<columns {
                        var sumX = 0, sumY = 0, sumXX = 0, sumYY = 0, sumXY = 0
                        for line in 0..<side {
                            let start = (row * side + line) * width + column * side
                            for offset in 0..<side {
                                let x = Int(ref[start + offset])
                                let y = Int(dis[start + offset])
                                sumX += x
                                sumY += y
                                sumXX += x * x
                                sumYY += y * y
                                sumXY += x * y
                            }
                        }
                        // Integer sums keep a flat window's variance at exactly zero.
                        let meanX = Double(sumX) / meanDivisor
                        let meanY = Double(sumY) / meanDivisor
                        let varianceX = Double(count * sumXX - sumX * sumX) / countSquared
                        let varianceY = Double(count * sumYY - sumY * sumY) / countSquared
                        let covariance = Double(count * sumXY - sumX * sumY) / countSquared

                        let luminance = (2 * meanX * meanY + c1) / (meanX * meanX + meanY * meanY + c1)
                        let structure = (2 * covariance + c2) / (varianceX + varianceY + c2)
                        total += luminance * structure
                    }
                }
            }
        }
        return total / Double(rows * columns)
    }
}
