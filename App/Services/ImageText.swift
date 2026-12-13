import AppKit
import Vision

/// "Copy Text from Image", a picture's right-click menu, as Live Text in
/// Safari and Preview: the Mac reads the words in the picture (Vision, on the
/// Mac: nothing is sent anywhere) and they're copied, a line of the picture a
/// line of text, top to bottom.
enum ImageText {
    /// Reads `image` and copies its words, then says how it went.
    @MainActor static func copy(from image: NSImage?, then say: @escaping @MainActor (String) -> Void) {
        guard let picture = image.flatMap(bitmap) else {
            say("The image couldn't be read")
            return
        }
        let languages = Locale.preferredLanguages
        Task.detached(priority: .userInitiated) {
            let text = read(picture, languages: languages)
            await MainActor.run {
                guard !text.isEmpty else {
                    say("No text found in the image")
                    return
                }
                NSPasteboard.copy(text)
                say("Copied the text from the image")
            }
        }
    }

    /// The picture at its full size (its largest bitmap).
    private static func bitmap(_ image: NSImage) -> CGImage? {
        let largest = image.representations.compactMap { $0 as? NSBitmapImageRep }
            .max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        return largest?.cgImage ?? image.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// The words in a picture, a line of it a line ("" for none). (One that lets
    /// what's behind it show through is read as it is: Vision reads light words
    /// made for a dark page and dark words made for a light one alike.)
    nonisolated static func read(_ image: CGImage, languages: [String]) -> String {
        recognize(image, languages: languages).joined(separator: "\n")
    }

    /// The lines Vision finds, in reading order: pieces side by side in the
    /// picture are one line, left to right.
    nonisolated static func recognize(_ image: CGImage, languages: [String]) -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        if let supported = try? request.supportedRecognitionLanguages() {
            // The languages the person reads, as Vision names them ("nl-BE" → "nl-NL"), as hints.
            var wanted: [String] = []
            for language in languages {
                let base = language.split(separator: "-").first.map(String.init) ?? language
                if let match = supported.first(where: { $0 == language })
                    ?? supported.first(where: { $0.split(separator: "-").first.map(String.init) == base }),
                   !wanted.contains(match) {
                    wanted.append(match)
                }
            }
            if !wanted.isEmpty { request.recognitionLanguages = wanted }
        }
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil, let found = request.results else { return [] }
        let pieces = found.compactMap { observation -> (box: CGRect, text: String)? in
            guard let text = observation.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces),
                  text.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
            return (observation.boundingBox, text)
        }.sorted { $0.box.maxY > $1.box.maxY }  // (Vision's boxes start at the bottom)
        var rows: [[(box: CGRect, text: String)]] = []
        for piece in pieces {
            if let first = rows.last?.first, sameLine(first.box, piece.box) {
                rows[rows.count - 1].append(piece)
            } else {
                rows.append([piece])
            }
        }
        return rows.map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ") }
    }

    /// Whether two pieces sit on one line: they share at least half the height of the smaller.
    private nonisolated static func sameLine(_ one: CGRect, _ two: CGRect) -> Bool {
        let shared = min(one.maxY, two.maxY) - max(one.minY, two.minY)
        return shared >= min(one.height, two.height) / 2
    }
}
