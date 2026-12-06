// FloatingClock.swift
// A floating analog or digital clock with a menu bar menu.
// Requires macOS 12+ (Launch at Login needs 13+). Native on Apple silicon and Intel.
//
// Build the app bundle:  sh build.sh
// Or just the binary:    swiftc -O FloatingClock.swift -o FloatingClock

import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

// MARK: - Preferences

/// UserDefaults keys. Values the app reads outside SwiftUI views are registered in
/// AppDelegate; the @AppStorage defaults in the views must match those.
enum Pref {
    // Layout and behavior
    static let clockSize = "clockSize"
    static let clockStyle = "clockStyle"            // "analog" or "digital"
    static let windowLayer = "windowLayer"          // "floating", "normal" or "desktop"
    static let allSpaces = "allSpaces"
    static let hideMenuBarIcon = "hideMenuBarIcon"

    // What to show
    static let showSeconds = "showSeconds"
    static let showMinuteMarks = "showMinuteMarks"
    static let showBorder = "showBorder"
    static let showDay = "showDay"
    static let showDate = "showDate"
    static let dateDayOnly = "dateDayOnly"
    static let showAMPM = "showAMPM"
    static let showTimeZone = "showTimeZone"
    static let hourMarks = "hourMarks"              // "lines", "dots", "numbers" or "roman"
    static let use24Hour = "use24Hour"
    static let digitalBold = "digitalBold"
    static let textFont = "textFont"                // a system style or a font family name
    static let secondZone = "secondZone"            // time zone identifier; "" = off

    // Colors
    static let faceColor = "faceColor"
    static let faceOpacity = "faceOpacity"
    static let useFaceImage = "useFaceImage"
    static let faceImagePath = "faceImagePath"
    static let handColor = "handColor"
    static let handOpacity = "handOpacity"
    static let secondColor = "secondColor"
    static let markColor = "markColor"
    static let textColor = "textColor"
    static let zoneColor = "zoneColor"
}

/// An sRGB color that can live in UserDefaults (via @AppStorage) as "r,g,b".
struct StoredColor: RawRepresentable, Equatable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    init(_ color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.black
        self.init(red: Double(ns.redComponent),
                  green: Double(ns.greenComponent),
                  blue: Double(ns.blueComponent))
    }

    init?(rawValue: String) {
        let parts = rawValue.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        self.init(red: parts[0], green: parts[1], blue: parts[2])
    }

    var rawValue: String { "\(red),\(green),\(blue)" }
    var color: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    static let white = StoredColor(red: 1, green: 1, blue: 1)
    static let black = StoredColor(red: 0, green: 0, blue: 0)
    static let red = StoredColor(red: 0.9, green: 0.1, blue: 0.1)
}

/// Loads the chosen face image once instead of on every redraw.
enum FaceImageCache {
    private static var cachedPath: String?
    private static var cachedImage: NSImage?

    static func image(for path: String) -> NSImage? {
        if path != cachedPath {
            cachedPath = path
            cachedImage = NSImage(contentsOfFile: path)
        }
        return cachedImage
    }
}

// MARK: - Clock drawing

private let fullCircle = 2 * Double.pi

/// Geometry of the clock, shared by all drawing routines.
private struct Dial {
    let center: CGPoint
    let radius: CGFloat   // radius of the face
    let side: CGFloat     // overall clock size; line widths and text scale with it

    /// A point `fraction` of the radius away from the center, at `angle`
    /// (radians clockwise from 12 o'clock).
    func point(_ angle: Double, _ fraction: CGFloat) -> CGPoint {
        CGPoint(x: center.x + CGFloat(sin(angle)) * radius * fraction,
                y: center.y - CGFloat(cos(angle)) * radius * fraction)
    }

    /// A point on the vertical axis, `fraction` of the radius below the center
    /// (negative = above), plus `line` rows of small text further down.
    func below(_ fraction: CGFloat, line: Int = 0) -> CGPoint {
        CGPoint(x: center.x, y: center.y + radius * fraction + CGFloat(line) * side * 0.085)
    }
}

struct ClockFace: View {
    @AppStorage(Pref.clockStyle) private var clockStyle = "analog"
    @AppStorage(Pref.use24Hour) private var use24Hour = false
    @AppStorage(Pref.digitalBold) private var digitalBold = false

    @AppStorage(Pref.showSeconds) private var showSeconds = true
    @AppStorage(Pref.showMinuteMarks) private var showMinuteMarks = true
    @AppStorage(Pref.showBorder) private var showBorder = true
    @AppStorage(Pref.showDay) private var showDay = false
    @AppStorage(Pref.showDate) private var showDate = false
    @AppStorage(Pref.dateDayOnly) private var dateDayOnly = false
    @AppStorage(Pref.showAMPM) private var showAMPM = false
    @AppStorage(Pref.showTimeZone) private var showTimeZone = false
    @AppStorage(Pref.hourMarks) private var hourMarks = "lines"
    @AppStorage(Pref.textFont) private var textFont = "rounded"
    @AppStorage(Pref.secondZone) private var secondZone = ""

    @AppStorage(Pref.faceColor) private var faceColor = StoredColor.white
    @AppStorage(Pref.faceOpacity) private var faceOpacity = 1.0
    @AppStorage(Pref.useFaceImage) private var useFaceImage = false
    @AppStorage(Pref.faceImagePath) private var faceImagePath = ""
    @AppStorage(Pref.handColor) private var handColor = StoredColor.black
    @AppStorage(Pref.handOpacity) private var handOpacity = 1.0
    @AppStorage(Pref.secondColor) private var secondColor = StoredColor.black
    @AppStorage(Pref.markColor) private var markColor = StoredColor.black
    @AppStorage(Pref.textColor) private var textColor = StoredColor.black
    @AppStorage(Pref.zoneColor) private var zoneColor = StoredColor.red

    @Environment(\.displayScale) private var displayScale

    private static func makeFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = format
        return formatter
    }
    private static let dayFormatter = makeFormatter("EEE")
    private static let dateFormatter = makeFormatter("MMM d")
    private static let dayOfMonthFormatter = makeFormatter("d")

    var body: some View {
        // Redraw once per second, aligned to whole-second boundaries
        TimelineView(.periodic(from: Date(timeIntervalSince1970: 0), by: 1)) { timeline in
            Canvas { ctx, size in
                draw(&ctx, size: size, date: timeline.date)
            }
        }
    }

    private func draw(_ ctx: inout GraphicsContext, size: CGSize, date: Date) {
        let side = min(size.width, size.height)
        let border = 1 / max(displayScale, 1)   // exactly one device pixel
        let dial = Dial(center: CGPoint(x: size.width / 2, y: size.height / 2),
                        radius: side / 2 - border / 2 - 2,
                        side: side)

        drawFace(&ctx, dial, border: border)
        if clockStyle == "digital" {
            drawDigital(&ctx, dial, date: date)
        } else {
            drawAnalog(&ctx, dial, date: date)
        }
    }

    // MARK: Time helpers

    /// Angle on the hour dial (12 or 24 hours around) for a time of day.
    private func hourAngle(hour: Int, minutes: Double) -> Double {
        let dialHours = use24Hour ? 24 : 12
        return (Double(hour % dialHours) + minutes / 60) / Double(dialHours) * fullCircle
    }

    /// Hour and minute in the second time zone, or nil if none is chosen.
    private func zoneTime(at date: Date) -> (hour: Int, minute: Int)? {
        guard !secondZone.isEmpty, let zone = TimeZone(identifier: secondZone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let t = calendar.dateComponents([.hour, .minute], from: date)
        return (t.hour ?? 0, t.minute ?? 0)
    }

    private func meridiem(forHour hour: Int) -> String { hour < 12 ? "AM" : "PM" }

    /// "9:05", or "09:05" in 24-hour format, with ":30" seconds if given.
    private static func digitalString(hour: Int, minute: Int, second: Int?, use24: Bool) -> String {
        let h = use24 ? String(format: "%02d", hour)
                      : String(hour % 12 == 0 ? 12 : hour % 12)
        var result = h + String(format: ":%02d", minute)
        if let second = second { result += String(format: ":%02d", second) }
        return result
    }

    /// Day of week and/or date on one line, then the time zone abbreviation on another.
    private func lowerLines(for date: Date) -> [String] {
        var parts: [String] = []
        if showDay { parts.append(Self.dayFormatter.string(from: date)) }
        if showDate {
            parts.append((dateDayOnly ? Self.dayOfMonthFormatter : Self.dateFormatter).string(from: date))
        }
        var lines = parts.isEmpty ? [] : [parts.joined(separator: " ").uppercased()]
        if showTimeZone {
            lines.append(TimeZone.current.abbreviation(for: date) ?? TimeZone.current.identifier)
        }
        return lines
    }

    // MARK: Drawing primitives

    private func fillDot(_ ctx: inout GraphicsContext, at pt: CGPoint, radius: CGFloat, color: Color) {
        ctx.fill(Path(ellipseIn: CGRect(x: pt.x - radius, y: pt.y - radius,
                                        width: radius * 2, height: radius * 2)),
                 with: .color(color))
    }

    private func strokeLine(_ ctx: inout GraphicsContext, from a: CGPoint, to b: CGPoint,
                            width: CGFloat, color: Color) {
        var p = Path()
        p.move(to: a)
        p.addLine(to: b)
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
    }

    /// A hand that tapers from `width` at the center to `tipWidth` at `length`.
    private func fillTaperedHand(_ ctx: inout GraphicsContext, _ dial: Dial, angle: Double,
                                 length: CGFloat, width: CGFloat, tipWidth: CGFloat, color: Color) {
        let c = dial.center
        let tip = dial.point(angle, length)
        let px = CGFloat(cos(angle))   // unit vector perpendicular to the hand
        let py = CGFloat(sin(angle))

        var p = Path()
        p.move(to: CGPoint(x: c.x + px * width / 2, y: c.y + py * width / 2))
        p.addLine(to: CGPoint(x: tip.x + px * tipWidth / 2, y: tip.y + py * tipWidth / 2))
        p.addLine(to: CGPoint(x: tip.x - px * tipWidth / 2, y: tip.y - py * tipWidth / 2))
        p.addLine(to: CGPoint(x: c.x - px * width / 2, y: c.y - py * width / 2))
        p.closeSubpath()
        ctx.fill(p, with: .color(color))
    }

    /// "rounded", "default", "serif" and "monospaced" are system designs;
    /// anything else is the name of an installed font family.
    private func labelFont(size: CGFloat, bold: Bool = false) -> Font {
        let weight: Font.Weight = bold ? .bold : .medium
        switch textFont {
        case "rounded":    return .system(size: size, weight: weight, design: .rounded)
        case "default":    return .system(size: size, weight: weight, design: .default)
        case "serif":      return .system(size: size, weight: weight, design: .serif)
        case "monospaced": return .system(size: size, weight: weight, design: .monospaced)
        default:
            let font = Font.custom(textFont, size: size)
            return bold ? font.bold() : font
        }
    }

    private func drawLabel(_ ctx: inout GraphicsContext, _ string: String, at pt: CGPoint,
                           dial: Dial, color: Color, scale: CGFloat = 0.065) {
        let label = Text(string)
            .font(labelFont(size: dial.side * scale))
            .foregroundColor(color)
        ctx.draw(label, at: pt, anchor: .center)
    }

    // MARK: Face

    /// The chosen image (scaled to fill the circle) or else the chosen color, plus the border.
    private func drawFace(_ ctx: inout GraphicsContext, _ dial: Dial, border: CGFloat) {
        let c = dial.center
        let r = dial.radius
        let face = Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2))

        if useFaceImage, !faceImagePath.isEmpty,
           let image = FaceImageCache.image(for: faceImagePath),
           image.size.width > 0, image.size.height > 0 {
            let scale = max(r * 2 / image.size.width, r * 2 / image.size.height)
            let w = image.size.width * scale
            let h = image.size.height * scale
            let rect = CGRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
            ctx.drawLayer { layer in
                layer.clip(to: face)
                layer.opacity = faceOpacity
                layer.draw(Image(nsImage: image), in: rect)
            }
        } else {
            ctx.fill(face, with: .color(faceColor.color.opacity(faceOpacity)))
        }

        if showBorder {
            ctx.stroke(face, with: .color(.black), lineWidth: border)
        }
    }

    // MARK: Analog

    private func drawAnalog(_ ctx: inout GraphicsContext, _ dial: Dial, date: Date) {
        let hour = Calendar.current.component(.hour, from: date)
        let textCol = textColor.color

        drawMarks(&ctx, dial)

        // Second time zone: a larger dot on the hour ring, moving like an hour hand
        if let zone = zoneTime(at: date) {
            let angle = hourAngle(hour: zone.hour, minutes: Double(zone.minute))
            fillDot(&ctx, at: dial.point(angle, 0.88), radius: dial.side * 0.026, color: zoneColor.color)
        }

        // Text goes under the hands
        if showAMPM && !use24Hour {
            drawLabel(&ctx, meridiem(forHour: hour), at: dial.below(-0.30), dial: dial, color: textCol)
        }
        for (index, line) in lowerLines(for: date).enumerated() {
            drawLabel(&ctx, line, at: dial.below(0.30, line: index), dial: dial, color: textCol)
        }

        drawHands(&ctx, dial, date: date)
    }

    /// Minute ticks, then hour marks: 12 of them, or 24 on a 24-hour dial.
    private func drawMarks(_ ctx: inout GraphicsContext, _ dial: Dial) {
        let color = markColor.color

        if showMinuteMarks {
            for minute in 0..<60 where minute % 5 != 0 {
                let angle = Double(minute) / 60 * fullCircle
                strokeLine(&ctx, from: dial.point(angle, 0.90), to: dial.point(angle, 0.95),
                           width: dial.side * 0.006, color: color)
            }
        }

        let count = use24Hour ? 24 : 12
        for i in 0..<count {
            // On a 24-hour dial the numbers go every two hours (24 at the top)
            let label: Int? = (use24Hour && i % 2 != 0) ? nil : (i == 0 ? count : i)
            drawHourMark(&ctx, dial, angle: Double(i) / Double(count) * fullCircle,
                         label: label, color: color)
        }
    }

    /// 4 -> "IV", 12 -> "XII", 24 -> "XXIV"
    private static func roman(_ number: Int) -> String {
        var remaining = number
        var result = ""
        for (value, symbol) in [(10, "X"), (9, "IX"), (5, "V"), (4, "IV"), (1, "I")] {
            while remaining >= value {
                result += symbol
                remaining -= value
            }
        }
        return result
    }

    /// One hour mark in the chosen style. `label` is the hour number, or nil for the
    /// odd hours of a 24-hour dial in Numbers or Roman mode, which get a small dot instead.
    private func drawHourMark(_ ctx: inout GraphicsContext, _ dial: Dial, angle: Double,
                              label: Int?, color: Color) {
        let side = dial.side
        switch hourMarks {
        case "dots":
            fillDot(&ctx, at: dial.point(angle, 0.86), radius: side * 0.014, color: color)
        case "numbers", "roman":
            if let label = label {
                let isRoman = hourMarks == "roman"
                let text = Text(isRoman ? Self.roman(label) : "\(label)")
                    .font(.system(size: side * (isRoman ? 0.095 : 0.115), weight: .semibold, design: .rounded))
                    .foregroundColor(color)
                ctx.draw(text, at: dial.point(angle, 0.76), anchor: .center)
            } else {
                fillDot(&ctx, at: dial.point(angle, 0.86), radius: side * 0.008, color: color)
            }
        default: // "lines"
            strokeLine(&ctx, from: dial.point(angle, 0.82), to: dial.point(angle, 0.95),
                       width: side * 0.018, color: color)
        }
    }

    /// Hour and minute hands (shared color and opacity), second hand and center cap.
    /// Whole seconds only, so the second hand ticks.
    private func drawHands(_ ctx: inout GraphicsContext, _ dial: Dial, date: Date) {
        let t = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let seconds = Double(t.second ?? 0)
        let minutes = Double(t.minute ?? 0) + seconds / 60

        // The hour and minute hands taper down to the second hand's width
        let secondWidth = dial.side * 0.007
        let handCol = handColor.color.opacity(handOpacity)
        fillTaperedHand(&ctx, dial, angle: hourAngle(hour: t.hour ?? 0, minutes: minutes),
                        length: 0.50, width: dial.side * 0.030, tipWidth: secondWidth, color: handCol)
        fillTaperedHand(&ctx, dial, angle: minutes / 60 * fullCircle,
                        length: 0.78, width: dial.side * 0.025, tipWidth: secondWidth, color: handCol)

        let secondCol = secondColor.color
        if showSeconds {
            let angle = seconds / 60 * fullCircle
            strokeLine(&ctx, from: dial.point(angle + Double.pi, 0.15), to: dial.point(angle, 0.88),
                       width: secondWidth, color: secondCol)
        }

        // The center cap matches the second hand
        fillDot(&ctx, at: dial.center, radius: dial.side * 0.02, color: secondCol)
    }

    // MARK: Digital

    private func drawDigital(_ ctx: inout GraphicsContext, _ dial: Dial, date: Date) {
        let textCol = textColor.color
        let t = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        let hour = t.hour ?? 0

        // The time itself, centered
        let timeString = Self.digitalString(hour: hour, minute: t.minute ?? 0,
                                            second: showSeconds ? (t.second ?? 0) : nil,
                                            use24: use24Hour)
        let timeText = Text(timeString)
            .font(labelFont(size: dial.side * (showSeconds ? 0.14 : 0.21), bold: digitalBold).monospacedDigit())
            .foregroundColor(textCol)
        ctx.draw(timeText, at: dial.below(-0.05), anchor: .center)

        // AM/PM above the time (12-hour only)
        if showAMPM && !use24Hour {
            drawLabel(&ctx, meridiem(forHour: hour), at: dial.below(-0.45), dial: dial, color: textCol)
        }

        // Second time zone as a smaller line of time in the dot's color
        var firstLine: CGFloat = 0.38
        if let zone = zoneTime(at: date) {
            let zoneString = Self.digitalString(hour: zone.hour, minute: zone.minute,
                                                second: nil, use24: use24Hour)
            drawLabel(&ctx, zoneString, at: dial.below(0.30), dial: dial,
                      color: zoneColor.color, scale: 0.08)
            firstLine = 0.52
        }

        // Day, date and time zone below
        for (index, line) in lowerLines(for: date).enumerated() {
            drawLabel(&ctx, line, at: dial.below(firstLine, line: index), dial: dial, color: textCol)
        }
    }
}

// MARK: - Color settings window

struct ColorRow: View {
    let title: String
    @Binding var color: StoredColor

    var body: some View {
        // The picker edits color only; opacity (where offered) has its own slider
        let binding = Binding<Color>(
            get: { color.color },
            set: { color = StoredColor($0) })

        HStack {
            Text(title)
            Spacer()
            ColorPicker(title, selection: binding, supportsOpacity: false)
                .labelsHidden()
        }
    }
}

struct OpacityRow: View {
    let title: String
    @Binding var value: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value * 100).rounded()))%")
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            Slider(value: $value, in: 0...1)
        }
    }
}

struct ColorSettingsView: View {
    @AppStorage(Pref.faceColor) private var faceColor = StoredColor.white
    @AppStorage(Pref.faceOpacity) private var faceOpacity = 1.0
    @AppStorage(Pref.useFaceImage) private var useFaceImage = false
    @AppStorage(Pref.faceImagePath) private var faceImagePath = ""
    @AppStorage(Pref.handColor) private var handColor = StoredColor.black
    @AppStorage(Pref.handOpacity) private var handOpacity = 1.0
    @AppStorage(Pref.secondColor) private var secondColor = StoredColor.black
    @AppStorage(Pref.markColor) private var markColor = StoredColor.black
    @AppStorage(Pref.textColor) private var textColor = StoredColor.black
    @AppStorage(Pref.zoneColor) private var zoneColor = StoredColor.red

    private func chooseFaceImage() {
        let panel = NSOpenPanel()
        panel.title = "Choose a face image"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            faceImagePath = url.path
            useFaceImage = true
        }
    }

    private func resetAll() {
        faceColor = .white
        faceOpacity = 1
        useFaceImage = false
        faceImagePath = ""
        handColor = .black
        handOpacity = 1
        secondColor = .black
        markColor = .black
        textColor = .black
        zoneColor = .red
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Face").font(.headline)
            ColorRow(title: "Color", color: $faceColor)
            OpacityRow(title: "Opacity", value: $faceOpacity)

            Toggle("Use image instead of color", isOn: $useFaceImage)
                .disabled(faceImagePath.isEmpty)
            HStack {
                Text(faceImagePath.isEmpty ? "No image chosen"
                                           : (faceImagePath as NSString).lastPathComponent)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Choose…") { chooseFaceImage() }
            }

            Divider()

            Text("Hour & Minute Hands").font(.headline)
            ColorRow(title: "Color", color: $handColor)
            OpacityRow(title: "Opacity", value: $handOpacity)

            Divider()

            Text("Second Hand").font(.headline)
            ColorRow(title: "Color", color: $secondColor)

            Divider()

            Text("Hour & Minute Marks").font(.headline)
            ColorRow(title: "Color", color: $markColor)

            Divider()

            Text("Text (Day, Date, AM/PM, Time Zone)").font(.headline)
            ColorRow(title: "Color", color: $textColor)

            Divider()

            Text("Second Time Zone Dot").font(.headline)
            ColorRow(title: "Color", color: $zoneColor)

            HStack {
                Spacer()
                Button("Reset All") { resetAll() }
            }
        }
        .padding(16)
        .frame(width: 300)
    }
}

// MARK: - Window

/// Hosting view that drags the window on left-click and shows the app menu on
/// right-click or control-click. It does both itself because NSHostingView consumes
/// mouse events, so the usual window-background dragging and `menu` property don't work.
final class ClockHostingView: NSHostingView<ClockFace> {
    var contextMenu: NSMenu?

    override func rightMouseDown(with event: NSEvent) {
        if let contextMenu = contextMenu {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let contextMenu = contextMenu {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
        } else {
            window?.performDrag(with: event)
        }
    }
}

final class ClockPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - App

/// The value a menu item stands for in a group where only one item is checked.
private struct Choice {
    let key: String     // the UserDefaults key it sets
    let value: String
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var panel: ClockPanel!
    private var clockView: ClockHostingView!
    private var statusItem: NSStatusItem!
    private var sizeMenu: NSMenu!
    private var clickThroughItem: NSMenuItem!
    private var loginItem: NSMenuItem!
    private var settingsWindow: NSWindow?
    private var choiceMenus: [String: NSMenu] = [:]   // preference key -> its radio-style menu

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)   // no Dock icon

        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            Pref.clockSize: 180,
            Pref.clockStyle: "analog",
            Pref.windowLayer: "floating",
            Pref.allSpaces: true,
            Pref.showSeconds: true,
            Pref.showMinuteMarks: true,
            Pref.showBorder: true,
            Pref.hourMarks: "lines",
            Pref.textFont: "rounded",
            Pref.secondZone: "",
        ])

        panel = ClockPanel(contentRect: NSRect(x: 0, y: 0, width: 180, height: 180),
                           styleMask: [.borderless, .nonactivatingPanel],
                           backing: .buffered,
                           defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        applyLayer(defaults.string(forKey: Pref.windowLayer) ?? "floating")
        applySpaces(defaults.bool(forKey: Pref.allSpaces))

        clockView = ClockHostingView(rootView: ClockFace())
        panel.contentView = clockView

        // Restore the position, then apply the saved size around the same center
        if !panel.setFrameUsingName("FloatingClock") { panel.center() }
        resizePanel(to: CGFloat(defaults.integer(forKey: Pref.clockSize)))
        panel.setFrameAutosaveName("FloatingClock")
        panel.orderFrontRegardless()

        buildMenu()
    }

    // MARK: Menu construction

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @discardableResult
    private func addSubmenu(_ title: String, to menu: NSMenu) -> NSMenu {
        let submenu = NSMenu(title: title)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        menu.addItem(item)
        return submenu
    }

    /// A checkable on/off item backed by a Bool preference.
    private func addToggle(_ title: String, key: String, to menu: NSMenu) {
        let item = makeItem(title, #selector(toggle(_:)))
        item.representedObject = key
        item.state = UserDefaults.standard.bool(forKey: key) ? .on : .off
        menu.addItem(item)
    }

    /// One item of a group where exactly one value of a String preference is checked.
    private func addChoice(_ title: String, key: String, value: String, to menu: NSMenu) {
        let item = makeItem(title, #selector(choose(_:)))
        item.representedObject = Choice(key: key, value: value)
        menu.addItem(item)
    }

    private func addChoiceSubmenu(_ title: String, key: String, choices: [(title: String, value: String)],
                                  to menu: NSMenu) -> NSMenu {
        let submenu = addSubmenu(title, to: menu)
        for choice in choices {
            addChoice(choice.title, key: key, value: choice.value, to: submenu)
        }
        choiceMenus[key] = submenu
        return submenu
    }

    private func buildMenu() {
        let defaults = UserDefaults.standard
        let menu = NSMenu()

        // Size
        sizeMenu = addSubmenu("Size", to: menu)
        for (title, side) in [("Small", 120), ("Medium", 180), ("Large", 280), ("Huge", 400)] {
            let item = makeItem(title, #selector(setSize(_:)))
            item.tag = side
            item.state = (side == defaults.integer(forKey: Pref.clockSize)) ? .on : .off
            sizeMenu.addItem(item)
        }

        menu.addItem(makeItem("Colors…", #selector(showColorSettings)))

        _ = addChoiceSubmenu("Clock Style", key: Pref.clockStyle,
                             choices: [("Analog", "analog"), ("Digital", "digital")], to: menu)

        let timeMenu = addSubmenu("Time Format", to: menu)
        addToggle("24-Hour Format", key: Pref.use24Hour, to: timeMenu)
        addToggle("Bold Digital Time", key: Pref.digitalBold, to: timeMenu)

        _ = addChoiceSubmenu("Hour Marks", key: Pref.hourMarks,
                             choices: [("Lines", "lines"), ("Dots", "dots"),
                                       ("Numbers", "numbers"), ("Roman Numerals", "roman")],
                             to: menu)

        // Text font: a few system styles, then every installed family
        let fontMenu = addChoiceSubmenu("Text Font", key: Pref.textFont,
                                        choices: [("Rounded", "rounded"), ("System", "default"),
                                                  ("Serif", "serif"), ("Monospaced", "monospaced")],
                                        to: menu)
        fontMenu.addItem(.separator())
        let allFonts = addSubmenu("All Fonts", to: fontMenu)
        for family in NSFontManager.shared.availableFontFamilies.sorted() {
            addChoice(family, key: Pref.textFont, value: family, to: allFonts)
        }

        // Second time zone: off, a few common cities, then every zone grouped by region
        let zoneMenu = addChoiceSubmenu("Second Time Zone", key: Pref.secondZone,
                                        choices: [("None", "")], to: menu)
        zoneMenu.addItem(.separator())
        for (title, id) in [("UTC", "UTC"), ("New York", "America/New_York"),
                            ("Chicago", "America/Chicago"), ("Denver", "America/Denver"),
                            ("Los Angeles", "America/Los_Angeles"), ("London", "Europe/London"),
                            ("Paris", "Europe/Paris"), ("Berlin", "Europe/Berlin"),
                            ("Dubai", "Asia/Dubai"), ("Kolkata", "Asia/Kolkata"),
                            ("Singapore", "Asia/Singapore"), ("Tokyo", "Asia/Tokyo"),
                            ("Sydney", "Australia/Sydney"), ("Auckland", "Pacific/Auckland")] {
            addChoice(title, key: Pref.secondZone, value: id, to: zoneMenu)
        }
        zoneMenu.addItem(.separator())
        let allZones = addSubmenu("All Time Zones", to: zoneMenu)
        var regionMenus: [String: NSMenu] = [:]
        for id in TimeZone.knownTimeZoneIdentifiers.sorted() {
            guard let slash = id.firstIndex(of: "/") else { continue }
            let region = String(id[..<slash])
            let place = String(id[id.index(after: slash)...]).replacingOccurrences(of: "_", with: " ")
            let regionMenu = regionMenus[region] ?? addSubmenu(region, to: allZones)
            regionMenus[region] = regionMenu
            addChoice(place, key: Pref.secondZone, value: id, to: regionMenu)
        }

        _ = addChoiceSubmenu("Window Layer", key: Pref.windowLayer,
                             choices: [("Floating (above other windows)", "floating"),
                                       ("Normal", "normal"),
                                       ("Desktop (behind all windows)", "desktop")],
                             to: menu)
        addToggle("Show on All Spaces", key: Pref.allSpaces, to: menu)

        let showMenu = addSubmenu("Show", to: menu)
        for (title, key) in [("Seconds (Second Hand)", Pref.showSeconds),
                             ("Minute Marks", Pref.showMinuteMarks),
                             ("Border", Pref.showBorder),
                             ("Day of Week", Pref.showDay),
                             ("Date", Pref.showDate),
                             ("Date: Day of Month Only", Pref.dateDayOnly),
                             ("AM/PM", Pref.showAMPM),
                             ("Time Zone", Pref.showTimeZone)] {
            addToggle(title, key: key, to: showMenu)
        }

        clickThroughItem = makeItem("Click-Through", #selector(toggleClickThrough))
        menu.addItem(clickThroughItem)
        addToggle("Hide Menu Bar Icon", key: Pref.hideMenuBarIcon, to: menu)

        loginItem = makeItem("Launch at Login", #selector(toggleLaunchAtLogin))
        menu.addItem(loginItem)
        menu.autoenablesItems = false   // so the login item can be disabled when unavailable
        menu.delegate = self            // refreshes the login item each time the menu opens
        refreshLoginItem()

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        for key in choiceMenus.keys { refreshChecks(for: key) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "clock", accessibilityDescription: "Floating Clock")
        statusItem.menu = menu
        statusItem.isVisible = !defaults.bool(forKey: Pref.hideMenuBarIcon)

        // The same menu opens on right-click, so it stays reachable with the icon hidden
        clockView.contextMenu = menu
    }

    // MARK: Menu actions

    /// Checkmark the item of a choice group that matches the stored value.
    private func refreshChecks(for key: String) {
        guard let root = choiceMenus[key] else { return }
        updateChecks(in: root, selected: UserDefaults.standard.string(forKey: key))
    }

    private func updateChecks(in menu: NSMenu, selected: String?) {
        for item in menu.items {
            if let choice = item.representedObject as? Choice {
                item.state = (choice.value == selected) ? .on : .off
            }
            if let submenu = item.submenu {
                updateChecks(in: submenu, selected: selected)
            }
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? Choice else { return }
        UserDefaults.standard.set(choice.value, forKey: choice.key)
        refreshChecks(for: choice.key)
        if choice.key == Pref.windowLayer { applyLayer(choice.value) }
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let value = !UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(value, forKey: key)
        sender.state = value ? .on : .off

        switch key {
        case Pref.allSpaces:
            applySpaces(value)
        case Pref.hideMenuBarIcon:
            if value { setClickThrough(false) }   // otherwise nothing could open the menu
            statusItem.isVisible = !value
        default:
            break   // the clock view reads every other toggle itself
        }
    }

    @objc private func setSize(_ sender: NSMenuItem) {
        resizePanel(to: CGFloat(sender.tag), animate: true)
        UserDefaults.standard.set(sender.tag, forKey: Pref.clockSize)
        for item in sizeMenu.items {
            item.state = (item.tag == sender.tag) ? .on : .off
        }
    }

    @objc private func toggleClickThrough() {
        if !panel.ignoresMouseEvents && UserDefaults.standard.bool(forKey: Pref.hideMenuBarIcon) {
            NSSound.beep()   // with the icon hidden, click-through would lock the menu away
            return
        }
        setClickThrough(!panel.ignoresMouseEvents)
    }

    private func setClickThrough(_ on: Bool) {
        panel.ignoresMouseEvents = on
        clickThroughItem.state = on ? .on : .off
    }

    @objc private func showColorSettings() {
        if settingsWindow == nil {
            let hosting = NSHostingView(rootView: ColorSettingsView())
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: hosting.fittingSize),
                                  styleMask: [.titled, .closable],
                                  backing: .buffered,
                                  defer: false)
            window.title = "Clock Colors"
            window.contentView = hosting
            window.isReleasedWhenClosed = false
            window.level = .floating     // stay above the floating clock
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    // MARK: Launch at login

    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshLoginItem()   // the user may have changed it in System Settings
    }

    private func refreshLoginItem() {
        if #available(macOS 13.0, *) {
            if Bundle.main.bundlePath.hasSuffix(".app") {
                loginItem.title = "Launch at Login"
                loginItem.isEnabled = true
                switch SMAppService.mainApp.status {
                case .enabled:          loginItem.state = .on
                case .requiresApproval: loginItem.state = .mixed
                default:                loginItem.state = .off
                }
                return
            }
            loginItem.title = "Launch at Login (needs the .app bundle)"
        } else {
            loginItem.title = "Launch at Login (needs macOS 13+)"
        }
        loginItem.isEnabled = false
        loginItem.state = .off
    }

    @objc private func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        let service = SMAppService.mainApp
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()   // the user must approve it there
            return
        }
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Couldn't change the login item"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        refreshLoginItem()
    }

    // MARK: Window settings

    /// Resize the clock to a square of `side` points, keeping its center in place.
    private func resizePanel(to side: CGFloat, animate: Bool = false) {
        var frame = panel.frame
        let center = NSPoint(x: frame.midX, y: frame.midY)
        frame.size = NSSize(width: side, height: side)
        frame.origin = NSPoint(x: center.x - side / 2, y: center.y - side / 2)
        panel.setFrame(frame, display: true, animate: animate)
    }

    private func applyLayer(_ layer: String) {
        switch layer {
        case "normal":
            panel.level = .normal
        case "desktop":
            // Just above the desktop icons, below every normal window
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        default:
            panel.level = .floating
        }
    }

    private func applySpaces(_ allSpaces: Bool) {
        panel.collectionBehavior = allSpaces
            ? [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            : [.fullScreenAuxiliary]
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
