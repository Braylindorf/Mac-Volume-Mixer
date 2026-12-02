#!/usr/bin/env swift
// Generates `App/AppIcon.icon` — a multi-layered macOS 27 Icon Composer bundle
// that `xcrun actool` compiles into both `Assets.car` (native Liquid Glass icon
// with automatic Light/Dark/Tinted/Clear rendering) and `AppIcon.icns`.
//
// Usage:
//   swift Scripts/generate-icon.swift [output-icon-bundle-path]
// Default output: App/AppIcon.icon (relative to repo root).

import Foundation

let args = CommandLine.arguments
let scriptURL = URL(fileURLWithPath: args[0]).resolvingSymlinksInPath()
let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let outputURL: URL = args.count > 1
    ? URL(fileURLWithPath: args[1])
    : repoRoot.appendingPathComponent("App/AppIcon.icon")

let assetsURL = outputURL.appendingPathComponent("Assets", isDirectory: true)
let fm = FileManager.default

try? fm.removeItem(at: outputURL)
try fm.createDirectory(at: assetsURL, withIntermediateDirectories: true)

// Canvas: 1024 x 1024 (macOS Icon Composer full-bleed square; system applies squircle + rim).
// Three vertical mixer channels with staggered musical fader levels.
struct Channel {
    let centerX: Double
    let thumbCenterY: Double // lower Y = higher volume in SVG coordinates
    let fillTopColor: String
    let fillBottomColor: String
}

let trackTop: Double = 204
let trackBottom: Double = 820
let trackWidth: Double = 86
let trackRadius: Double = trackWidth / 2

let thumbWidth: Double = 176
let thumbHeight: Double = 108
let thumbRadius: Double = 54

let channels: [Channel] = [
    Channel(centerX: 268, thumbCenterY: 388, fillTopColor: "#38BDF8", fillBottomColor: "#2563EB"),
    Channel(centerX: 512, thumbCenterY: 598, fillTopColor: "#2DD4BF", fillBottomColor: "#0EA5E9"),
    Channel(centerX: 756, thumbCenterY: 320, fillTopColor: "#818CF8", fillBottomColor: "#3B82F6"),
]

func fmt(_ v: Double) -> String {
    String(format: "%.1f", v)
}

// MARK: - Layer 1: Recessed mixer tracks & subtle console scale ticks

var tracksSVG = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <linearGradient id="groove" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#050914" stop-opacity="0.62"/>
      <stop offset="100%" stop-color="#0B1328" stop-opacity="0.46"/>
    </linearGradient>
    <linearGradient id="grooveRim" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.06"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0.22"/>
    </linearGradient>
    <radialGradient id="ambientGlow" cx="50%" cy="46%" r="48%">
      <stop offset="0%" stop-color="#38BDF8" stop-opacity="0.20"/>
      <stop offset="100%" stop-color="#0B1328" stop-opacity="0.0"/>
    </radialGradient>
  </defs>

  <rect x="0" y="0" width="1024" height="1024" fill="url(#ambientGlow)"/>

"""

// Delicate precision tick marks between channels
for tickIndex in 0..<7 {
    let y = trackTop + 56 + Double(tickIndex) * 84
    let isUnity = (tickIndex == 2)
    let opacity = isUnity ? "0.28" : "0.14"
    let tickW: Double = isUnity ? 28 : 18
    for midX in [390.0, 634.0] {
        tracksSVG += """
          <rect x="\(fmt(midX - tickW / 2))" y="\(fmt(y - 3))" width="\(fmt(tickW))" height="6" rx="3" fill="#FFFFFF" fill-opacity="\(opacity)"/>

        """
    }
}

for ch in channels {
    let x = ch.centerX - trackWidth / 2
    let h = trackBottom - trackTop
    tracksSVG += """
      <rect x="\(fmt(x))" y="\(fmt(trackTop))" width="\(fmt(trackWidth))" height="\(fmt(h))" rx="\(fmt(trackRadius))" fill="url(#groove)" stroke="url(#grooveRim)" stroke-width="3"/>

    """
}
tracksSVG += "</svg>\n"

// MARK: - Layer 2: Active illuminated level fills beneath each fader thumb

var levelsSVG = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>

"""

for (idx, ch) in channels.enumerated() {
    levelsSVG += """
        <linearGradient id="fill\(idx)" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stop-color="\(ch.fillTopColor)"/>
          <stop offset="100%" stop-color="\(ch.fillBottomColor)"/>
        </linearGradient>

    """
}

levelsSVG += "  </defs>\n"

let fillInset: Double = 8
let fillWidth = trackWidth - fillInset * 2
let fillRadius = fillWidth / 2

for (idx, ch) in channels.enumerated() {
    let x = ch.centerX - fillWidth / 2
    let topY = ch.thumbCenterY
    let bottomY = trackBottom - fillInset
    let height = max(bottomY - topY, fillWidth)
    levelsSVG += """
      <rect x="\(fmt(x))" y="\(fmt(topY))" width="\(fmt(fillWidth))" height="\(fmt(height))" rx="\(fmt(fillRadius))" fill="url(#fill\(idx))"/>

    """
}
levelsSVG += "</svg>\n"

// MARK: - Layer 3: Elevated Liquid Glass fader knobs

var knobsSVG = """
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <linearGradient id="knobBody" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.98"/>
      <stop offset="55%" stop-color="#EDF4FF" stop-opacity="0.94"/>
      <stop offset="100%" stop-color="#CFE0FA" stop-opacity="0.92"/>
    </linearGradient>
    <linearGradient id="knobBorder" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="1.0"/>
      <stop offset="100%" stop-color="#93B4E8" stop-opacity="0.55"/>
    </linearGradient>
    <filter id="knobShadow" x="-25%" y="-25%" width="150%" height="170%">
      <feDropShadow dx="0" dy="18" stdDeviation="16" flood-color="#020617" flood-opacity="0.42"/>
    </filter>
  </defs>

"""

for ch in channels {
    let x = ch.centerX - thumbWidth / 2
    let y = ch.thumbCenterY - thumbHeight / 2
    let gripW: Double = 64
    let gripH: Double = 10
    let gripX = ch.centerX - gripW / 2
    let gripY = ch.thumbCenterY - gripH / 2

    knobsSVG += """
      <g filter="url(#knobShadow)">
        <rect x="\(fmt(x))" y="\(fmt(y))" width="\(fmt(thumbWidth))" height="\(fmt(thumbHeight))" rx="\(fmt(thumbRadius))" fill="url(#knobBody)" stroke="url(#knobBorder)" stroke-width="4"/>
        <rect x="\(fmt(gripX))" y="\(fmt(gripY))" width="\(fmt(gripW))" height="\(fmt(gripH))" rx="5" fill="#1E3A5F" fill-opacity="0.28"/>
      </g>

    """
}
knobsSVG += "</svg>\n"

// MARK: - icon.json (Icon Composer macOS 27 layered format; groups/layers are front-to-back)

let iconJSON = """
{
  "fill" : {
    "automatic-gradient" : "extended-srgb:0.08627,0.16078,0.36863,1.00000"
  },
  "groups" : [
    {
      "layers" : [
        {
          "glass" : true,
          "image-name" : "knobs.svg",
          "name" : "knobs"
        }
      ],
      "specular" : true
    },
    {
      "layers" : [
        {
          "image-name" : "levels.svg",
          "name" : "levels"
        },
        {
          "image-name" : "tracks.svg",
          "name" : "tracks"
        }
      ]
    }
  ],
  "supported-platforms" : {
    "squares" : [
      "macOS"
    ]
  }
}
"""

try tracksSVG.write(to: assetsURL.appendingPathComponent("tracks.svg"), atomically: true, encoding: .utf8)
try levelsSVG.write(to: assetsURL.appendingPathComponent("levels.svg"), atomically: true, encoding: .utf8)
try knobsSVG.write(to: assetsURL.appendingPathComponent("knobs.svg"), atomically: true, encoding: .utf8)
try iconJSON.write(to: outputURL.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)

print("Generated \(outputURL.path)")
