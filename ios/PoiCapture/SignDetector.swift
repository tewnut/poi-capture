import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import Shared
#if canImport(onnxruntime_objc)
import onnxruntime_objc
#else
import OnnxRuntimeBindings
#endif

/**
 * The traffic-sign detector on the iPhone: the same model and steps as the Android app's SignDetector
 * (ml/signs/README.md): signs_nano_640.onnx (YOLOX-Nano, 52 VNTS classes) run by ONNX Runtime on the CPU. The image is
 * resized to fit 640×640, placed top-left, padded with 114, given as BGR planes of 0..255; the model's rows are decoded
 * by the shared SignBoxes (only the rows above the objectness threshold are handed over: the result is the same).
 * Boxes are fractions of the upright image. One detection at a time (a lock).
 */
final class SignDetector {
    static let modelName = "signs_nano_640 (YOLOX-Nano, VNTS)"
    private static let size = 640
    private static let keep: Float = 0.3            // SignBoxes.KEEP
    private static let iou: Float = 0.45

    let classes: [SignClass]
    private let env: ORTEnv
    private let session: ORTSession
    private let input: String
    private let output: String
    private let lock = NSLock()

    private init(env: ORTEnv, session: ORTSession, input: String, output: String, classes: [SignClass]) {
        self.env = env
        self.session = session
        self.input = input
        self.output = output
        self.classes = classes
    }

    /** The bundled model (the Android app's assets/signs, copied into the app); nil when it cannot be loaded. */
    static func open() -> SignDetector? {
        guard let model = Bundle.main.path(forResource: "signs_nano_640", ofType: "onnx", inDirectory: "signs"),
              let tsvURL = Bundle.main.url(forResource: "classes", withExtension: "tsv", subdirectory: "signs"),
              let tsv = try? String(contentsOf: tsvURL, encoding: .utf8) else { return nil }
        do {
            let env = try ORTEnv(loggingLevel: ORTLoggingLevel.warning)
            let options = try ORTSessionOptions()
            try options.setIntraOpNumThreads(2)
            let session = try ORTSession(env: env, modelPath: model, sessionOptions: options)
            guard let input = try session.inputNames().first, let output = try session.outputNames().first else { return nil }
            return SignDetector(env: env, session: session, input: input, output: output, classes: SignBoxes.shared.classes(tsv: tsv))
        } catch {
            return nil
        }
    }

    /** A saved photo (JPEG): read upright at about 1280 px, then [detect]. */
    func detect(jpeg: Data) -> [SignBox]? {
        guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 1280]
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return detect(img)
    }

    /** Boxes (fractions of [image], which is upright), best first; nil when the model could not run. */
    func detect(_ image: CGImage) -> [SignBox]? {
        lock.lock()
        defer { lock.unlock() }
        let n = Self.size
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(Float(n) / Float(w), Float(n) / Float(h))
        let sw = Int((Float(w) * scale).rounded()), sh = Int((Float(h) * scale).rounded())
        // 640×640 RGBX, grey 114 everywhere, the image drawn at the top left (CG's origin is the bottom left)
        var rgba = [UInt8](repeating: 114, count: n * n * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: n - sh, width: sw, height: sh))
            return true
        }
        guard drawn else { return nil }
        // BGR planes, 0..255
        let plane = n * n
        var planes = [Float](repeating: 0, count: 3 * plane)
        for i in 0..<plane {
            planes[i] = Float(rgba[i * 4 + 2])
            planes[plane + i] = Float(rgba[i * 4 + 1])
            planes[2 * plane + i] = Float(rgba[i * 4])
        }
        do {
            let data = NSMutableData(bytes: planes, length: planes.count * MemoryLayout<Float>.size)
            let value = try ORTValue(tensorData: data, elementType: ORTTensorElementDataType.float, shape: [1, 3, NSNumber(value: n), NSNumber(value: n)])
            let outs = try session.run(withInputs: [input: value], outputNames: [output], runOptions: nil)
            guard let out = outs[output] else { return nil }
            let raw = try out.tensorData() as Data
            let count = raw.count / MemoryLayout<Float>.size
            let stride = 5 + classes.count
            guard stride > 5, count % stride == 0 else { return nil }
            // only the rows that can pass (objectness ≥ KEEP) go to the shared decoder
            var kept: [Float] = []
            raw.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                let f = p.bindMemory(to: Float.self)
                for r in 0..<(count / stride) where f[r * stride + 4] >= Self.keep {
                    kept.append(contentsOf: f[(r * stride)..<((r + 1) * stride)])
                }
            }
            if kept.isEmpty { return [] }
            let arr = KotlinFloatArray(size: Int32(kept.count))
            for (i, v) in kept.enumerated() { arr.set(index: Int32(i), value: v) }
            return SignBoxes.shared.decode(out: arr, stride: Int32(stride), scale: scale, w: Int32(w), h: Int32(h),
                                           minScore: Self.keep, iou: Self.iou)
        } catch {
            return nil
        }
    }
}
