import AppKit

// Package the square Herdway mark at all macOS app-icon resolutions, preserving alpha.
// Run from the repository root:
//   swift tools/make_icon.swift Herdway/Resources/Assets.xcassets/AppIcon.appiconset <path/to/herdway-app-icon-master.png>
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let defaultMaster = "Herdway/Resources/Assets.xcassets/HerdwayMark.imageset/herdway-mark.png"
let source = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : defaultMaster

guard let sourceData = try? Data(contentsOf: URL(fileURLWithPath: source)),
      let image = NSImage(data: sourceData),
      let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("Cannot read icon master at \(source)")
}

for px in [16, 32, 64, 128, 256, 512, 1024] {
    let context = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    // The source fills the in-app tile. Only the Dock icon needs a transparent margin.
    let edge = CGFloat(px)
    let margin = (edge * 0.098).rounded()
    let tile = CGRect(x: margin, y: margin, width: edge - 2 * margin, height: edge - 2 * margin)
    let r = tile.width * 0.225
    let mask = CGPath(roundedRect: tile, cornerWidth: r, cornerHeight: r, transform: nil)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -edge * 0.012), blur: edge * 0.025,
                      color: CGColor(gray: 0, alpha: 0.26))
    context.addPath(mask)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fillPath()
    context.restoreGState()
    context.addPath(mask)
    context.clip()
    context.draw(cgImage, in: tile)
    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    let data = rep.representation(using: .png, properties: [:])!
    let url = URL(fileURLWithPath: outDir).appendingPathComponent("icon_\(px).png")
    try data.write(to: url)
    print("wrote", url.path)
}
