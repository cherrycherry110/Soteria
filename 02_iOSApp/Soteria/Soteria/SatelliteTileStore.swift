//
//  SatelliteTileStore.swift
//  Soteria
//
//  Web-fetched satellite imagery for the survey map (v1.8, multi-source
//  since v1.10). Tiles come from public imagery services at display time —
//  nothing is bundled with the app and nothing is pre-downloaded, so the
//  binary stays small; a bounded URLCache plus a small decoded-tile LRU keep
//  repeat visits cheap and memory flat. This file is sources + fetch +
//  cache + Web Mercator math only — the survey-frame geo-referencing
//  (northAngle, GPS origin) stays in SurveyMapView next to the grid it must
//  agree with.
//

import UIKit
import Combine   // ObservableObject — held as a @StateObject by SurveyMapView

/// Slippy-map tile address (Web Mercator / EPSG:3857, XYZ scheme).
struct SatelliteTileKey: Hashable {
    let z: Int
    let x: Int
    let y: Int
}

/// Web Mercator tile arithmetic. Pure functions, no state.
enum WebMercator {
    /// Ground resolution in metres per tile pixel at the equator, zoom 0
    /// (256 px tiles): earth circumference / 256.
    static let equatorResolution = 156_543.033_92

    /// Full EPSG:3857 world span in projected metres (earth circumference).
    static let worldSpan = 40_075_016.685_578_49

    /// Fractional tile coordinates of a geographic point at zoom `z`.
    static func tileXY(latitude: Double, longitude: Double,
                       z: Int) -> (x: Double, y: Double) {
        let n = Double(1 << z)
        let x = (longitude + 180) / 360 * n
        let latR = max(-85.05112878, min(85.05112878, latitude)) * .pi / 180
        let y = (1 - asinh(tan(latR)) / .pi) / 2 * n
        return (x, y)
    }

    /// Geographic coordinate of a tile-grid position (fractions address
    /// points inside a tile; whole numbers its NW corner).
    static func coordinate(x: Double, y: Double,
                           z: Int) -> (latitude: Double, longitude: Double) {
        let n = Double(1 << z)
        let lon = x / n * 360 - 180
        let lat = atan(sinh(.pi * (1 - 2 * y / n))) * 180 / .pi
        return (lat, lon)
    }

    /// A tile's bounds in projected EPSG:3857 metres, as a WMS 1.3.0 BBOX
    /// string (x-min,y-min,x-max,y-max — that axis order for 3857).
    static func bbox3857(_ key: SatelliteTileKey) -> String {
        let n = Double(1 << key.z)
        let x0 = -worldSpan / 2 + Double(key.x) * worldSpan / n
        let y1 = worldSpan / 2 - Double(key.y) * worldSpan / n
        return "\(x0),\(y1 - worldSpan / n),\(x0 + worldSpan / n),\(y1)"
    }
}

/// One imagery endpoint. The registry below prefers regional open-data
/// orthophoto services (fresher AND finer than the global mosaic where they
/// exist — verified by live probes 2026-07-26) and always appends Esri as
/// the world-wide fallback. Every source is fetched at display time only;
/// per-tile fallback in the draw loop walks this list in order.
struct SatelliteTileSource {
    let id: String              // cache-key namespace; keep stable
    let attribution: String
    let maxZ: Int               // finest LOD worth requesting (probed)
    let coverage: (latMin: Double, latMax: Double,
                   lonMin: Double, lonMax: Double)?   // nil = global
    let makeURL: (SatelliteTileKey) -> URL?

    func covers(latitude: Double, longitude: Double) -> Bool {
        guard let box = coverage else { return true }
        return latitude >= box.latMin && latitude <= box.latMax
            && longitude >= box.lonMin && longitude <= box.lonMax
    }

    private static func xyz(_ template: String) -> (SatelliteTileKey) -> URL? {
        { key in
            URL(string: template
                .replacingOccurrences(of: "{z}", with: String(key.z))
                .replacingOccurrences(of: "{x}", with: String(key.x))
                .replacingOccurrences(of: "{y}", with: String(key.y)))
        }
    }

    /// WMS GetMap emulating an XYZ tile: any bbox renders as a 256 px tile,
    /// which lets plain WMS state services (Bavaria, NRW) feed the same
    /// pipeline. Outside their coverage they return a blank white JPEG —
    /// the content-based no-data detector catches it and the draw loop
    /// falls through to the next source.
    private static func wms(_ endpoint: String,
                            layers: String) -> (SatelliteTileKey) -> URL? {
        { key in
            URL(string: "\(endpoint)?SERVICE=WMS&REQUEST=GetMap&VERSION=1.3.0"
                + "&LAYERS=\(layers)&STYLES=&CRS=EPSG:3857"
                + "&BBOX=\(WebMercator.bbox3857(key))"
                + "&WIDTH=256&HEIGHT=256&FORMAT=image/jpeg")
        }
    }

    /// Global fallback. Regional max LOD varies (~z19–23); above it the
    /// service serves an HTTP-200 "Map data not yet available" placeholder
    /// caught by content.
    static let esri = SatelliteTileSource(
        id: "esri",
        attribution: "Esri, Maxar, Earthstar Geographics",
        maxZ: 22,
        coverage: nil,
        makeURL: xyz("https://services.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}"))

    /// Regional open-data orthophotos, preferred over Esri inside their
    /// boxes. Coverage boxes deliberately overlap at borders — a source
    /// answers blank/404 off its actual footprint and the per-tile fallback
    /// moves on, so a generous box only costs one cached miss.
    static let regionals: [SatelliteTileSource] = [
        SatelliteTileSource(
            id: "by",
            attribution: "© Bayerische Vermessungsverwaltung (DOP20)",
            maxZ: 20,
            coverage: (47.2, 50.6, 8.9, 13.95),
            makeURL: wms("https://geoservices.bayern.de/od/wms/dop/v1/dop20",
                         layers: "by_dop20c")),
        SatelliteTileSource(
            id: "nrw",
            attribution: "© Geobasis NRW (DOP)",
            maxZ: 20,
            coverage: (50.3, 52.55, 5.85, 9.5),
            makeURL: wms("https://www.wms.nrw.de/geobasis/wms_nw_dop",
                         layers: "nw_dop_rgb")),
        SatelliteTileSource(
            id: "ch",
            attribution: "© swisstopo (SWISSIMAGE)",
            maxZ: 20,
            coverage: (45.8, 47.85, 5.9, 10.6),
            makeURL: xyz("https://wmts.geo.admin.ch/1.0.0/ch.swisstopo.swissimage/default/current/3857/{z}/{x}/{y}.jpeg")),
        SatelliteTileSource(
            id: "at",
            attribution: "© basemap.at",
            maxZ: 20,
            coverage: (46.3, 49.05, 9.5, 17.2),
            makeURL: xyz("https://mapsneu.wien.gv.at/basemap/bmaporthofoto30cm/normal/google3857/{z}/{y}/{x}.jpeg")),
        SatelliteTileSource(
            id: "nl",
            attribution: "© PDOK Luchtfoto (CC-BY 4.0)",
            maxZ: 21,
            coverage: (50.7, 53.65, 3.3, 7.25),
            makeURL: xyz("https://service.pdok.nl/hwh/luchtfotorgb/wmts/v1_0/Actueel_orthoHR/EPSG:3857/{z}/{x}/{y}.jpeg")),
    ]

    /// Preference-ordered source list for a survey origin: matching
    /// regionals first, Esri always last.
    static func sources(latitude: Double,
                        longitude: Double) -> [SatelliteTileSource] {
        regionals.filter { $0.covers(latitude: latitude, longitude: longitude) }
            + [esri]
    }
}

/// Decoded-tile cache + fetcher. Main-thread only — the 60 Hz Canvas closure
/// is the sole caller; downloads decode off-main and land back on the main
/// queue. Deliberately NOT observable: the TimelineView already redraws the
/// map every frame, so a tile that arrives simply shows on the next one
/// (same reasoning as SurveyViewport).
// ObservableObject with nothing published: SurveyMapView holds it as a
// @StateObject purely so SwiftUI creates it ONCE (see the gotcha there);
// tiles are read by the canvas at draw time and never drive invalidation.
final class SatelliteTileStore: ObservableObject {
    private struct CacheKey: Hashable {
        let source: String
        let z: Int
        let x: Int
        let y: Int
        init(_ source: SatelliteTileSource, _ key: SatelliteTileKey) {
            self.source = source.id; z = key.z; x = key.x; y = key.y
        }
    }

    private struct Entry {
        let image: CGImage
        var lastUsed: Date
    }

    private var tiles: [CacheKey: Entry] = [:]
    private var inflight: Set<CacheKey> = []
    private var failedAt: [CacheKey: Date] = [:]
    // No imagery from this source at this LOD here: a 404, any other 4xx
    // (swisstopo 400s above its max LOD), the Esri HTTP-200 "Map data not
    // yet available" placeholder, or a WMS blank-white off-coverage tile
    // (both caught by content — see isPlaceholder). Permanent for the
    // session; the draw loop's next source or coarser level covers instead.
    private var missing: Set<CacheKey> = []
    private let session: URLSession
    // Per-source circuit breaker: offline, every visible tile of every
    // source used to cycle through the in-flight slots with 15 s timeouts
    // for as long as the toggle was on. After `sourceTripAfter` consecutive
    // transient failures a source rests for `sourceRestFor`.
    private var sourceFailures: [String: Int] = [:]
    private var sourceRestUntil: [String: Date] = [:]
    private static let sourceTripAfter = 6
    private static let sourceRestFor: TimeInterval = 60

    // Decoded RGB tiles are ~256 KB each, so 100 ≈ 25 MB ceiling; evict the
    // least recently DRAWN first. The URLCache below keeps evicted tiles one
    // cheap re-decode away instead of a network round trip.
    private static let capacity = 100
    private static let evictTo = 70
    private static let maxInflight = 6
    private static let retryAfter: TimeInterval = 20

    init() {
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 4 << 20,
                                   diskCapacity: 96 << 20,
                                   diskPath: "SatelliteTiles")
        // Imagery tiles are immutable in practice; skip revalidation round
        // trips — at a rescue site every request competes for a link that may
        // barely exist.
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)
    }

    /// The tile if already decoded; otherwise kicks off a bounded background
    /// fetch and returns nil — the caller draws nothing there this frame.
    func image(for key: SatelliteTileKey,
               from source: SatelliteTileSource) -> CGImage? {
        let cacheKey = CacheKey(source, key)
        if var entry = tiles[cacheKey] {
            entry.lastUsed = Date()
            tiles[cacheKey] = entry
            return entry.image
        }
        fetch(key, source: source, cacheKey: cacheKey)
        return nil
    }

    /// Known-permanently-absent — lets the draw loop fall through to its
    /// next source (or level) immediately instead of waiting a frame.
    func isMissing(_ key: SatelliteTileKey,
                   from source: SatelliteTileSource) -> Bool {
        missing.contains(CacheKey(source, key))
    }

    private func fetch(_ key: SatelliteTileKey, source: SatelliteTileSource,
                       cacheKey: CacheKey) {
        guard key.z <= source.maxZ, !missing.contains(cacheKey),
              !inflight.contains(cacheKey),
              inflight.count < Self.maxInflight else { return }
        if let rest = sourceRestUntil[source.id] {
            guard Date() >= rest else { return }
            sourceRestUntil[source.id] = nil
            sourceFailures[source.id] = 0
        }
        if let failed = failedAt[cacheKey] {
            guard Date().timeIntervalSince(failed) > Self.retryAfter else { return }
            failedAt[cacheKey] = nil
        }
        guard let url = source.makeURL(key) else { return }
        inflight.insert(cacheKey)
        session.dataTask(with: url) { data, response, _ in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let result: TileResult
            if (200..<300).contains(status), let data {
                result = Self.decode(data)
            } else if (400..<500).contains(status) {
                // Above max LOD / outside coverage the services answer 404
                // (basemap.at) or 400 (swisstopo) — both permanent.
                result = .noData
            } else {
                result = .failed
            }
            DispatchQueue.main.async {
                self.inflight.remove(cacheKey)
                switch result {
                case .image(let image):
                    self.store(image, for: cacheKey)
                    self.sourceFailures[cacheKey.source] = 0
                case .noData:
                    self.missing.insert(cacheKey)
                    self.sourceFailures[cacheKey.source] = 0
                case .failed:
                    self.failedAt[cacheKey] = Date()
                    let failures = (self.sourceFailures[cacheKey.source] ?? 0) + 1
                    self.sourceFailures[cacheKey.source] = failures
                    if failures >= Self.sourceTripAfter {
                        self.sourceRestUntil[cacheKey.source] =
                            Date().addingTimeInterval(Self.sourceRestFor)
                    }
                }
            }
        }.resume()
    }

    private enum TileResult {
        case image(CGImage)
        /// The service has no imagery here at this LOD — permanent.
        case noData
        /// Transient (network/decode) — retry after a backoff.
        case failed
    }

    /// Force the JPEG decompression here, off-main — a lazily-decoded CGImage
    /// would otherwise pay it inside the 60 Hz canvas pass.
    private static func decode(_ data: Data) -> TileResult {
        guard let cg = UIImage(data: data)?.cgImage,
              let ctx = CGContext(data: nil, width: cg.width, height: cg.height,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return .failed }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        if isPlaceholder(data: data, decoded: ctx) { return .noData }
        guard let image = ctx.makeImage() else { return .failed }
        return .image(image)
    }

    /// Two "no data here" shapes arrive as normal HTTP-200 JPEGs (verified
    /// live 2026-07-26): Esri's grey "Map data not yet available" tile above
    /// a region's max LOD, and the blank WHITE tile WMS services render off
    /// their coverage. Both are tiny payloads decoding to near-uniform light
    /// achromatic pixels — detected by CONTENT, not byte hash (a CDN
    /// re-encode would silently break a hash). Misreading a rare genuinely
    /// grey-white tile (snow, cloud) costs only that source/level for that
    /// tile — the fallback shows the same spot slightly coarser, the safe
    /// direction. Real imagery compresses far above the size gate, so it
    /// never pays the pixel scan.
    private static func isPlaceholder(data: Data, decoded ctx: CGContext) -> Bool {
        guard data.count < 6000, let raw = ctx.data else { return false }
        let px = raw.assumingMemoryBound(to: UInt8.self)
        let width = ctx.width, height = ctx.height, bpr = ctx.bytesPerRow
        guard width > 0, height > 0 else { return false }
        let step = max(1, width / 32)
        var flat = 0, total = 0
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                let p = y * bpr + x * 4
                let r = Int(px[p]), g = Int(px[p + 1]), b = Int(px[p + 2])
                let spread = max(abs(r - g), abs(g - b), abs(r - b))
                // Light achromatic pixel: grey ground, white caption, and
                // the WMS blank white all qualify.
                if spread <= 12 && min(r, g, b) >= 150 { flat += 1 }
                total += 1
                x += step
            }
            y += step
        }
        return total > 0 && Double(flat) / Double(total) >= 0.98
    }

    private func store(_ image: CGImage, for cacheKey: CacheKey) {
        tiles[cacheKey] = Entry(image: image, lastUsed: Date())
        guard tiles.count > Self.capacity else { return }
        let byAge = tiles.sorted { $0.value.lastUsed < $1.value.lastUsed }
        for (staleKey, _) in byAge.prefix(tiles.count - Self.evictTo) {
            tiles.removeValue(forKey: staleKey)
        }
    }
}
