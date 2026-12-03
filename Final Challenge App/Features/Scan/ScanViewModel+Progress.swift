//
//  ScanViewModel+Progress.swift
//  Final Challenge App
//
//  Scan screen phase 3 (decided 24 Nov 2026): one item at a time. A tapped item is "being scanned" (white), and the
//  next tap waits, until it is saved (enough points, measured against the subject) and seen in 5 frames. Then it is
//  usable (yellow, 3 Dec: a full room has no space to walk around everything). Seen in 10 frames and from two spots at
//  least 45° apart (`ViewSpread`) it is done (green): more accurate, but not needed to go on.
//

import Foundation
import MeasureKit

/// How far the scan of the subject or an item is.
enum ScanItemState {
    /// White: not measured yet; the next tap and Finish Scan wait for it.
    case scanning
    /// Yellow: measured, good enough to go on.
    case usable
    /// Green: also seen from far enough around.
    case done
}

extension ScanViewModel {
    func state(of item: ScanItem) -> ScanItemState {
        Self.state(isSaved: isSaved(item), spread: viewSpreads[item.id])
    }

    var subjectState: ScanItemState {
        Self.state(isSaved: subjectIsSaved, spread: viewSpreads[subjectID])
    }

    private static func state(isSaved: Bool, spread: ViewSpread?) -> ScanItemState {
        guard isSaved, let spread else { return .scanning }
        if spread.isEnough { return .done }
        return spread.hasEnoughViews ? .usable : .scanning
    }

    func isDone(_ item: ScanItem) -> Bool { state(of: item) == .done }

    var subjectIsDone: Bool { subjectState == .done }

    /// The state of the subject (`subjectID`, once tapped) and of every item.
    var itemStates: [UUID: ScanItemState] {
        var states = Dictionary(uniqueKeysWithValues: items.map { ($0.id, state(of: $0)) })
        if subject != nil { states[subjectID] = subjectState }
        return states
    }

    /// The subject's and the items' ids that are done: their tags show a tick and their outlines turn green.
    var doneItemIDs: Set<UUID> { Set(itemStates.filter { $0.value == .done }.keys) }

    /// The ids that are usable but not done: their tags and outlines are yellow.
    var usableItemIDs: Set<UUID> { Set(itemStates.filter { $0.value == .usable }.keys) }

    /// How many items of `kind` are usable or done.
    func addedCount(of kind: ScanTapKind) -> Int {
        items.count { $0.kind == kind && state(of: $0) != .scanning }
    }

    /// The chips whose subject, camera or any light is only usable: yellow instead of green.
    var usableChips: Set<ScanChip> {
        var chips: Set<ScanChip> = subjectState == .usable ? [.subject] : []
        for item in items where state(of: item) == .usable {
            chips.insert(item.kind == .camera ? .camera : .lights)
        }
        return chips
    }

    /// The subject or the item tapped but not usable yet (at most one, because of the gate), for the instruction and
    /// the gate. Nil when nothing is being scanned.
    var scanning: ScanScanning? {
        if subject != nil, subjectState == .scanning {
            return ScanScanning(name: "the subject", isTooFar: subjectResult?.status == .outOfRange)
        }
        guard let item = items.first(where: { state(of: $0) == .scanning }) else { return nil }
        return ScanScanning(name: Self.instructionName(of: item), isTooFar: item.result?.status == .outOfRange)
    }

    /// The newest tapped thing while it is only usable: the instruction offers the walk around it. Nil otherwise.
    var improving: ScanScanning? {
        guard let item = items.last else {
            return subjectState == .usable ? ScanScanning(name: "the subject", isTooFar: false, isUsable: true) : nil
        }
        guard state(of: item) == .usable else { return nil }
        return ScanScanning(name: Self.instructionName(of: item), isTooFar: false, isUsable: true)
    }

    /// "the camera", "Light 1": the item's name inside an instruction.
    private static func instructionName(of item: ScanItem) -> String {
        item.kind == .camera ? "the camera" : item.name
    }

    /// The tag's ring: half for enough points, half for the walk around it; full only once done.
    func progress(of item: ScanItem) -> Double {
        Self.progress(points: item.result?.pointCount ?? 0, spread: viewSpreads[item.id], isDone: isDone(item))
    }

    var subjectProgress: Double {
        Self.progress(points: subjectResult?.pointCount ?? 0, spread: viewSpreads[subjectID], isDone: subjectIsDone)
    }

    private static func progress(points: Int, spread: ViewSpread?, isDone: Bool) -> Double {
        if isDone { return 1 }
        let pointsPart = min(Double(points) / Double(Geometry.minPointCount), 1)
        let walkPart = min(Double(spread?.degrees ?? 0) / Double(ViewSpread.doneDegrees), 1)
        // Never full before it is done (for example walked around but not measured against the subject yet).
        return min(0.5 * pointsPart + 0.5 * walkPart, 0.95)
    }
}
