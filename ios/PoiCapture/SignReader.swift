import Foundation
import ImageIO
import Vision

/**
 * Reads the text on a Place capture photo with Apple Vision (the iPhone's twin of Android's ML Kit SignOcr): every
 * line with its height and box in photo pixels, for the shared rules (SignRead: name, phones, house number, category).
 * Vietnamese when this iOS reads it, else Latin script (the rules fold the text, so a dropped tone mark still
 * matches). Off the main thread; the answer comes back on the main queue.
 */
enum SignReader {
    static func read(jpeg: Data, widthPx: Int, heightPx: Int, done: @escaping ([OcrLine]) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let lines = recognize(jpeg: jpeg, widthPx: widthPx, heightPx: heightPx)
            DispatchQueue.main.async { done(lines) }
        }
    }

    private static func recognize(jpeg: Data, widthPx: Int, heightPx: Int) -> [OcrLine] {
        // the photo's EXIF orientation, so the text is read upright and the boxes are in the upright photo
        var orientation = CGImagePropertyOrientation.up
        if let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let raw = props[kCGImagePropertyOrientation] as? UInt32, let o = CGImagePropertyOrientation(rawValue: raw) {
            orientation = o
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false            // shop names are not dictionary words
        if let supported = try? request.supportedRecognitionLanguages() {
            let wanted = ["vi-VN", "vi", "en-US"].filter { supported.contains($0) }
            if !wanted.isEmpty { request.recognitionLanguages = wanted }
        }
        let handler = VNImageRequestHandler(data: jpeg, orientation: orientation, options: [:])
        do { try handler.perform([request]) } catch { return [] }
        let w = Double(max(widthPx, 1)), h = Double(max(heightPx, 1))
        return (request.results ?? []).compactMap { obs in
            guard let text = obs.topCandidates(1).first?.string, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            // Vision boxes are normalised with the origin at the bottom left
            let b = obs.boundingBox
            let left = Int((b.minX * w).rounded()), right = Int((b.maxX * w).rounded())
            let top = Int(((1 - b.maxY) * h).rounded()), bottom = Int(((1 - b.minY) * h).rounded())
            return OcrLine(text: text, heightPx: max(1, bottom - top), box: [left, top, right, bottom])
        }
    }
}

/** Words for the category ids of the shared rules (SignRead.CATEGORY_KEYWORDS). */
enum SignCategory {
    static func label(_ id: String?) -> String? {
        guard let id else { return nil }
        let names: [String: String] = [
            "pharmacy": "Pharmacy", "cafe": "Café", "drinks": "Drinks", "restaurant": "Restaurant", "grocery": "Grocery",
            "vehicle_repair": "Vehicle repair", "phone_shop": "Phone shop", "beauty": "Beauty", "fashion": "Fashion",
            "hotel": "Hotel", "bank": "Bank", "education": "Education", "health": "Health", "electronics": "Electronics",
            "hardware": "Hardware",
        ]
        return NSLocalizedString(names[id] ?? id, comment: "")
    }
}
