// Usage: swift tools/ocr.swift <image.png> [more.png …]
//
// Prints every line of text Vision can read in each image, one per line, prefixed by the file it came from.
// It exists so an acceptance check can ask what a window *said* rather than what the code would have said:
// round 5's rule is that no screen claims to be empty while a scan is running, and the only honest way to
// check that is to photograph the window and read it back.
//
// Vision's accuracy is not the point and neither is its confidence: the check greps for a handful of exact
// phrases the product either shows or does not, in a 13 pt system font on a plain background, which is the
// easiest thing OCR ever has to do. A phrase that is on screen and misread would make the check pass wrongly,
// so `tools/copy_check.sh` also asserts that a phrase it *expects* to find is found — a canary that fails
// loudly if Vision has stopped reading this window at all.
import Foundation
import Vision
import AppKit

// `--top N` keeps only the lines whose top edge is within N pixels of the image's top edge, so a check can
// ask what the window said *above the fold* rather than anywhere on it — round 7's first-screen assertion.
var args = Array(CommandLine.arguments.dropFirst())
var topLimit: Double? = nil
if let i = args.firstIndex(of: "--top"), i + 1 < args.count, let n = Double(args[i + 1]) {
    topLimit = n
    args.removeSubrange(i...(i + 1))
}
let paths = args
guard !paths.isEmpty else {
    FileHandle.standardError.write(Data("usage: ocr.swift [--top <pixels>] <image.png> [...]\n".utf8))
    exit(2)
}

var failed = false
for path in paths {
    guard let image = NSImage(contentsOfFile: path),
          let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        FileHandle.standardError.write(Data("could not read \(path)\n".utf8))
        failed = true
        continue
    }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false   // product copy is not prose; correction invents words
    request.recognitionLanguages = ["en-US"]
    let handler = VNImageRequestHandler(cgImage: cg, options: [:])
    do {
        try handler.perform([request])
    } catch {
        FileHandle.standardError.write(Data("vision failed on \(path): \(error)\n".utf8))
        failed = true
        continue
    }
    let name = (path as NSString).lastPathComponent
    for observation in request.results ?? [] {
        guard let text = observation.topCandidates(1).first?.string else { continue }
        // Vision's box is normalised with its origin at the bottom-left; the line's top edge in pixels from
        // the top of the image is (1 − maxY) × height.
        if let topLimit {
            let fromTop = (1 - observation.boundingBox.maxY) * Double(cg.height)
            guard fromTop <= topLimit else { continue }
        }
        print("\(name)\t\(text)")
    }
}
exit(failed ? 1 : 0)
