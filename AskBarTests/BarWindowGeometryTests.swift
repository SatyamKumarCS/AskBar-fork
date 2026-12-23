import Testing
import Foundation
@testable import AskBar

@MainActor
struct BarWindowGeometryTests {
    @Test func persistedOriginAnchorsToTheTopEdge() {
        // Expanded frame at y=380 with height 480 → top=860. The collapsed
        // 60pt bar should restore at y=800, not y=380.
        #expect(BarWindowGeometry.persistedOriginY(currentMaxY: 860, collapsedHeight: 60) == 800)
    }

    @Test func collapsedFramePersistsItsOwnOrigin() {
        #expect(BarWindowGeometry.persistedOriginY(currentMaxY: 860, collapsedHeight: 60) == 800)
        #expect(BarWindowGeometry.persistedOriginY(currentMaxY: 60, collapsedHeight: 60) == 0)
    }

    @Test func storedSizeBelowMinimumFallsBackToDefault() {
        // 0 is what UserDefaults returns when nothing was saved.
        #expect(BarWindowGeometry.resolvedLength(stored: 0, minimum: 420, fallback: 620) == 620)
        #expect(BarWindowGeometry.resolvedLength(stored: 300, minimum: 420, fallback: 620) == 620)
        #expect(BarWindowGeometry.resolvedLength(stored: 420, minimum: 420, fallback: 620) == 420)
        #expect(BarWindowGeometry.resolvedLength(stored: 900, minimum: 420, fallback: 620) == 900)
    }

    @Test func storedSizeIsShrunkToFitTheScreen() {
        let fitted = BarWindowGeometry.fitted(CGSize(width: 2400, height: 1400),
                                              in: CGSize(width: 1440, height: 875))
        #expect(fitted == CGSize(width: 1432, height: 867))
        let unchanged = BarWindowGeometry.fitted(CGSize(width: 620, height: 480),
                                                 in: CGSize(width: 1440, height: 875))
        #expect(unchanged == CGSize(width: 620, height: 480))
    }
}
