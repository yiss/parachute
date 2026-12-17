import Accelerate
import Foundation

/// Silero VAD v6 (16 kHz, MIT) ported to Swift + Accelerate, so it runs on the CPU in ~0.05 ms per 32 ms chunk with no
/// ML runtime. Weights come from `tools/export_silero.py`; the forward pass mirrors the official TorchScript model:
/// reflect-pad → STFT (conv1d, 258 filters, hop 128) → magnitude → 4 × (conv1d k3 + ReLU) → LSTMCell(128) →
/// ReLU → conv1d 1×1 → sigmoid. Not thread-safe: use from one queue.
final class SileroVAD {
    static let chunkSize = 512
    static let contextSize = 64

    private let w: [Float]
    // Offsets into `w`, in the order export_silero.py writes them.
    private let oBasis = 0
    private let oE0w = 66_048, oE0b = 115_584
    private let oE1w = 115_712, oE1b = 140_288
    private let oE2w = 140_352, oE2b = 152_640
    private let oE3w = 152_704, oE3b = 177_280
    private let oWih = 177_408, oWhh = 242_944
    private let oDw = 309_504, oDb = 309_632
    private static let floatCount = 309_633
    private let gateBias: [Float]  // bias_ih + bias_hh

    private var h = [Float](repeating: 0, count: 128)
    private var c = [Float](repeating: 0, count: 128)
    private var input = [Float](repeating: 0, count: contextSize + chunkSize + 64)  // context + chunk + reflect pad
    // Scratch buffers.
    private var frames = [Float](repeating: 0, count: 256 * 4)
    private var spec = [Float](repeating: 0, count: 258 * 4)
    private var x0 = [Float](repeating: 0, count: 129 * 4)
    private var cols = [Float](repeating: 0, count: 129 * 3 * 4)
    private var x1 = [Float](repeating: 0, count: 128 * 4)
    private var x2 = [Float](repeating: 0, count: 64 * 2)
    private var x3 = [Float](repeating: 0, count: 64)
    private var x4 = [Float](repeating: 0, count: 128)
    private var gates = [Float](repeating: 0, count: 512)
    private var gatesH = [Float](repeating: 0, count: 512)

    enum LoadError: Error, CustomStringConvertible {
        case missing, malformed
        var description: String { self == .missing ? "silero_vad_16k.bin not found in bundle" : "silero_vad_16k.bin is malformed" }
    }

    init(weightsURL: URL? = nil) throws {
        guard let url = weightsURL ?? Bundle.module.url(forResource: "silero_vad_16k", withExtension: "bin") else {
            throw LoadError.missing
        }
        let data = try Data(contentsOf: url)
        guard data.count == 8 + Self.floatCount * 4, data.prefix(4) == Data("SVAD".utf8) else { throw LoadError.malformed }
        var weights = [Float](repeating: 0, count: Self.floatCount)
        _ = weights.withUnsafeMutableBytes { data.copyBytes(to: $0, from: 8..<data.count) }
        w = weights
        let oBih = 308_480, oBhh = 308_992
        gateBias = (0..<512).map { weights[oBih + $0] + weights[oBhh + $0] }
    }

    func reset() {
        for i in 0..<128 { h[i] = 0; c[i] = 0 }
        for i in 0..<input.count { input[i] = 0 }
    }

    /// Speech probability for the next 512 samples (16 kHz). Keeps LSTM state and the 64-sample context.
    func process(_ chunk: UnsafeBufferPointer<Float>) -> Float {
        precondition(chunk.count == Self.chunkSize)
        let n = Self.contextSize + Self.chunkSize  // 576
        // Shift the last 64 samples of the previous input in as context, then the new chunk, then reflect-pad 64.
        for i in 0..<Self.contextSize { input[i] = input[Self.chunkSize + i] }
        for i in 0..<Self.chunkSize { input[Self.contextSize + i] = chunk[i] }
        for i in 0..<64 { input[n + i] = input[n - 2 - i] }

        w.withUnsafeBufferPointer { W in
            let wp = W.baseAddress!
            // STFT as a matrix product: frames[k][t] = input[t*128 + k], spec = basis(258×256) · frames(256×4).
            for k in 0..<256 { for t in 0..<4 { frames[k * 4 + t] = input[t * 128 + k] } }
            vDSP_mmul(wp + oBasis, 1, frames, 1, &spec, 1, 258, 4, 256)
            for f in 0..<129 {
                for t in 0..<4 {
                    let re = spec[f * 4 + t], im = spec[(129 + f) * 4 + t]
                    x0[f * 4 + t] = (re * re + im * im).squareRoot()
                }
            }
            conv(x0, cin: 129, t: 4, w: wp + oE0w, b: wp + oE0b, cout: 128, stride: 1, out: &x1)  // -> 128×4
            conv(x1, cin: 128, t: 4, w: wp + oE1w, b: wp + oE1b, cout: 64, stride: 2, out: &x2)   // -> 64×2
            conv(x2, cin: 64, t: 2, w: wp + oE2w, b: wp + oE2b, cout: 64, stride: 2, out: &x3)    // -> 64×1
            conv(x3, cin: 64, t: 1, w: wp + oE3w, b: wp + oE3b, cout: 128, stride: 1, out: &x4)   // -> 128×1

            // LSTMCell: gates = W_ih x + W_hh h + b, order (input, forget, cell, output).
            vDSP_mmul(wp + oWih, 1, x4, 1, &gates, 1, 512, 1, 128)
            vDSP_mmul(wp + oWhh, 1, h, 1, &gatesH, 1, 512, 1, 128)
            for j in 0..<128 {
                let ig = sigmoid(gates[j] + gatesH[j] + gateBias[j])
                let fg = sigmoid(gates[128 + j] + gatesH[128 + j] + gateBias[128 + j])
                let gg = tanhf(gates[256 + j] + gatesH[256 + j] + gateBias[256 + j])
                let og = sigmoid(gates[384 + j] + gatesH[384 + j] + gateBias[384 + j])
                c[j] = fg * c[j] + ig * gg
                h[j] = og * tanhf(c[j])
            }
        }
        var logit = w[oDb]
        for j in 0..<128 { logit += w[oDw + j] * max(h[j], 0) }
        return sigmoid(logit)
    }

    /// conv1d, kernel 3, padding 1, then ReLU. `x` is cin×t row-major; `out` is cout×tout.
    private func conv(_ x: [Float], cin: Int, t: Int, w: UnsafePointer<Float>, b: UnsafePointer<Float>,
                      cout: Int, stride: Int, out: inout [Float]) {
        let tout = (t + 2 - 3) / stride + 1
        let k = cin * 3
        for i in 0..<cin {
            for kk in 0..<3 {
                for to in 0..<tout {
                    let src = to * stride + kk - 1
                    cols[(i * 3 + kk) * tout + to] = (src >= 0 && src < t) ? x[i * t + src] : 0
                }
            }
        }
        vDSP_mmul(w, 1, cols, 1, &out, 1, vDSP_Length(cout), vDSP_Length(tout), vDSP_Length(k))
        for o in 0..<cout {
            for to in 0..<tout { out[o * tout + to] = max(out[o * tout + to] + b[o], 0) }
        }
    }

    @inline(__always) private func sigmoid(_ x: Float) -> Float { 1 / (1 + expf(-x)) }
}
