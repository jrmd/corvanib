#!/usr/bin/env python3
"""Builds baked macOS .icns Dock icons for the Conspiracy, Talon, and Quill helper apps.

Uses the exact 1024x1024 macOS squircle geometry (824x824 n=5.0 superellipse) and
obsidian/accent rim styling from Sources/Corvanib/BrandAssets.swift, then compiles
each .iconset into Sources/CorvanibDockHelper/Icons/<Name>.icns via `iconutil`.

Re-run cleanly anytime after updating MurderModeIcon.png, TalonIcon.png, or QuillIcon.png:
    python3 corvanib-icons/src/build_helper_icons.py
"""

from __future__ import annotations

import json
import os
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
ASSETS = ROOT / "Sources/Corvanib/Assets.xcassets"
OUTPUT_DIR = ROOT / "Sources/CorvanibDockHelper/Icons"

ICONS = [
    {
        "name": "Conspiracy",
        "sprite": ASSETS / "MurderModeIcon.imageset/MurderModeIcon.png",
        "palette": [
            [0.067, 0.039, 0.063, 1.0],
            [0.165, 0.067, 0.102, 1.0],
            [0.361, 0.094, 0.149, 1.0],
            [0.561, 0.141, 0.212, 1.0],
        ],
        "rimColor": [0.92, 0.34, 0.40, 0.56],
        "targetMaxPx": 640.0,
    },
    {
        "name": "Talon",
        "sprite": ASSETS / "TalonIcon.imageset/TalonIcon.png",
        "palette": [
            [0.039, 0.059, 0.110, 1.0],
            [0.082, 0.125, 0.227, 1.0],
            [0.149, 0.231, 0.400, 1.0],
            [0.239, 0.357, 0.580, 1.0],
        ],
        "rimColor": [0.96, 0.75, 0.31, 0.56],
        "targetMaxPx": 576.0,
    },
    {
        "name": "Quill",
        "sprite": ASSETS / "QuillIcon.imageset/QuillIcon.png",
        "palette": [
            [0.071, 0.063, 0.086, 1.0],
            [0.153, 0.129, 0.149, 1.0],
            [0.322, 0.259, 0.188, 1.0],
            [0.529, 0.427, 0.271, 1.0],
        ],
        "rimColor": [0.89, 0.78, 0.53, 0.54],
        "targetMaxPx": 576.0,
    },
]

SWIFT_RENDERER = r"""
import AppKit
import Foundation

struct IconSpec: Decodable {
    let name: String
    let spritePath: String
    let iconsetDir: String
    let palette: [[CGFloat]]
    let rimColor: [CGFloat]
    let targetMaxPx: CGFloat
}

let bayer4: [[CGFloat]] = [
    [ 0,  8,  2, 10],
    [12,  4, 14,  6],
    [ 3, 11,  1,  9],
    [15,  7, 13,  5],
].map { row in row.map { ($0 + 0.5) / 16.0 } }

func makeColor(_ rgba: [CGFloat]) -> NSColor {
    NSColor(calibratedRed: rgba[0], green: rgba[1], blue: rgba[2], alpha: rgba[3])
}

func makeSuperellipsePath(in rect: CGRect, exponent n: CGFloat = 5.0, steps: Int = 512) -> CGPath {
    let path = CGMutablePath()
    let a = rect.width / 2
    let b = rect.height / 2
    let cx = rect.midX
    let cy = rect.midY
    let power = 2.0 / n
    for i in 0..<steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * (.pi * 2)
        let cosT = cos(theta)
        let sinT = sin(theta)
        let x = cx + a * (cosT >= 0 ? 1 : -1) * pow(abs(cosT), power)
        let y = cy + b * (sinT >= 0 ? 1 : -1) * pow(abs(sinT), power)
        let pt = CGPoint(x: x, y: y)
        if i == 0 {
            path.move(to: pt)
        } else {
            path.addLine(to: pt)
        }
    }
    path.closeSubpath()
    return path
}

/// Fills `tileRect` with a crisp 4×4 Bayer ordered-dithered pixel-art backdrop across `palette`
/// (ordered darkest -> brightest), transitioning from an upper-center glow into deep corners.
func drawBayerDitheredBackdrop(in cg: CGContext, tileRect: CGRect, palette: [NSColor], cellPt: CGFloat = 8.0) {
    guard !palette.isEmpty else { return }
    let steps = max(1, palette.count - 1)
    let cols = Int(ceil(tileRect.width / cellPt))
    let rows = Int(ceil(tileRect.height / cellPt))

    let paths = (0..<palette.count).map { _ in CGMutablePath() }

    for r in 0..<rows {
        let y = tileRect.minY + CGFloat(r) * cellPt
        // In AppKit/CG coordinates, y increases upward: v = 0 at bottom, v = 1 at top.
        let v = (CGFloat(r) + 0.5) / CGFloat(rows)
        for c in 0..<cols {
            let x = tileRect.minX + CGFloat(c) * cellPt
            let u = (CGFloat(c) + 0.5) / CGFloat(cols)

            // Upper-center radial focus + subtle vertical lift so corners sit in deep shadow.
            let dx = (u - 0.5) * 1.12
            let dy = (v - 0.58) * 1.18
            let dist = sqrt(dx * dx + dy * dy)
            let radial = max(0, min(1, 1.0 - dist * 1.18))
            let field = max(0, min(1, radial * 0.78 + v * 0.24 - 0.04))

            let scaled = field * CGFloat(steps)
            let base = min(steps - 1, max(0, Int(floor(scaled))))
            let frac = scaled - CGFloat(base)
            let threshold = bayer4[r & 3][c & 3]
            let colorIdx = min(palette.count - 1, base + (frac > threshold ? 1 : 0))

            paths[colorIdx].addRect(CGRect(x: x, y: y, width: cellPt, height: cellPt))
        }
    }

    cg.saveGState()
    cg.setAllowsAntialiasing(false)
    cg.setShouldAntialias(false)
    for (idx, path) in paths.enumerated() where !path.isEmpty {
        cg.addPath(path)
        cg.setFillColor(palette[idx].cgColor)
        cg.fillPath()
    }
    cg.restoreGState()
}

func renderMaster1024(spec: IconSpec) throws -> NSBitmapImageRep {
    guard let spriteData = try? Data(contentsOf: URL(fileURLWithPath: spec.spritePath)),
          let spriteRep = NSBitmapImageRep(data: spriteData),
          let spriteCG = spriteRep.cgImage else {
        throw NSError(domain: "IconGen", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to load sprite: \(spec.spritePath)"])
    }

    // Exact macOS Dock icon geometry: 824x824 squircle centered on 1024x1024 canvas (512pt @ 2x).
    let canvasPt: CGFloat = 512
    let pixelDim = 1024
    let tilePt: CGFloat = 412
    let insetPt: CGFloat = (canvasPt - tilePt) / 2
    let tileRect = CGRect(x: insetPt, y: insetPt, width: tilePt, height: tilePt)

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelDim,
        pixelsHigh: pixelDim,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "IconGen", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmap"])
    }
    rep.size = NSSize(width: canvasPt, height: canvasPt)

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }

    guard let nsContext = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "IconGen", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create graphics context"])
    }
    NSGraphicsContext.current = nsContext
    let cg = nsContext.cgContext
    let squirclePath = makeSuperellipsePath(in: tileRect, exponent: 5.0)

    let palette = spec.palette.map(makeColor)
    let shadowBase = palette.first ?? NSColor.black
    let rimColor = makeColor(spec.rimColor)

    // 1. Apple-style outer drop shadow beneath the squircle tile.
    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -6),
        blur: 10,
        color: NSColor.black.withAlphaComponent(0.38).cgColor
    )
    cg.addPath(squirclePath)
    cg.setFillColor(shadowBase.cgColor)
    cg.fillPath()
    cg.restoreGState()

    // 2. Clipped squircle interior: crisp 4×4 Bayer ordered-dithered pixel-art backdrop.
    cg.saveGState()
    cg.addPath(squirclePath)
    cg.clip()

    drawBayerDitheredBackdrop(in: cg, tileRect: tileRect, palette: palette, cellPt: 8.0)

    // 3. Centered feature sprite (integer nearest-neighbor scale for pixel art; proportional fit for high-res).
    let srcW = CGFloat(spriteCG.width)
    let srcH = CGFloat(spriteCG.height)
    let maxSrc = max(srcW, srcH)
    let targetMaxPx: CGFloat = spec.targetMaxPx
    let drawW: CGFloat
    let drawH: CGFloat
    let useNearest: Bool

    if maxSrc <= 144 {
        let intScale = max(1, floor(targetMaxPx / maxSrc))
        drawW = (srcW * intScale) / 2.0
        drawH = (srcH * intScale) / 2.0
        useNearest = true
    } else {
        let scale = targetMaxPx / maxSrc
        drawW = (srcW * scale) / 2.0
        drawH = (srcH * scale) / 2.0
        useNearest = maxSrc <= 288
    }

    let spriteRect = CGRect(
        x: round(tileRect.midX - drawW / 2),
        y: round(tileRect.midY - drawH / 2),
        width: drawW,
        height: drawH
    )

    cg.saveGState()
    cg.setShadow(
        offset: CGSize(width: 0, height: -5),
        blur: 14,
        color: NSColor.black.withAlphaComponent(0.55).cgColor
    )
    if useNearest {
        nsContext.imageInterpolation = .none
        cg.interpolationQuality = .none
        cg.setAllowsAntialiasing(false)
        cg.setShouldAntialias(false)
    } else {
        nsContext.imageInterpolation = .high
        cg.interpolationQuality = .high
    }
    cg.draw(spriteCG, in: spriteRect)
    cg.restoreGState()

    // 4. Signature accent inner rim stroke + subtle outer highlight edge.
    cg.setAllowsAntialiasing(true)
    cg.setShouldAntialias(true)
    let innerPath = makeSuperellipsePath(in: tileRect.insetBy(dx: 2.5, dy: 2.5), exponent: 5.0)
    cg.addPath(innerPath)
    cg.setStrokeColor(rimColor.cgColor)
    cg.setLineWidth(4.0)
    cg.strokePath()

    let outerEdgePath = makeSuperellipsePath(in: tileRect.insetBy(dx: 0.75, dy: 0.75), exponent: 5.0)
    cg.addPath(outerEdgePath)
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
    cg.setLineWidth(1.5)
    cg.strokePath()

    cg.restoreGState()
    return rep
}

func writeResizedPNG(master: CGImage, pixels: Int, to path: String) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "IconGen", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to allocate \(pixels)px bitmap"])
    }
    rep.size = NSSize(width: pixels, height: pixels)

    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        throw NSError(domain: "IconGen", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to create context"])
    }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext
    cg.interpolationQuality = .high
    cg.draw(master, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))

    guard let png = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "IconGen", code: 6, userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG"])
    }
    try png.write(to: URL(fileURLWithPath: path))
}

let iconsetSizes: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

let specPath = CommandLine.arguments[1]
let specs = try JSONDecoder().decode([IconSpec].self, from: Data(contentsOf: URL(fileURLWithPath: specPath)))

for spec in specs {
    let masterRep = try renderMaster1024(spec: spec)
    guard let masterCG = masterRep.cgImage else {
        throw NSError(domain: "IconGen", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing master CGImage for \(spec.name)"])
    }
    let dirURL = URL(fileURLWithPath: spec.iconsetDir, isDirectory: true)
    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
    for (filename, px) in iconsetSizes {
        let outFile = dirURL.appendingPathComponent(filename).path
        try writeResizedPNG(master: masterCG, pixels: px, to: outFile)
    }
    print("Rendered iconset for \(spec.name) (\(masterCG.width)x\(masterCG.height))")
}
"""


ICNS_CHUNKS = [
    (b"icp4", "icon_16x16.png"),
    (b"icp5", "icon_32x32.png"),
    (b"icp6", "icon_32x32@2x.png"),
    (b"ic07", "icon_128x128.png"),
    (b"ic08", "icon_256x256.png"),
    (b"ic09", "icon_512x512.png"),
    (b"ic10", "icon_512x512@2x.png"),
    (b"ic11", "icon_16x16@2x.png"),
    (b"ic12", "icon_32x32@2x.png"),
    (b"ic13", "icon_128x128@2x.png"),
    (b"ic14", "icon_256x256@2x.png"),
]


def pack_icns(iconset_dir: Path, out_icns: Path) -> None:
    """Packs an .iconset directory into a standard Apple .icns file.

    Tries `iconutil -c icns` first and falls back to the exact PNG-chunk binary
    packer from `build_icns.py` when running in sandboxed environments where
    `iconutil` cannot reach CoreTypes XPC services.
    """
    result = subprocess.run(
        ["iconutil", "-c", "icns", str(iconset_dir), "-o", str(out_icns)],
        capture_output=True,
        text=True,
    )
    if result.returncode == 0 and out_icns.is_file() and out_icns.stat().st_size > 0:
        return

    chunks = []
    for fourcc, filename in ICNS_CHUNKS:
        data = (iconset_dir / filename).read_bytes()
        chunks.append(fourcc + struct.pack(">I", len(data) + 8) + data)
    body = b"".join(chunks)
    out_icns.write_bytes(b"icns" + struct.pack(">I", len(body) + 8) + body)


def main() -> int:
    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

    for icon in ICONS:
        if not icon["sprite"].is_file():
            print(f"Missing sprite image: {icon['sprite']}", file=sys.stderr)
            return 1

    with tempfile.TemporaryDirectory(prefix="corvanib-helper-icons-", dir="/tmp") as tmp_str:
        tmp = Path(tmp_str)
        swift_file = tmp / "render_icons.swift"
        spec_file = tmp / "specs.json"
        module_cache = tmp / "module-cache"
        module_cache.mkdir(parents=True, exist_ok=True)

        specs = []
        iconsets: list[tuple[str, Path]] = []
        for icon in ICONS:
            iconset_dir = tmp / f"{icon['name']}.iconset"
            iconsets.append((icon["name"], iconset_dir))
            specs.append(
                {
                    "name": icon["name"],
                    "spritePath": str(icon["sprite"]),
                    "iconsetDir": str(iconset_dir),
                    "palette": icon["palette"],
                    "rimColor": icon["rimColor"],
                    "targetMaxPx": icon["targetMaxPx"],
                }
            )

        swift_file.write_text(SWIFT_RENDERER, encoding="utf-8")
        spec_file.write_text(json.dumps(specs, indent=2), encoding="utf-8")

        env = os.environ.copy()
        env["CLANG_MODULE_CACHE_PATH"] = str(module_cache)
        env["SWIFT_MODULECACHE_PATH"] = str(module_cache)
        env["TMPDIR"] = str(tmp)

        subprocess.run(
            ["swift", "-module-cache-path", str(module_cache), str(swift_file), str(spec_file)],
            check=True,
            env=env,
        )

        for name, iconset_dir in iconsets:
            out_icns = OUTPUT_DIR / f"{name}.icns"
            pack_icns(iconset_dir, out_icns)
            size_kb = out_icns.stat().st_size / 1024.0
            print(f"Wrote {out_icns.relative_to(ROOT)} ({size_kb:.1f} KB)")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
