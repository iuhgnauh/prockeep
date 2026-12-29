#!/usr/bin/env swift
import AppKit
import Foundation
import zlib

func squirclePath(in rect: CGRect = CGRect(x: 100, y: 100, width: 824, height: 824)) -> CGPath {
    let sx = rect.width / 824.0
    let sy = rect.height / 824.0
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: rect.minX + (x - 100) * sx, y: rect.minY + (y - 100) * sy)
    }
    let path = CGMutablePath()
    path.move(to: pt(512, 100))
    path.addCurve(to: pt(871, 153), control1: pt(742, 100), control2: pt(818, 100))
    path.addCurve(to: pt(924, 512), control1: pt(924, 206), control2: pt(924, 282))
    path.addCurve(to: pt(871, 871), control1: pt(924, 742), control2: pt(924, 818))
    path.addCurve(to: pt(512, 924), control1: pt(818, 924), control2: pt(742, 924))
    path.addCurve(to: pt(153, 871), control1: pt(282, 924), control2: pt(206, 924))
    path.addCurve(to: pt(100, 512), control1: pt(100, 818), control2: pt(100, 742))
    path.addCurve(to: pt(153, 153), control1: pt(100, 282), control2: pt(100, 206))
    path.addCurve(to: pt(512, 100), control1: pt(206, 100), control2: pt(282, 100))
    path.closeSubpath()
    return path
}

func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, alpha])!
}

func makeSmoothLinearGradientImage(
    size: Int,
    start: CGPoint,
    end: CGPoint,
    stops: [(Double, UInt32)]
) -> CGImage? {
    let dx = Double(end.x - start.x)
    let dy = Double(end.y - start.y)
    let lenSq = dx * dx + dy * dy
    guard lenSq > 0, stops.count >= 2 else { return nil }

    let scale = 1024.0 / Double(size)
    let rgbStops: [(loc: Double, r: Double, g: Double, b: Double)] = stops.map { loc, hex in
        (loc, Double((hex >> 16) & 0xFF), Double((hex >> 8) & 0xFF), Double(hex & 0xFF))
    }

    var rgba = [UInt8](repeating: 255, count: size * size * 4)
    rgba.withUnsafeMutableBufferPointer { buf in
        guard let base = buf.baseAddress else { return }
        for py in 0..<size {
            let cy = (Double(py) + 0.5) * scale
            let baseY = (cy - Double(start.y)) * dy
            let rowOff = py * size * 4
            for px in 0..<size {
                let cx = (Double(px) + 0.5) * scale
                var t = ((cx - Double(start.x)) * dx + baseY) / lenSq
                if t < 0 { t = 0 } else if t > 1 { t = 1 }

                var seg = 0
                while seg + 1 < rgbStops.count - 1 && t > rgbStops[seg + 1].loc {
                    seg += 1
                }
                let s0 = rgbStops[seg]
                let s1 = rgbStops[seg + 1]
                let span = s1.loc - s0.loc
                let u = span > 0 ? (t - s0.loc) / span : 0

                let off = rowOff + px * 4
                base[off] = UInt8(s0.r + (s1.r - s0.r) * u + 0.5)
                base[off + 1] = UInt8(s0.g + (s1.g - s0.g) * u + 0.5)
                base[off + 2] = UInt8(s0.b + (s1.b - s0.b) * u + 0.5)
            }
        }
    }

    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
        width: size,
        height: size,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

func fillWithGradient(
    ctx: CGContext,
    path: CGPath,
    size: Int,
    start: CGPoint,
    end: CGPoint,
    stops: [(Double, UInt32)]
) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    if let img = makeSmoothLinearGradientImage(size: size, start: start, end: end, stops: stops) {
        ctx.saveGState()
        ctx.translateBy(x: 0, y: 1024)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1024, height: 1024))
        ctx.restoreGState()
    }
    ctx.restoreGState()
}

func encodeLosslessPNG(width: Int, height: Int, premultipliedRGBA: [UInt8]) -> Data? {
    let rowBytes = width * 4
    var straight = [UInt8](repeating: 0, count: premultipliedRGBA.count)
    premultipliedRGBA.withUnsafeBufferPointer { src in
        straight.withUnsafeMutableBufferPointer { dst in
            guard let s = src.baseAddress, let d = dst.baseAddress else { return }
            var i = 0
            while i < premultipliedRGBA.count {
                let a = Int(s[i + 3])
                if a == 255 {
                    d[i] = s[i]; d[i + 1] = s[i + 1]; d[i + 2] = s[i + 2]; d[i + 3] = 255
                } else if a > 0 {
                    d[i] = UInt8(min(255, (Int(s[i]) * 255 + a / 2) / a))
                    d[i + 1] = UInt8(min(255, (Int(s[i + 1]) * 255 + a / 2) / a))
                    d[i + 2] = UInt8(min(255, (Int(s[i + 2]) * 255 + a / 2) / a))
                    d[i + 3] = UInt8(a)
                }
                i += 4
            }
        }
    }

    var filtered = [UInt8](repeating: 0, count: height * (rowBytes + 1))
    straight.withUnsafeBufferPointer { src in
        filtered.withUnsafeMutableBufferPointer { dst in
            guard let s = src.baseAddress, let d = dst.baseAddress else { return }
            for y in 0..<height {
                let srcRow = y * rowBytes
                let dstRow = y * (rowBytes + 1)
                d[dstRow] = 1
                for x in 0..<4 { d[dstRow + 1 + x] = s[srcRow + x] }
                for x in 4..<rowBytes { d[dstRow + 1 + x] = s[srcRow + x] &- s[srcRow + x - 4] }
            }
        }
    }

    var compressedLen = compressBound(uLong(filtered.count))
    var compressed = [UInt8](repeating: 0, count: Int(compressedLen))
    let status = compress2(&compressed, &compressedLen, filtered, uLong(filtered.count), Z_BEST_COMPRESSION)
    guard status == Z_OK else { return nil }
    compressed.removeSubrange(Int(compressedLen)..<compressed.count)

    func appendChunk(_ dst: inout Data, type: [UInt8], payload: [UInt8]) {
        var lengthBE = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &lengthBE) { dst.append(contentsOf: $0) }
        dst.append(contentsOf: type)
        dst.append(contentsOf: payload)
        var crc = crc32(0, type, uInt(type.count))
        if !payload.isEmpty { crc = crc32(crc, payload, uInt(payload.count)) }
        var crcBE = UInt32(crc).bigEndian
        withUnsafeBytes(of: &crcBE) { dst.append(contentsOf: $0) }
    }

    var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    var ihdr = [UInt8]()
    ihdr.reserveCapacity(13)
    var wBE = UInt32(width).bigEndian
    var hBE = UInt32(height).bigEndian
    withUnsafeBytes(of: &wBE) { ihdr.append(contentsOf: $0) }
    withUnsafeBytes(of: &hBE) { ihdr.append(contentsOf: $0) }
    ihdr.append(contentsOf: [8, 6, 0, 0, 0])
    appendChunk(&png, type: Array("IHDR".utf8), payload: ihdr)
    appendChunk(&png, type: Array("sRGB".utf8), payload: [0])
    appendChunk(&png, type: Array("IDAT".utf8), payload: compressed)
    appendChunk(&png, type: Array("IEND".utf8), payload: [])
    return png
}

func renderMasterIcon(size: Int) -> Data? {
    let cs = CGColorSpaceCreateDeviceRGB()
    var bytes = [UInt8](repeating: 0, count: size * size * 4)
    let rendered: Bool = bytes.withUnsafeMutableBytes { ptr in
        guard let ctx = CGContext(
            data: ptr.baseAddress,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }

        let scale = CGFloat(size) / 1024.0
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: 1024)
        ctx.scaleBy(x: 1, y: -1)

        let tile = squirclePath()

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -16 * scale), blur: 26 * scale, color: color(0x0F172A, alpha: 0.16))
        ctx.addPath(tile)
        ctx.setFillColor(color(0xFFFFFF))
        ctx.fillPath()
        ctx.restoreGState()

        fillWithGradient(
            ctx: ctx, path: tile, size: size,
            start: CGPoint(x: 720, y: 140), end: CGPoint(x: 240, y: 880),
            stops: [(0.0, 0xFFFFFF), (0.55, 0xF6F8FB), (1.0, 0xE9EEF5)]
        )

        ctx.saveGState()
        ctx.addPath(tile)
        ctx.setLineWidth(2)
        ctx.setStrokeColor(color(0xCBD5E1, alpha: 0.50))
        ctx.strokePath()
        ctx.restoreGState()

        let bladeYs: [CGFloat] = [286, 448, 610]
        for y in bladeYs {
            let blade = CGPath(roundedRect: CGRect(x: 244, y: y, width: 536, height: 128), cornerWidth: 38, cornerHeight: 38, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 16 * scale, color: color(0x0F172A, alpha: 0.18))
            ctx.addPath(blade)
            ctx.setFillColor(color(0x2B313D))
            ctx.fillPath()
            ctx.restoreGState()

            fillWithGradient(
                ctx: ctx, path: blade, size: size,
                start: CGPoint(x: 512, y: y), end: CGPoint(x: 512, y: y + 128),
                stops: [(0.0, 0x3D4554), (0.55, 0x2B313D), (1.0, 0x1E232C)]
            )
        }

        // Row 1 & Row 2: Active emerald status LEDs + bright primary telemetry bars
        let activeRows: [(cy: CGFloat, mainW: CGFloat, tailX: CGFloat, tailW: CGFloat)] = [
            (350, 232, 634, 84),
            (512, 286, 688, 30)
        ]
        for row in activeRows {
            let dotRect = CGRect(x: 286, y: row.cy - 26, width: 52, height: 52)
            let dotPath = CGPath(ellipseIn: dotRect, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 12 * scale, color: color(0x10B981, alpha: 0.45))
            ctx.addPath(dotPath)
            ctx.setFillColor(color(0x10B981))
            ctx.fillPath()
            ctx.restoreGState()

            fillWithGradient(
                ctx: ctx, path: dotPath, size: size,
                start: CGPoint(x: dotRect.minX, y: dotRect.minY),
                end: CGPoint(x: dotRect.maxX, y: dotRect.maxY),
                stops: [(0.0, 0x34D399), (0.55, 0x10B981), (1.0, 0x059669)]
            )

            ctx.setFillColor(color(0xE2E8F0))
            ctx.addPath(CGPath(roundedRect: CGRect(x: 374, y: row.cy - 14, width: row.mainW, height: 28), cornerWidth: 14, cornerHeight: 14, transform: nil))
            ctx.fillPath()

            ctx.setFillColor(color(0x64748B, alpha: 0.55))
            ctx.addPath(CGPath(roundedRect: CGRect(x: row.tailX, y: row.cy - 14, width: row.tailW, height: 28), cornerWidth: 14, cornerHeight: 14, transform: nil))
            ctx.fillPath()
        }

        // Row 3: Standby / stopped service indicator
        ctx.setFillColor(color(0x64748B))
        ctx.fillEllipse(in: CGRect(x: 286, y: 674 - 26, width: 52, height: 52))
        ctx.setFillColor(color(0x94A3B8, alpha: 0.55))
        ctx.addPath(CGPath(roundedRect: CGRect(x: 374, y: 660, width: 188, height: 28), cornerWidth: 14, cornerHeight: 14, transform: nil))
        ctx.fillPath()

        return true
    }

    guard rendered else { return nil }
    return encodeLosslessPNG(width: size, height: size, premultipliedRGBA: bytes)
}

let fm = FileManager.default
let iconsetURL = URL(fileURLWithPath: "AppIcon.iconset")
try? fm.removeItem(at: iconsetURL)
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

var renderedBySize: [Int: Data] = [:]
for (filename, px) in specs {
    let data: Data
    if let cached = renderedBySize[px] {
        data = cached
    } else {
        guard let generated = renderMasterIcon(size: px) else {
            fputs("Failed to render \(filename)\n", stderr)
            exit(1)
        }
        renderedBySize[px] = generated
        data = generated
    }
    try data.write(to: iconsetURL.appendingPathComponent(filename))
}

func readBE32(_ data: Data, at offset: Int) -> UInt32 {
    UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 | UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
}

func repackICNS(at url: URL, pngBySize: [Int: Data]) throws {
    let input = try Data(contentsOf: url)
    guard input.count >= 8, String(data: input.subdata(in: 0..<4), encoding: .ascii) == "icns" else { return }
    let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    var body = Data()
    body.reserveCapacity(input.count)
    var pos = 8
    while pos + 8 <= input.count {
        let chunkType = input.subdata(in: pos..<(pos + 4))
        let chunkLen = Int(readBE32(input, at: pos + 4))
        guard chunkLen >= 8, pos + chunkLen <= input.count else { return }
        var payload = input.subdata(in: (pos + 8)..<(pos + chunkLen))
        if payload.count >= 24 && Array(payload.prefix(8)) == pngMagic {
            let w = Int(readBE32(payload, at: 16))
            let h = Int(readBE32(payload, at: 20))
            if w == h, let optimized = pngBySize[w], optimized.count < payload.count { payload = optimized }
        }
        body.append(chunkType)
        var newLenBE = UInt32(8 + payload.count).bigEndian
        withUnsafeBytes(of: &newLenBE) { body.append(contentsOf: $0) }
        body.append(payload)
        pos += chunkLen
    }
    var output = Data("icns".utf8)
    var totalLenBE = UInt32(8 + body.count).bigEndian
    withUnsafeBytes(of: &totalLenBE) { output.append(contentsOf: $0) }
    output.append(body)
    try output.write(to: url, options: .atomic)
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "AppIcon.iconset", "-o", "AppIcon.icns"]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { exit(iconutil.terminationStatus) }
try repackICNS(at: URL(fileURLWithPath: "AppIcon.icns"), pngBySize: renderedBySize)
try? fm.removeItem(at: iconsetURL)
print("Generated AppIcon.icns")
