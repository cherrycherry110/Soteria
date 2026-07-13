//
//  SurveyMapView.swift
//  Soteria
//
//  The app's only map: an auto-starting metric localization view. A person is
//  promoted onto the map only after SurveyEngine has latched a confident,
//  direct fix. Everyone else stays in the bottom "Not Localized" disclosure.
//  Located people remain at their last position after radio loss and turn
//  grey with a live last-seen timer inside their bubble.
//

import SwiftUI

private enum SurveyMapStyle {
    static let ringSpacing: CGFloat = 70
    static let ringOpacity: CGFloat = 0.10
    static let nodeRadius: CGFloat = 18       // smaller than the retired 26 pt mesh nodes
    static let nodeBorder: CGFloat = 2.5
    static let glowOpacity: CGFloat = 0.30
    static let glowBlur: CGFloat = 8
    static let labelFont: CGFloat = 12
}

/// Non-observable viewport state shared between Canvas drawing and gestures.
/// TimelineView already redraws the map, so publishing this would be overhead.
private final class SurveyViewport {
    var fitCenter = CGPoint.zero
    var fitScale: CGFloat = 20
    var locked = false
    var size = CGSize.zero
}

struct SurveyMapView: View {
    @ObservedObject var scanner: BLEScanner
    @ObservedObject var survey: SurveyEngine

    @State private var viewport = SurveyViewport()
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var lastDrag: CGSize?
    @State private var lastPinch: CGFloat?
    @State private var pinchActive = false
    @State private var selectedID: String?
    @State private var cardExpanded = true
    @State private var showNotLocalized = false

    private var bandsByID: [String: DiscoveredBand] {
        Dictionary(uniqueKeysWithValues: scanner.bands.map { ($0.id, $0) })
    }

    /// Only SOS people with a latched, reliable direct fix belong on the map.
    private var visibleEstimates: [BandLocationEstimate] {
        survey.localizedEstimates.values
            .filter { bandsByID[$0.id]?.isEmergency == true }
            .sorted { $0.id < $1.id }
    }

    /// SOS bands that are still gathering evidence, are ambiguous, or are
    /// known only through mesh relays remain explicitly listed off-map.
    private var notLocalizedBands: [DiscoveredBand] {
        scanner.bands
            .filter { $0.isEmergency && survey.localizedEstimates[$0.id] == nil }
            .sorted { mapLabel(for: $0) < mapLabel(for: $1) }
    }

    var body: some View {
        mapCanvas
            .background(Color(.systemGroupedBackground))
            .overlay(alignment: .top) { statusBar }
            .overlay(alignment: .topTrailing) { sideControls }
            .overlay(alignment: .bottomLeading) { notLocalizedPanel }
            .overlay(alignment: .bottom) { selectionCard }
            .onAppear {
                if survey.phase == .idle { survey.start(scanner: scanner) }
            }
    }

    // MARK: - Transform

    /// Screen-space symbol scale. Positions/ellipses already use the full map
    /// zoom; this gentler square-root curve keeps controls readable while
    /// still shrinking bubbles, labels, borders and icons when zoomed out.
    private var visualScale: CGFloat {
        min(1.65, max(0.45, sqrt(zoom)))
    }

    private func screenPoint(_ p: CGPoint) -> CGPoint {
        let s = viewport.fitScale * zoom
        let c = CGPoint(x: viewport.size.width / 2 + pan.width,
                        y: viewport.size.height / 2 + pan.height)
        return CGPoint(x: c.x + (p.x - viewport.fitCenter.x) * s,
                       y: c.y - (p.y - viewport.fitCenter.y) * s)
    }

    private func mapPoint(_ screen: CGPoint) -> CGPoint {
        let s = viewport.fitScale * zoom
        let c = CGPoint(x: viewport.size.width / 2 + pan.width,
                        y: viewport.size.height / 2 + pan.height)
        return CGPoint(x: viewport.fitCenter.x + (screen.x - c.x) / s,
                       y: viewport.fitCenter.y - (screen.y - c.y) / s)
    }

    private func updateFit(size: CGSize) {
        viewport.size = size
        guard !viewport.locked else { return }
        var minX = survey.phonePosition.x - 2, maxX = survey.phonePosition.x + 2
        var minY = survey.phonePosition.y - 2, maxY = survey.phonePosition.y + 2
        func include(_ p: CGPoint, margin: CGFloat = 0) {
            minX = min(minX, p.x - margin); maxX = max(maxX, p.x + margin)
            minY = min(minY, p.y - margin); maxY = max(maxY, p.y + margin)
        }
        for estimate in visibleEstimates {
            include(estimate.position,
                    margin: estimate.sigmaMajor * BandLocationEstimate.k95)
        }
        let pad: CGFloat = 3
        let w = maxX - minX + pad * 2
        let h = maxY - minY + pad * 2
        viewport.fitCenter = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        viewport.fitScale = min(150, max(3, min(size.width / w,
                                               (size.height - 150) / h)))
    }

    // MARK: - Canvas and gestures

    private var mapCanvas: some View {
        GeometryReader { geo in
            TimelineView(.periodic(from: .now, by: 0.15)) { timeline in
                Canvas { context, size in
                    let now = timeline.date
                    updateFit(size: size)
                    drawGrid(context: context, size: size)
                    drawRangeRings(context: context, size: size)
                    drawEstimates(context: context, now: now)
                    drawPhone(context: context)
                    drawScaleBar(context: context, size: size)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onChanged { value in
                        defer { lastDrag = value.translation }
                        guard let last = lastDrag else { viewport.locked = true; return }
                        guard !pinchActive else { return }
                        pan.width += value.translation.width - last.width
                        pan.height += value.translation.height - last.height
                    }
                    .onEnded { _ in lastDrag = nil }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { value in
                        pinchActive = true
                        viewport.locked = true
                        let previous = lastPinch ?? 1
                        lastPinch = value
                        let target = min(max(zoom * (value / previous), 0.2), 8)
                        let factor = target / zoom
                        zoom = target
                        pan.width *= factor
                        pan.height *= factor
                    }
                    .onEnded { _ in
                        lastPinch = nil
                        pinchActive = false
                    }
            )
            .onTapGesture(count: 2) { resetViewport() }
            .onTapGesture { location in
                let hit = hitTest(location)
                if hit != selectedID { cardExpanded = true }
                if hit != nil { showNotLocalized = false }
                withAnimation(.easeInOut(duration: 0.15)) { selectedID = hit }
            }
        }
    }

    private func resetViewport() {
        withAnimation(.easeInOut(duration: 0.25)) {
            zoom = 1
            pan = .zero
        }
        viewport.locked = false
        lastDrag = nil
        lastPinch = nil
    }

    private func hitTest(_ screen: CGPoint) -> String? {
        let tolerance = max(SurveyMapStyle.nodeRadius * visualScale, 34)
        var best: (id: String, distance: CGFloat)?
        for estimate in visibleEstimates {
            let p = screenPoint(estimate.position)
            let d = hypot(p.x - screen.x, p.y - screen.y)
            if d < tolerance && d < (best?.distance ?? .infinity) {
                best = (estimate.id, d)
            }
        }
        return best?.id
    }

    // MARK: - Drawing

    private func drawGrid(context: GraphicsContext, size: CGSize) {
        let s = viewport.fitScale * zoom
        guard s > 0.5 else { return }
        let candidates: [CGFloat] = [1, 2, 5, 10, 20, 50, 100]
        guard let spacing = candidates.first(where: { $0 * s >= 40 }) else { return }
        let topLeft = mapPoint(.zero)
        let bottomRight = mapPoint(CGPoint(x: size.width, y: size.height))
        let color = Color(.systemGray4).opacity(0.5)
        var x = (topLeft.x / spacing).rounded(.down) * spacing
        while x <= bottomRight.x {
            var path = Path()
            path.move(to: screenPoint(CGPoint(x: x, y: topLeft.y)))
            path.addLine(to: screenPoint(CGPoint(x: x, y: bottomRight.y)))
            context.stroke(path, with: .color(color),
                           lineWidth: max(0.35, 0.5 * visualScale))
            x += spacing
        }
        var y = (bottomRight.y / spacing).rounded(.down) * spacing
        while y <= topLeft.y {
            var path = Path()
            path.move(to: screenPoint(CGPoint(x: topLeft.x, y: y)))
            path.addLine(to: screenPoint(CGPoint(x: bottomRight.x, y: y)))
            context.stroke(path, with: .color(color),
                           lineWidth: max(0.35, 0.5 * visualScale))
            y += spacing
        }
    }

    /// Decorative range rings from the retired topology map, now centered on
    /// the survey phone position. They provide depth without drawing a trail.
    private func drawRangeRings(context: GraphicsContext, size: CGSize) {
        let phone = screenPoint(survey.phonePosition)
        let spacing = SurveyMapStyle.ringSpacing * visualScale
        var radius = spacing
        let reach = hypot(size.width, size.height)
        while radius < reach {
            let rect = CGRect(x: phone.x - radius, y: phone.y - radius,
                              width: radius * 2, height: radius * 2)
            context.stroke(Path(ellipseIn: rect),
                           with: .color(.blue.opacity(SurveyMapStyle.ringOpacity)),
                           lineWidth: max(0.5, visualScale))
            radius += spacing
        }
    }

    private func drawEstimates(context: GraphicsContext, now: Date) {
        let mapScale = viewport.fitScale * zoom
        let symbolScale = visualScale
        for estimate in visibleEstimates {
            guard let band = bandsByID[estimate.id] else { continue }
            let center = screenPoint(estimate.position)
            let disconnected = band.isLost || !band.isReachable
            let color: Color = disconnected ? Color(.systemGray) : .red

            let k = BandLocationEstimate.k95
            let nodeRadius = SurveyMapStyle.nodeRadius * symbolScale
            let rx = max(estimate.sigmaMajor * k * mapScale, nodeRadius)
            let ry = max(estimate.sigmaMinor * k * mapScale, nodeRadius)
            context.drawLayer { layer in
                layer.translateBy(x: center.x, y: center.y)
                layer.rotate(by: .radians(-estimate.orientation))
                let rect = CGRect(x: -rx, y: -ry, width: rx * 2, height: ry * 2)
                layer.fill(Path(ellipseIn: rect), with: .color(color.opacity(0.13)))
                layer.stroke(Path(ellipseIn: rect),
                             with: .color(color.opacity(0.65)),
                             lineWidth: max(0.7, 1.3 * symbolScale))
            }

            let disc = Path(ellipseIn: CGRect(x: center.x - nodeRadius,
                                              y: center.y - nodeRadius,
                                              width: nodeRadius * 2,
                                              height: nodeRadius * 2))
            context.drawLayer { layer in
                layer.addFilter(.shadow(color: color.opacity(SurveyMapStyle.glowOpacity),
                                        radius: SurveyMapStyle.glowBlur * symbolScale,
                                        y: 2 * symbolScale))
                layer.fill(disc, with: .color(color))
            }
            context.stroke(disc, with: .color(.white),
                           lineWidth: SurveyMapStyle.nodeBorder * symbolScale)

            if estimate.id == selectedID {
                let ring = nodeRadius + 4 * symbolScale
                context.stroke(Path(ellipseIn: CGRect(x: center.x - ring,
                                                       y: center.y - ring,
                                                       width: ring * 2,
                                                       height: ring * 2)),
                               with: .color(.primary),
                               lineWidth: max(1, 2 * symbolScale))
            }

            if disconnected {
                let elapsed = max(0, Int(now.timeIntervalSince(band.lastSeen)))
                let timer = Text(compactDuration(elapsed))
                    .font(.system(size: max(7, 9 * symbolScale),
                                  weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                context.draw(context.resolve(timer), at: center)
            } else {
                let icon = Text(Image(systemName: "person.fill"))
                    .font(.system(size: 14 * symbolScale, weight: .semibold))
                    .foregroundStyle(.white)
                context.draw(context.resolve(icon), at: center)
            }

            let title = Text(mapLabel(for: band))
                .font(.system(size: max(7, SurveyMapStyle.labelFont * symbolScale),
                              weight: .semibold))
                .foregroundStyle(disconnected ? Color(.secondaryLabel) : Color(.label))
            context.draw(context.resolve(title),
                         at: CGPoint(x: center.x,
                                     y: center.y + nodeRadius + 4 * symbolScale),
                         anchor: .top)

            if symbolScale >= 0.65 {
                let detail = Text("±\(Int(estimate.confidenceRadius.rounded())) m")
                    .font(.system(size: 9 * symbolScale, design: .monospaced))
                    .foregroundStyle(Color(.secondaryLabel))
                context.draw(context.resolve(detail),
                             at: CGPoint(x: center.x,
                                         y: center.y + nodeRadius + 19 * symbolScale),
                             anchor: .top)
            }
        }
    }

    private func drawPhone(context: GraphicsContext) {
        let p = screenPoint(survey.phonePosition)
        let scale = visualScale
        if let heading = survey.phoneHeading {
            let a = -heading
            var wedge = Path()
            wedge.move(to: p)
            wedge.addArc(center: p, radius: 30 * scale,
                         startAngle: .radians(a - 0.45),
                         endAngle: .radians(a + 0.45), clockwise: false)
            wedge.closeSubpath()
            context.fill(wedge, with: .color(.blue.opacity(0.22)))
        }

        let radius = SurveyMapStyle.nodeRadius * scale
        let disc = Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius,
                                          width: radius * 2, height: radius * 2))
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: Color.blue.opacity(0.3),
                                    radius: 8 * scale, y: 2 * scale))
            layer.fill(disc, with: .color(.blue))
        }
        context.stroke(disc, with: .color(.white),
                       lineWidth: SurveyMapStyle.nodeBorder * scale)
        let icon = Text(Image(systemName: "iphone"))
            .font(.system(size: 14 * scale, weight: .medium))
            .foregroundStyle(.white)
        context.draw(context.resolve(icon), at: p)
        let label = Text("You")
            .font(.system(size: max(7, SurveyMapStyle.labelFont * scale),
                          weight: .semibold))
            .foregroundStyle(Color(.label))
        context.draw(context.resolve(label),
                     at: CGPoint(x: p.x, y: p.y + radius + 4 * scale),
                     anchor: .top)
    }

    private func drawScaleBar(context: GraphicsContext, size: CGSize) {
        let s = viewport.fitScale * zoom
        let candidates: [CGFloat] = [1, 2, 5, 10, 20, 50, 100]
        guard let len = candidates.last(where: { $0 * s <= 140 }) ?? candidates.first,
              len * s >= 20 else { return }
        let w = len * s
        let x0: CGFloat = 16
        let y0 = size.height - 78
        var path = Path()
        path.move(to: CGPoint(x: x0, y: y0))
        path.addLine(to: CGPoint(x: x0 + w, y: y0))
        path.move(to: CGPoint(x: x0, y: y0 - 5 * visualScale))
        path.addLine(to: CGPoint(x: x0, y: y0 + 5 * visualScale))
        path.move(to: CGPoint(x: x0 + w, y: y0 - 5 * visualScale))
        path.addLine(to: CGPoint(x: x0 + w, y: y0 + 5 * visualScale))
        context.stroke(path, with: .color(Color(.label).opacity(0.6)),
                       lineWidth: max(0.8, 1.4 * visualScale))
        let label = Text("\(Int(len)) m")
            .font(.system(size: max(7, 10 * visualScale),
                          weight: .medium, design: .monospaced))
            .foregroundStyle(Color(.secondaryLabel))
        context.draw(context.resolve(label),
                     at: CGPoint(x: x0 + w / 2, y: y0 - 8 * visualScale),
                     anchor: .bottom)
    }

    // MARK: - Overlays

    private var statusBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Label(survey.phase == .running ? survey.poseQuality.label : "Results frozen",
                      systemImage: survey.phase == .running
                        ? survey.poseQuality.symbol : "pause.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: Capsule())
                if survey.phase == .running, let started = survey.startedAt {
                    Text(started, style: .timer)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.regularMaterial, in: Capsule())
                }
                Spacer()
            }
            if let hint = survey.statusHint {
                Text(hint)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.regularMaterial, in: Capsule())
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    @ViewBuilder
    private var sideControls: some View {
        VStack(spacing: 10) {
            if zoom != 1 || pan != .zero || viewport.locked {
                Button { resetViewport() } label: {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 17, weight: .medium))
                        .padding(10)
                        .background(.regularMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.quaternary))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Reset map view")
            }
            if let north = survey.northAngle {
                Image(systemName: "location.north.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.red)
                    .rotationEffect(.radians(Double(.pi / 2 - north)))
                    .padding(9)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(.quaternary))
                    .accessibilityLabel("North direction")
            }
        }
        .padding(.trailing, 12)
        .padding(.top, 72)
    }

    @ViewBuilder
    private var notLocalizedPanel: some View {
        if !notLocalizedBands.isEmpty {
            DisclosureGroup(isExpanded: $showNotLocalized) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(notLocalizedBands) { band in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(mapLabel(for: band))
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(notLocalizedReason(for: band))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "location.slash.fill")
                    Text("Not Localized")
                        .fontWeight(.semibold)
                    Spacer()
                    Text("\(notLocalizedBands.count)")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(width: 240)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.12), radius: 7, y: 2)
            .padding(.leading, 12)
            .padding(.bottom, 12)
        }
    }

    private func notLocalizedReason(for band: DiscoveredBand) -> String {
        if band.isLost || !band.isReachable { return "Connection lost" }
        if band.hops > 0 || !band.canConnect { return "Mesh only" }
        guard let estimate = survey.estimates[band.id] else { return "Collecting data" }
        if estimate.viaMesh { return "Mesh estimate" }
        if estimate.sampleCount < 12 { return "\(estimate.sampleCount) points" }
        if estimate.isAmbiguous { return "Needs another angle" }
        return "Low confidence"
    }

    @ViewBuilder
    private var selectionCard: some View {
        if let id = selectedID,
           let estimate = survey.localizedEstimates[id],
           let band = bandsByID[id] {
            VStack(alignment: .leading, spacing: 6) {
                BandRow(
                    band: band,
                    isExpanded: cardExpanded,
                    onTap: { cardExpanded.toggle() },
                    onSearch: { scanner.blink(band: band) }
                )
                surveyStats(for: estimate)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.15), radius: 8, y: 2)
            .padding(.horizontal, 12)
            .padding(.bottom, 72) // keep the bottom-right list switch reachable
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private func surveyStats(for estimate: BandLocationEstimate) -> some View {
        HStack(spacing: 12) {
            Label("±\(Int(estimate.confidenceRadius.rounded())) m (95%)",
                  systemImage: "scope")
            Label("\(estimate.sampleCount) samples", systemImage: "waveform.path")
            if let trend = survey.rssiTrend(for: estimate.id) {
                let warmer = trend.deltaDb > 1.5
                let colder = trend.deltaDb < -1.5
                Label("\(trend.bars)/10 \(warmer ? "warmer" : colder ? "colder" : "steady")",
                      systemImage: warmer ? "arrow.up.right"
                        : colder ? "arrow.down.right" : "arrow.right")
                    .foregroundStyle(warmer ? .green : colder ? .orange : .secondary)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func mapLabel(for band: DiscoveredBand) -> String {
        if band.isEmergency, let identity = band.identity {
            return identity.abbreviatedName
        }
        return band.id
    }

    private func compactDuration(_ seconds: Int) -> String {
        switch max(0, seconds) {
        case 0..<60: return "\(seconds)s"
        case 60..<3_600: return "\(seconds / 60)m"
        case 3_600..<86_400: return "\(seconds / 3_600)h"
        default: return "\(seconds / 86_400)d"
        }
    }
}

#Preview {
    SurveyMapView(scanner: BLEScanner(), survey: SurveyEngine())
}
