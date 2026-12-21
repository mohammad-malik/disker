import Foundation

/// One drawable wedge.
public struct SunburstSegment: Sendable, Identifiable {
    public let id: Int
    public let node: FileNode
    /// 0 is the innermost ring drawn around the hub.
    public let ring: Int
    /// Radians, clockwise from 12 o'clock.
    public let startAngle: Double
    public let endAngle: Double
    public let category: StorageCategory
    /// Path components from the chart root down to this node, for Finder reveal and drill-down.
    public let components: [String]

    public init(
        id: Int, node: FileNode, ring: Int, startAngle: Double, endAngle: Double,
        category: StorageCategory, components: [String]
    ) {
        self.id = id
        self.node = node
        self.ring = ring
        self.startAngle = startAngle
        self.endAngle = endAngle
        self.category = category
        self.components = components
    }

    public var sweep: Double { endAngle - startAngle }
    public var midAngle: Double { (startAngle + endAngle) / 2 }
}

/// Spatial index for O(log n) sunburst hit-testing, bucketed by ring and sorted by angle.
///
/// Built once alongside `SunburstLayout.build(...)` so mouse-move hit-testing never scans
/// every wedge linearly.
public struct SunburstHitIndex: Sendable {
    private let rings: [[SunburstSegment]]

    public init(segments: [SunburstSegment]) {
        guard let maxRing = segments.map(\.ring).max(), maxRing >= 0 else {
            self.rings = []
            return
        }
        var buckets = Array(repeating: [SunburstSegment](), count: maxRing + 1)
        for segment in segments where segment.ring >= 0 {
            buckets[segment.ring].append(segment)
        }
        // `SunburstLayout.build` emits each ring in ascending `startAngle` order, so this
        // check is O(k) in the common case and still guarantees correctness for manual inputs.
        for i in buckets.indices {
            let bucket = buckets[i]
            var sorted = true
            if bucket.count > 1 {
                for j in 1..<bucket.count where bucket[j].startAngle < bucket[j - 1].startAngle {
                    sorted = false
                    break
                }
            }
            if !sorted {
                buckets[i].sort { $0.startAngle < $1.startAngle }
            }
        }
        self.rings = buckets
    }

    /// Finds the wedge under `offset` (relative to the chart centre) in O(log k) time.
    public func segment(
        at offset: (x: Double, y: Double),
        innerRadius: Double,
        ringWidth: Double
    ) -> SunburstSegment? {
        guard ringWidth > 0 else { return nil }
        let radius = (offset.x * offset.x + offset.y * offset.y).squareRoot()
        guard radius > innerRadius else { return nil }

        let ring = Int((radius - innerRadius) / ringWidth)
        guard ring >= 0, ring < rings.count else { return nil }

        let bucket = rings[ring]
        guard !bucket.isEmpty else { return nil }

        // atan2 measured clockwise from 12 o'clock, normalised to 0..2π to match layout.
        var angle = atan2(offset.x, -offset.y)
        if angle < 0 { angle += 2 * .pi }

        // Binary search for the rightmost segment with `startAngle <= angle`.
        var lo = 0
        var hi = bucket.count - 1
        var candidate = -1
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            if bucket[mid].startAngle <= angle {
                candidate = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }

        guard candidate >= 0 else { return nil }
        let hit = bucket[candidate]
        return angle >= hit.startAngle && angle < hit.endAngle ? hit : nil
    }
}

/// Turns a scanned tree into ring geometry.
public enum SunburstLayout {

    public struct Options: Sendable {
        public var maxRings: Int
        /// Radians. Default ≈ 0.6°.
        public var minimumAngle: Double

        public init(maxRings: Int = 4, minimumAngle: Double = 0.011) {
            self.maxRings = maxRings
            self.minimumAngle = minimumAngle
        }
    }

    public static func build(
        root: FileNode,
        rootComponents: [String] = [],
        options: Options = Options()
    ) -> [SunburstSegment] {
        var segments: [SunburstSegment] = []
        var nextID = 0

        func emit(
            children: [FileNode],
            ring: Int,
            from startAngle: Double,
            to endAngle: Double,
            parentTotal: UInt64,
            components: [String]
        ) {
            guard ring < options.maxRings, parentTotal > 0 else { return }

            let available = endAngle - startAngle
            var cursor = startAngle
            var mergedSize: UInt64 = 0
            var mergedCount = 0

            for child in children {
                let sweep = available * (Double(child.size) / Double(parentTotal))
                if sweep < options.minimumAngle {
                    mergedSize &+= child.size
                    mergedCount += child.fileCount
                    continue
                }

                let childComponents = components + [child.name]
                let segment = SunburstSegment(
                    id: nextID,
                    node: child,
                    ring: ring,
                    startAngle: cursor,
                    endAngle: cursor + sweep,
                    category: StorageCategory.classify(components: childComponents),
                    components: childComponents
                )
                segments.append(segment)
                nextID += 1

                if !child.children.isEmpty {
                    emit(
                        children: child.children,
                        ring: ring + 1,
                        from: cursor,
                        to: cursor + sweep,
                        parentTotal: child.size,
                        components: childComponents
                    )
                }
                cursor += sweep
            }

            if mergedSize > 0, cursor < endAngle {
                let node = FileNode(
                    name: "\(mergedCount) smaller items",
                    size: mergedSize,
                    kind: .aggregate,
                    fileCount: mergedCount
                )
                segments.append(
                    SunburstSegment(
                        id: nextID,
                        node: node,
                        ring: ring,
                        startAngle: cursor,
                        endAngle: endAngle,
                        category: .other,
                        components: components
                    ))
                nextID += 1
            }
        }

        emit(
            children: root.children,
            ring: 0,
            from: 0,
            to: 2 * .pi,
            parentTotal: root.size,
            components: rootComponents
        )
        return segments
    }

    /// Finds the wedge under a point expressed relative to the chart centre.
    ///
    /// Prefer holding a `SunburstHitIndex` across pointer moves; this convenience wrapper
    /// keeps existing call sites working with the same semantics.
    public static func segment(
        at offset: (x: Double, y: Double),
        in segments: [SunburstSegment],
        innerRadius: Double,
        ringWidth: Double
    ) -> SunburstSegment? {
        SunburstHitIndex(segments: segments)
            .segment(at: offset, innerRadius: innerRadius, ringWidth: ringWidth)
    }
}
