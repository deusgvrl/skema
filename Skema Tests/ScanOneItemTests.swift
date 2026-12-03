//
//  ScanOneItemTests.swift
//  Skema Tests
//
//  Scan screen phase 3 (decided 24 Nov 2026): one item at a time. After a tap, the item is being scanned (white) until
//  it is measured and seen in 5 frames (3 Dec: yellow, usable); only then does the next step show, and until then a tap
//  that would set something new sets nothing (the hard gate). Undo is the way out. Seen from two spots at least 45°
//  apart, the item is done (green), which is more accurate but not needed to go on.
//  Camera and screen as in ScanTapTests: a flat wall `metres` ahead, ARKit's floor 1 m below the phone.
//

import CoreGraphics
import Foundation
import MeasureKit
import simd
import Testing
@testable import Skema_Photo

private let screen = CGSize(width: 1440, height: 1920)
/// World (0, 0, -d) on a wall d metres ahead.
private let middle = CGPoint(x: 720, y: 960)
/// World (-0.384 d, 0, -d): the camera.
private let leftOfMiddle = CGPoint(x: 720, y: 576)
/// World (0.384 d, 0, -d): the first light.
private let belowMiddle = CGPoint(x: 720, y: 1344)

@MainActor
@Suite("Scan: one item at a time")
struct ScanOneItemTests {
    let arSession = FakeARSession()
    private let floor = [makePlane(worldY: -1, isFloor: true)]

    private func makeViewModel() -> ScanViewModel {
        ScanViewModel(
            makeScan: { [arSession] in
                ScanSession(session: arSession, frameInterval: 1.0 / 15.0, supportsLiDAR: { true })
            },
            camera: FakeCameraPermission(status: .authorized),
            storageController: StorageController(inMemory: true))
    }

    private func frame(metres: Float, cameraX: Float = 0) throws -> ScanFrame {
        try measuringFrame(at: 0, metres: metres, planes: floor, cameraX: cameraX)
    }

    private func tap(_ viewModel: ScanViewModel, at point: CGPoint = middle, metres: Float = 2) throws {
        viewModel.tap(atScreen: point, screenSize: screen, in: try frame(metres: metres))
    }

    /// Looks at the scene from where the photographer stands (`cameraX`), `times` frames.
    private func stand(_ viewModel: ScanViewModel, metres: Float = 2, cameraX: Float = 0, times: Int = 10) throws {
        for _ in 0..<times { viewModel.collect(from: try frame(metres: metres, cameraX: cameraX)) }
    }

    /// Walks around `anchor`: half its distance to the left, then to the right (about 53° around it), 5 frames each.
    private func walk(_ viewModel: ScanViewModel, around anchor: SIMD3<Float>?, metres: Float = 2) throws {
        let anchor = try #require(anchor)
        for side: Float in [-1, 1] {
            try stand(viewModel, metres: metres, cameraX: anchor.x + side * metres / 2, times: 5)
        }
    }

    /// The subject (3 m) and the camera, each walked around: the next tap adds a light.
    private func readyForLights() throws -> ScanViewModel {
        let viewModel = makeViewModel()
        try tap(viewModel, metres: 3)
        try walk(viewModel, around: viewModel.subject, metres: 3)
        try tap(viewModel, at: leftOfMiddle)
        try walk(viewModel, around: viewModel.items.last?.anchor)
        return viewModel
    }

    @Test("A light seen from one spot is white for 4 frames, yellow from the 5th, and never green")
    func oneSpotIsUsableButNotDone() throws {
        let viewModel = try readyForLights()
        // The tap's own frame is the first one.
        try tap(viewModel, at: belowMiddle)
        let light = try #require(viewModel.items.last)

        try stand(viewModel, times: 3)
        #expect(viewModel.state(of: light) == .scanning)
        #expect(viewModel.instruction.main == "Keep Light 1 in view")
        #expect(viewModel.instruction.detail == "Wait for its tag to turn yellow")
        #expect(viewModel.currentStep == .light && !viewModel.canFinish)

        try stand(viewModel, times: 1)
        #expect(viewModel.state(of: try #require(viewModel.items.last)) == .usable)
        #expect(viewModel.currentStep == .finish && viewModel.canFinish)

        try stand(viewModel, times: 20)
        #expect(viewModel.state(of: try #require(viewModel.items.last)) == .usable)
    }

    @Test("Walking 45° around the light makes it done: Light 1 done, then the next step")
    func walkingMakesItDone() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)
        #expect(viewModel.justDone == nil)

        try walk(viewModel, around: viewModel.items.last?.anchor)

        let light = try #require(viewModel.items.last)
        #expect(viewModel.isDone(light))
        #expect(viewModel.justDone == .item("Light 1"))
        #expect(viewModel.instruction.main == "Light 1 done")
        #expect(viewModel.currentStep == .finish && viewModel.canFinish)
        viewModel.clearDone()
        #expect(viewModel.instruction.main == "Tap the next light")
    }

    @Test("The subject and the camera are done after the walk too; each says so")
    func subjectAndCamera() throws {
        let viewModel = makeViewModel()
        try stand(viewModel, times: 1)
        viewModel.clearDone()
        try tap(viewModel, metres: 3)
        #expect(viewModel.currentStep == .subject)
        #expect(viewModel.instruction.main == "Keep the subject in view")

        try walk(viewModel, around: viewModel.subject, metres: 3)
        #expect(viewModel.subjectIsDone && viewModel.justDone == .subject)
        #expect(viewModel.currentStep == .camera)

        try tap(viewModel, at: leftOfMiddle)
        #expect(viewModel.justDone == nil)
        #expect(viewModel.instruction.main == "Keep the camera in view")
        try walk(viewModel, around: viewModel.items.last?.anchor)
        #expect(viewModel.justDone == .item("Camera") && viewModel.currentStep == .light)
    }

    @Test("Outlines: an item's box is white while it is scanned and turns green with its tag (doneItemIDs)")
    func doneItemIDsFollowTheTags() throws {
        let viewModel = makeViewModel()
        try tap(viewModel, metres: 3)
        #expect(viewModel.doneItemIDs.isEmpty)

        try walk(viewModel, around: viewModel.subject, metres: 3)
        #expect(viewModel.doneItemIDs == [viewModel.subjectID])

        try tap(viewModel, at: leftOfMiddle)
        let camera = try #require(viewModel.items.last)
        #expect(viewModel.doneItemIDs == [viewModel.subjectID])
        try walk(viewModel, around: camera.anchor)
        #expect(viewModel.doneItemIDs == [viewModel.subjectID, camera.id])
    }

    @Test("Hard gate: a tap on the next item while one is being scanned sets nothing and says which to finish")
    func gateBlocksTheNextTap() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)

        // A second light on a wall of its own (3 m), so it is not "already added".
        try tap(viewModel, at: CGPoint(x: 300, y: 1700), metres: 3)

        #expect(viewModel.items.map(\.name) == ["Camera", "Light 1"])
        #expect(viewModel.feedback == .finishFirst("Light 1"))
        #expect(viewModel.instruction.main == "Measure Light 1 first")
    }

    @Test("Hard gate on the subject: tapping the camera before the subject is done sets nothing")
    func gateOnTheSubject() throws {
        let viewModel = makeViewModel()
        try tap(viewModel, metres: 3)

        try tap(viewModel, at: leftOfMiddle)

        #expect(viewModel.items.isEmpty)
        #expect(viewModel.feedback == .finishFirst("the subject"))
    }

    @Test("Finish Scan while a light is being scanned says to finish it first")
    func gateOnFinish() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)

        #expect(!viewModel.tryFinish())
        #expect(viewModel.feedback == .finishFirst("Light 1"))
    }

    @Test("Undo takes back the light being scanned and frees the next tap")
    func undoFreesTheGate() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)

        viewModel.undoTapped()
        try tap(viewModel, at: CGPoint(x: 300, y: 1700), metres: 3)

        #expect(viewModel.items.map(\.name) == ["Camera", "Light 1"])
        #expect(viewModel.feedback == nil)
    }

    @Test("While the light is only seen beyond 5 m, it asks to walk closer to it")
    func tooFarLine() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, metres: 6)

        try stand(viewModel, metres: 6)

        #expect(viewModel.items.last?.result?.status == .outOfRange)
        #expect(viewModel.instruction.main == "Walk closer to Light 1")
        #expect(viewModel.instruction.detail == "It’s more than 5 m away")
    }

    @Test("The ring fills: half for enough points, half for the walk")
    func progress() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)
        let light = try #require(viewModel.items.last)
        let standing = viewModel.progress(of: light)

        try walk(viewModel, around: light.anchor)

        #expect(standing >= 0.5 && standing < 0.6)
        #expect(viewModel.progress(of: try #require(viewModel.items.last)) == 1)
    }

    @Test("Finding the floor says Floor found")
    func floorFound() throws {
        let viewModel = makeViewModel()

        try stand(viewModel, times: 1)

        #expect(viewModel.justDone == .floor)
        #expect(viewModel.instruction.main == "Floor found")
    }
}

// MARK: Yellow (3 Dec)

extension ScanOneItemTests {
    /// Subject, camera and light tapped from one spot (each on its own wall), each only yellow. The light is at 2.5 m:
    /// beyond about 3 m the test's coarse depth picture (128 x 96) gives a light's head too few rows.
    private func allUsable() throws -> ScanViewModel {
        let viewModel = makeViewModel()
        try tap(viewModel, metres: 3)
        try stand(viewModel, metres: 3)
        try tap(viewModel, at: leftOfMiddle)
        try stand(viewModel)
        try tap(viewModel, at: belowMiddle, metres: 2.5)
        try stand(viewModel, metres: 2.5)
        return viewModel
    }

    @Test("45° in the first frames never skips yellow: white, yellow from the 5th frame, green only from the 10th")
    func quickMoveShowsYellowFirst() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)
        let light = try #require(viewModel.items.last)
        var states = [viewModel.state(of: light)]

        // The tap's frame is the 1st; the 2nd and 3rd are already 53° apart, the rest stay on the right.
        for side: Float in [-1, 1, 1, 1, 1, 1, 1, 1, 1] {
            try stand(viewModel, cameraX: light.anchor.x + side, times: 1)
            states.append(viewModel.state(of: try #require(viewModel.items.last)))
        }

        #expect(states == Array(repeating: .scanning, count: 4) + Array(repeating: .usable, count: 5) + [.done])
    }

    @Test("Yellow says added once, then offers the walk; green then says done once")
    func addedThenDone() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)

        try stand(viewModel, times: 4)
        #expect(viewModel.justDone == .added("Light 1"))
        #expect(viewModel.instruction.main == "Light 1 added")

        viewModel.clearDone()
        try stand(viewModel)
        #expect(viewModel.justDone == nil)
        #expect(viewModel.instruction.main == "Tap the next light or Finish Scan")
        #expect(viewModel.instruction.detail == "Or walk around Light 1 for better accuracy")

        try walk(viewModel, around: viewModel.items.last?.anchor)
        #expect(viewModel.justDone == .item("Light 1"))
        viewModel.clearDone()
        try stand(viewModel)
        #expect(viewModel.justDone == nil)
        #expect(viewModel.instruction.main == "Tap the next light")
        #expect(viewModel.instruction.detail == "Or tap Finish Scan if that’s all")
    }

    @Test("A yellow subject frees the camera tap and offers the walk around the subject")
    func usableSubjectFreesTheCamera() throws {
        let viewModel = makeViewModel()
        try tap(viewModel, metres: 3)

        try stand(viewModel, metres: 3)
        #expect(viewModel.subjectState == .usable && viewModel.justDone == .added("Subject"))
        #expect(viewModel.currentStep == .camera && viewModel.kind == .camera)
        viewModel.clearDone()
        #expect(viewModel.instruction.main == "Tap the camera")
        #expect(viewModel.instruction.detail == "Or walk around the subject for better accuracy")

        try tap(viewModel, at: leftOfMiddle)
        #expect(viewModel.items.map(\.name) == ["Camera"] && viewModel.feedback == nil)
    }

    @Test("All yellow can finish, and the distances are on the equipment")
    func allYellowFinishes() throws {
        let viewModel = try allUsable()

        #expect(viewModel.doneItemIDs.isEmpty)
        #expect(viewModel.usableItemIDs == Set(viewModel.items.map(\.id) + [viewModel.subjectID]))
        #expect(viewModel.tryFinish())
        #expect(viewModel.draftSetup.nodes.count == 2)
        #expect(viewModel.draftSetup.nodes.allSatisfy { !$0.distance.isEmpty && !$0.height.isEmpty })
    }

    @Test("A white second light blocks Finish Scan, though everything before it is yellow")
    func whiteBlocksFinish() throws {
        let viewModel = try allUsable()
        try tap(viewModel, at: middle, metres: 3.5)
        try #require(viewModel.items.map(\.name) == ["Camera", "Light 1", "Light 2"])

        #expect(!viewModel.canFinish && !viewModel.tryFinish())
        #expect(viewModel.feedback == .finishFirst("Light 2"))
    }

    @Test("A yellow camera turns green while Light 1 is being scanned, and says so")
    func olderItemTurnsGreen() throws {
        let viewModel = makeViewModel()
        try tap(viewModel, metres: 3)
        try stand(viewModel, metres: 3)
        try tap(viewModel, at: leftOfMiddle)
        try stand(viewModel)
        let camera = try #require(viewModel.items.last)
        try tap(viewModel, at: belowMiddle, metres: 2.5)

        try walk(viewModel, around: camera.anchor)

        #expect(viewModel.doneItemIDs.contains(camera.id))
        #expect(viewModel.justDone == .item("Camera"))
    }

    @Test("An item only seen beyond 5 m never turns yellow, however long it is in view")
    func tooFarIsNeverUsable() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, metres: 6)

        try stand(viewModel, metres: 6, times: 30)

        #expect(viewModel.state(of: try #require(viewModel.items.last)) == .scanning)
        #expect(!viewModel.canFinish)
    }

    @Test("A subject with too few points, or only seen beyond 5 m, never turns yellow, however long it is in view",
          arguments: [(Float(2), Float(1.3), MeasurementStatus.tooFewPoints), (6, -1, .outOfRange)])
    func unmeasuredSubjectIsNeverUsable(metres: Float, floorY: Float, status: MeasurementStatus) throws {
        let viewModel = makeViewModel()
        // A floor 1.3 m above the phone leaves only a thin strip of the wall (ScanTapTests).
        let frame = try measuringFrame(at: 0, metres: metres, planes: [makePlane(worldY: floorY, isFloor: true)])
        viewModel.tap(atScreen: middle, screenSize: screen, in: frame)

        for _ in 0..<30 { viewModel.collect(from: frame) }

        #expect(viewModel.subject != nil && viewModel.subjectResult?.status == status)
        #expect(viewModel.subjectState == .scanning && viewModel.currentStep == .subject)
    }

    @Test("Undo on a yellow light, then tapping it again: it starts white and says added again")
    func undoUsableStartsAgain() throws {
        let viewModel = try readyForLights()
        try tap(viewModel, at: belowMiddle)
        try stand(viewModel)

        viewModel.undoTapped()
        #expect(viewModel.currentStep == .light && !viewModel.canFinish)
        try tap(viewModel, at: belowMiddle)

        #expect(viewModel.state(of: try #require(viewModel.items.last)) == .scanning)
        try stand(viewModel)
        #expect(viewModel.justDone == .added("Light 1"))
    }

    @Test("Chips: a step is yellow while its item is, and the lights chip while any light is")
    func usableChips() throws {
        let viewModel = try allUsable()
        #expect(viewModel.usableChips == [.subject, .camera, .lights])

        try walk(viewModel, around: viewModel.items.first?.anchor)
        #expect(viewModel.usableChips == [.subject, .lights])
    }
}
