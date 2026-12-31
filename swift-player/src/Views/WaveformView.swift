import SwiftUI

@MainActor
private final class WaveformScratch {
    var snapL = [Float](repeating: 0, count: WaveformBuffer.capacity)
    var snapR = [Float](repeating: 0, count: WaveformBuffer.capacity)
}

struct WaveformView: View {
    let waveform: WaveformBuffer
    let isPlaying: Bool
    @State private var scratch = WaveformScratch()

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isPlaying)) { context in
            Canvas { ctx, size in
                _ = context.date

                waveform.copySnapshot(intoL: &scratch.snapL, intoR: &scratch.snapR)
                let count = scratch.snapL.count
                guard count > 1 else { return }

                let w = size.width
                let h = size.height
                let midY = h * 0.5
                let amp  = midY * 0.9

                ctx.fill(
                    Path(CGRect(origin: .zero, size: size)),
                    with: .color(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                )

                func drawChannel(peaks: [Float], color: Color) {
                    var topLine = Path()
                    var fillPath = Path()
                    let denom = CGFloat(count - 1)
                    for i in 0 ..< count {
                        let x = CGFloat(i) / denom * w
                        let y = midY - CGFloat(peaks[i]) * amp
                        let pt = CGPoint(x: x, y: y)
                        if i == 0 {
                            topLine.move(to: pt)
                            fillPath.move(to: pt)
                        } else {
                            topLine.addLine(to: pt)
                            fillPath.addLine(to: pt)
                        }
                    }
                    for i in stride(from: count - 1, through: 0, by: -1) {
                        let x = CGFloat(i) / denom * w
                        let y = midY + CGFloat(peaks[i]) * amp
                        fillPath.addLine(to: CGPoint(x: x, y: y))
                    }
                    fillPath.closeSubpath()
                    ctx.fill(fillPath, with: .color(color.opacity(0.25)))
                    ctx.stroke(topLine, with: .color(color.opacity(0.8)), lineWidth: 1)
                }

                drawChannel(peaks: scratch.snapL, color: .blue)
                drawChannel(peaks: scratch.snapR, color: .green)

                var centre = Path()
                centre.move(to: CGPoint(x: 0, y: midY))
                centre.addLine(to: CGPoint(x: w, y: midY))
                ctx.stroke(
                    centre,
                    with: .color(Color.secondary.opacity(0.2)),
                    lineWidth: 0.5
                )
            }
            .clipShape(.rect(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
            )
            .opacity(isPlaying ? 1.0 : 0.4)
            .animation(.easeOut(duration: 0.3), value: isPlaying)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Stereo audio waveform")
            .accessibilityValue(isPlaying ? "Active" : "Idle")
        }
    }
}
