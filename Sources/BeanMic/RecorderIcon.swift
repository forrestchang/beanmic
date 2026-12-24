// SPDX-License-Identifier: Apache-2.0
import AppKit

/// A template mask lets AppKit choose the foreground for the current menu bar.
enum RecorderIcon: CaseIterable {
    case ready, active, interrupted, disconnected

    static func batteryHint(recorder: Int?, recorderCharging: Bool, chargingCase: Int?, caseCharging: Bool) -> String? {
        var parts: [String] = []
        if let recorder, !recorderCharging, (0..<20).contains(recorder) {
            parts.append("录音豆 \(recorder)%")
        }
        if let chargingCase, !caseCharging, (0..<20).contains(chargingCase) {
            parts.append("充电盒 \(chargingCase)%")
        }
        return parts.isEmpty ? nil : "电量不足 · " + parts.joined(separator: " · ")
    }

    func image(batteryHint: String? = nil) -> NSImage {
        let label: String
        switch self {
        case .ready: label = "就绪"
        case .active: label = "收音中"
        case .interrupted: label = "音频中断"
        case .disconnected: label = "未连接"
        }
        let low = batteryHint != nil
        let size = NSSize(width: low ? 28 : 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            self.draw(in: ctx)
            if low { Self.drawLowBattery(in: ctx) }
            ctx.endTransparencyLayer()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "BeanMic · " + label + (batteryHint.map { " · " + $0 } ?? "")
        return image
    }

    /// Overlap only the rim so a power warning never obscures the waveform or !.
    private static func drawLowBattery(in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let body = CGRect(x: 15, y: 1.25, width: 10.5, height: 6.5)
        ctx.setBlendMode(.clear)
        ctx.addPath(CGPath(roundedRect: body.insetBy(dx: -1.8, dy: -1.8),
                           cornerWidth: 3, cornerHeight: 3, transform: nil))
        ctx.fillPath()
        ctx.setBlendMode(.normal)
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.setLineWidth(1.35)
        ctx.addPath(CGPath(roundedRect: body, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil))
        ctx.strokePath()
        ctx.fill(CGRect(x: 16.5, y: 2.75, width: 2, height: 3.5))
        ctx.fill(CGRect(x: 26.7, y: 3.25, width: 1.25, height: 2.5))
    }

    private func draw(in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(gray: 0, alpha: 1)
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.setLineCap(.round)
        func line(_ a: CGPoint, _ b: CGPoint, width: CGFloat) {
            ctx.setLineWidth(width)
            ctx.move(to: a)
            ctx.addLine(to: b)
            ctx.strokePath()
        }

        let face = CGRect(x: 1, y: 1.25, width: 14, height: 14)
        let filled = self == .active || self == .interrupted
        ctx.setLineWidth(1.5)
        ctx.strokeEllipse(in: face)
        if filled { ctx.fillEllipse(in: face) }
        // Leave a narrow gap so the raised key stays distinct at menu bar size.
        line(CGPoint(x: 14.75, y: 15.5), CGPoint(x: 16.75, y: 12.75), width: 2.25)

        if self == .disconnected {
            let start = CGPoint(x: 1.7, y: 16.3), end = CGPoint(x: 16.3, y: 1.7)
            ctx.setBlendMode(.clear)
            line(start, end, width: 4)
            ctx.setBlendMode(.normal)
            line(start, end, width: 1.7)
            return
        }
        ctx.translateBy(x: face.midX, y: face.midY)
        if filled { ctx.setBlendMode(.clear) }
        if self == .interrupted {
            line(CGPoint(x: 0, y: -0.6), CGPoint(x: 0, y: 4), width: 2.2)
            ctx.fillEllipse(in: CGRect(x: -1.2, y: -4.8, width: 2.4, height: 2.4))
        } else {
            ctx.rotate(by: -.pi / 14)
            for (i, height) in [1.6, 4.8, 8.0, 4.8, 1.6].enumerated() {
                let x = CGFloat(i - 2) * 2.35
                line(CGPoint(x: x, y: -height / 2), CGPoint(x: x, y: height / 2), width: 1.5)
            }
        }
    }
}
