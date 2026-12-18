import SwiftUI

/// A visual scorecard for one signed-out image. The predicted point never drives a click.
struct LogoComparisonView: View {
    let comparison: LogoComparison
    private let mint = Color(red: 0.40, green: 0.92, blue: 0.70)
    private let amber = Color(red: 1, green: 0.66, blue: 0.23)

    private func duration(_ ms: Double) -> String {
        if ms < 1 { return String(format: "%.2f ms", ms) }
        if ms < 1000 { return String(format: "%.1f ms", ms) }
        return String(format: "%.2f s", ms / 1000)
    }

    var body: some View {
        let sample = comparison.sample
        let near = !comparison.hit && comparison.usefulCue
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(comparison.hit ? "Inside the logo" : (near ? "Near the logo" : "Outside the logo"),
                      systemImage: comparison.hit ? "checkmark.circle.fill" : (near ? "scope" : "exclamationmark.circle"))
                    .foregroundStyle(comparison.hit ? mint : amber)
                    .font(.headline)
                Text(String(format: "%.1f px from center", comparison.errorPixels))
                    .monospacedDigit()
                Spacer()
                Text("Page and image  " + duration(sample.preparationMS))
                    .foregroundStyle(.secondary)
            }
            if !comparison.hit {
                Text(String(format: "%.1f px outside the logo. “Near” allows %.1f px beyond the edge (25%% of the shorter side).",
                            comparison.distanceOutsidePixels, comparison.cueMarginPixels))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            if let image = NSImage(data: sample.png) {
                let width = CGFloat(sample.width)
                let height = CGFloat(sample.height)
                // Include both markers in the detail view, even when the prediction misses.
                let shown = min(height, max(width * 0.12, max(sample.target.maxY, comparison.point.y) + width * 0.03))
                GeometryReader { geo in
                    let scale = min(geo.size.width / width, geo.size.height / shown)
                    let offset = (geo.size.width - scale * width) / 2
                    let center = CGPoint(x: offset + sample.target.midX * scale, y: sample.target.midY * scale)
                    let point = CGPoint(x: offset + comparison.point.x * scale, y: comparison.point.y * scale)
                    let diameter = max(sample.target.width, sample.target.height) * scale + 9
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: image)
                            .resizable().frame(width: width * scale, height: height * scale)
                            .offset(x: offset)
                        Circle().stroke(mint, lineWidth: 2.5)
                            .frame(width: diameter, height: diameter)
                            .shadow(color: .black, radius: 1).shadow(color: mint, radius: 5)
                            .position(center)
                        Circle().fill(amber)
                            .overlay(Circle().stroke(.black.opacity(0.78), lineWidth: 1.5))
                            .frame(width: 11, height: 11).position(point)
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .clipped()
                }
                .frame(height: min(238, max(106, 850 * shown / width)))
                .background(Color.black.opacity(0.45))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            }
            HStack(spacing: 10) {
                Label("Page lookup", systemImage: "circle").foregroundStyle(mint)
                Text(duration(sample.lookupMS))
                Divider().frame(height: 14).padding(.horizontal, 4)
                Label(comparison.model, systemImage: "circle.fill")
                    .foregroundStyle(amber).lineLimit(1).truncationMode(.middle)
                Text(duration(comparison.requestMS) + " round trip")
                Spacer()
                Text("\(sample.width) × \(sample.height)").foregroundStyle(.secondary)
            }
            .monospacedDigit()
        }
        .font(.callout)
        .padding(14)
        .background(.black.opacity(0.20), in: RoundedRectangle(cornerRadius: 12))
    }
}
