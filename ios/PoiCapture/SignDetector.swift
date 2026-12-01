import CoreGraphics
import CoreML
import Foundation
import ImageIO
import Shared

/**
 * The traffic-sign detector on the iPhone: the same model and steps as the Android app's SignDetector
 * (ml/signs/README.md): signs_nano_640.onnx (YOLOX-Nano, 52 VNTS classes) converted to Core ML (SignsNano.mlpackage,
 * tools/coreml/convert_signs.py, checked against the ONNX model), run by Core ML. The image is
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
    private let model: MLModel
    private let input: String
    private let output: String
    private let lock = NSLock()

    private init(model: MLModel, input: String, output: String, classes: [SignClass]) {
        self.model = model
        self.input = input
        self.output = output
        self.classes = classes
    }

    /** The bundled model (SignsNano, compiled by Xcode) and the class list (the Android app's classes.tsv); nil when missing. */
    static func open() -> SignDetector? {
        guard let url = Bundle.main.url(forResource: "SignsNano", withExtension: "mlmodelc"),
              let tsvURL = Bundle.main.url(forResource: "classes", withExtension: "tsv"),
              let tsv = try? String(contentsOf: tsvURL, encoding: .utf8) else { return nil }
        do {
            let config = MLModelConfiguration()
            config.computeUnits = .all
            let model = try MLModel(contentsOf: url, configuration: config)
            guard let input = model.modelDescription.inputDescriptionsByName.keys.first,
                  let output = model.modelDescription.outputDescriptionsByName.keys.first else { return nil }
            return SignDetector(model: model, input: input, output: output, classes: SignBoxes.shared.classes(tsv: tsv))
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
        do {
            let arr = try MLMultiArray(shape: [1, 3, NSNumber(value: n), NSNumber(value: n)], dataType: .float32)
            let p = arr.dataPointer.bindMemory(to: Float.self, capacity: 3 * plane)
            for i in 0..<plane {
                p[i] = Float(rgba[i * 4 + 2])
                p[plane + i] = Float(rgba[i * 4 + 1])
                p[2 * plane + i] = Float(rgba[i * 4])
            }
            let features = try MLDictionaryFeatureProvider(dictionary: [input: MLFeatureValue(multiArray: arr)])
            guard let out = try model.prediction(from: features).featureValue(for: output)?.multiArrayValue,
                  out.dataType == .float32 else { return nil }
            let count = out.count
            let stride = 5 + classes.count
            guard stride > 5, count % stride == 0, out.strides.last?.intValue == 1 else { return nil }
            let f = out.dataPointer.bindMemory(to: Float.self, capacity: count)
            // only the rows that can pass (objectness >= KEEP) go to the shared decoder
            var kept: [Float] = []
            for r in 0..<(count / stride) where f[r * stride + 4] >= Self.keep {
                kept.append(contentsOf: UnsafeBufferPointer(start: f + r * stride, count: stride))
            }
            if kept.isEmpty { return [] }
            let arrK = KotlinFloatArray(size: Int32(kept.count))
            for (i, v) in kept.enumerated() { arrK.set(index: Int32(i), value: v) }
            return SignBoxes.shared.decode(out: arrK, stride: Int32(stride), scale: scale, w: Int32(w), h: Int32(h),
                                           minScore: Self.keep, iou: Self.iou)
        } catch {
            return nil
        }
    }
}
