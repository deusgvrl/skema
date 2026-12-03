import Foundation
import MeasureKit
import Testing

/// Scan screen phase 3 (team decision, 24 Nov 2026): an item is done once the phone has seen it from two spots at
/// least 45° apart around it, seen from above.
@Suite("View spread: how far around an item it was seen")
struct ViewSpreadTests {
    /// An item at the origin; a spot `metres` away at `degrees` around it (0° along +x, 90° along +z).
    private func spot(_ degrees: Float, metres: Float = 2) -> SIMD3<Float> {
        let radians = degrees * .pi / 180
        return SIMD3(cos(radians) * metres, 1.4, sin(radians) * metres)
    }

    private func spread(_ spots: [SIMD3<Float>]) -> ViewSpread {
        var spread = ViewSpread()
        for spot in spots { spread.add(from: spot, around: .zero) }
        return spread
    }

    /// `spots`, each seen in 5 frames, as on a walk.
    private func walk(_ spots: [SIMD3<Float>]) -> ViewSpread {
        spread(spots.flatMap { Array(repeating: $0, count: 5) })
    }

    @Test("Nothing seen yet, or one spot only: no spread, not enough")
    func oneSpot() {
        #expect(ViewSpread().degrees == 0)
        #expect(spread([spot(30), spot(30), spot(30)]).degrees < 1e-3)
        #expect(!spread([spot(30)]).isEnough)
    }

    @Test("Two spots 45° apart are enough; 40° apart are not")
    func fortyFive() {
        #expect(abs(spread([spot(10), spot(55)]).degrees - 45) < 0.01)
        #expect(walk([spot(10), spot(55)]).isEnough)
        #expect(!walk([spot(10), spot(50)]).isEnough)
        #expect(!walk([spot(30), spot(30), spot(30)]).isEnough)
    }

    @Test("45° in 9 frames is not enough yet, in 10 it is: a quick move close to an item is not a walk")
    func enoughFrames() {
        let nine = spread([spot(10)] + Array(repeating: spot(55), count: 8))
        let ten = spread([spot(10)] + Array(repeating: spot(55), count: 9))

        #expect(nine.degrees > 44 && !nine.isEnough && nine.hasEnoughViews)
        #expect(ten.isEnough)
    }

    @Test("Spots on both sides of the first one add up")
    func bothSides() {
        #expect(abs(spread([spot(0), spot(-25), spot(25)]).degrees - 50) < 0.01)
    }

    @Test("Walking past the back (170° to -170°) is 20°, not 340°")
    func wrapsAround() {
        #expect(abs(spread([spot(170), spot(-170)]).degrees - 20) < 0.01)
    }

    @Test("Height doesn't count: the same spot higher or lower adds nothing")
    func heightIgnored() {
        var high = spot(30)
        high.y = 2.5
        #expect(spread([spot(30), high]).degrees < 1e-3)
    }

    @Test("5 frames that saw the item are enough to use it, also from one spot; 4 are not")
    func enoughViews() {
        let four = spread(Array(repeating: spot(30), count: 4))
        let five = spread(Array(repeating: spot(30), count: 5))

        #expect(four.views == 4 && !four.hasEnoughViews)
        #expect(five.views == 5 && five.hasEnoughViews)
    }

    @Test("A frame from straight above counts as a view, but adds no angle")
    func viewFromAbove() {
        let above = spread(Array(repeating: spot(90, metres: 0.1), count: 5))

        #expect(above.hasEnoughViews && above.degrees == 0)
    }

    @Test("A spot straight above the item (closer than 20 cm, seen from above) is ignored")
    func tooCloseIgnored() {
        #expect(spread([spot(0), spot(90, metres: 0.1)]).degrees < 1e-3)
        #expect(walk([spot(90, metres: 0.1), spot(0), spot(50)]).isEnough)
    }
}
