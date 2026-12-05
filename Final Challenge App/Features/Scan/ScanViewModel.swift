import ARKit
import CoreGraphics
import MeasureKit
import Observation

/// What a tap on the camera view sets. The floor is not a tap: it is found by pointing the phone at it (A10-112).
enum ScanTapKind: Equatable {
    case subject
    case light
    case camera
}

/// A light or camera the photographer tapped: its anchor, and what the measuring code finds of it so far.
struct ScanItem: Identifiable {
    /// Also the id of the draft `Equipment`.
    let id: UUID
    let kind: ScanTapKind
    let name: String
    /// The LiDAR point that was tapped: it picks the item's vertical column.
    let anchor: SIMD3<Float>
    /// What the measuring code finds so far; nil until there is a subject.
    fileprivate(set) var result: EquipmentResult?
}

/// The scan (LiDAR only, no object detection: the team chose taps after usability testing, 19 Nov 2026).
/// A guided sequence (Sketch UT Review T01–T10): the photographer points the phone at the floor until ARKit finds it
/// (A10-112, no tap), then taps the subject, the camera and each light; each tap sets the next thing still missing
/// (`ScanStep`), and one centred instruction says what to do (`instruction`). A tap picks a LiDAR point; its vertical
/// column (10 cm radius, from 3 cm above the floor to 3 m) is collected on every frame (the A10-41 painted items), and
/// Finish writes distance, height and plan position onto the draft equipment, ready to edit in the lighting plan.
/// While scanning, tips say when tracking, light or distance goes badly (A10-69).
@Observable
final class ScanViewModel {
    private(set) var screen = ScanScreen.starting
    /// What the next tap sets. It follows `currentStep` after every tap; tests may set it directly. Until the floor is
    /// found, no tap sets anything.
    var kind = ScanTapKind.subject
    var draftSetup = Setup(setupName: "")
    private(set) var items: [ScanItem] = []
    /// The subject's anchor, nil until it is tapped.
    private(set) var subject: SIMD3<Float>?
    private(set) var subjectResult: EquipmentResult?
    /// What the last tap did when it set nothing new, shown for a moment in the centred instruction. Cleared by the
    /// next tap, by Undo, and after 2 s by the view (`clearFeedback`).
    private(set) var feedback: ScanFeedback?
    /// No floor after `floorWaitBeforeTip` seconds; the instruction then says so until the floor is found (A10-112).
    private(set) var isFloorMissing = false
    /// The newest camera, to lay the tags over the picture. Nil before the first frame.
    private(set) var camera: CameraModel?
    /// The tip shown while scanning ("Move slower", "More light"…), nil when the scan goes well (A10-69).
    private(set) var guidance: ScanGuidance?
    /// What was just done (the floor found, an item usable or done), for the short line. The view clears it.
    private(set) var justDone: ScanDone?
    /// How far around each tapped item, and the subject (`subjectID`), the phone has seen it (phase 3: an item is
    /// done once seen from two spots 45° apart; 3 Dec: usable once seen in 5 frames). `ScanViewModel+Progress.swift`
    /// reads it.
    private(set) var viewSpreads: [UUID: ViewSpread] = [:]
    /// Each item's collected points, as a world box, for its outline (white while scanned, yellow when usable,
    /// green when done).
    private(set) var itemBounds: [UUID: WorldBox] = [:]
    /// The subject's collected points, as a world box.
    private(set) var subjectBounds: WorldBox?
    /// Booth demo: how many seconds each tapped item, and the subject (`subjectID`), has been in view. It only grows
    /// while the item is in view, so it pauses while the phone looks away (`ScanViewModel+Progress.swift`).
    private(set) var inViewSeconds: [UUID: Double] = [:]

    @ObservationIgnored let makeScan: () -> ScanSession
    @ObservationIgnored private let cameraPermission: any CameraPermission
    @ObservationIgnored let storageController: StorageController
    @ObservationIgnored private(set) var scan: ScanSession?
    @ObservationIgnored private var stateTask: Task<Void, Never>?
    @ObservationIgnored private var framesTask: Task<Void, Never>?
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var measurements = ScanMeasurements()
    /// Stands for the subject in `measurements` and `viewSpreads`. Internal so tests can read it.
    @ObservationIgnored let subjectID = UUID()
    @ObservationIgnored private var kindCounts: [ScanTapKind: Int] = [:]
    @ObservationIgnored private var latestFrame: ScanFrame?
    /// The floor ARKit found (`FloorPicker`: its lowest floor plane); nil until it finds one. Step 1 (A10-112).
    private var planeFloorY: Float?
    /// The time of the first frame without a floor, for the "Floor not found yet" tip.
    @ObservationIgnored private var floorSearchStart: Double?
    /// The states at the last frame (item ids and `subjectID`), to say "… added" and "… done" once each.
    @ObservationIgnored private var lastStates: [UUID: ScanItemState] = [:]
    /// The time of the frame that found the floor first. The plane search stops 1 s after it (A10-121).
    @ObservationIgnored private(set) var floorFoundAt: Double?
    /// Every tap that set something, newest last, for Undo.
    private var history: [TapRecord] = []
    @ObservationIgnored private var lastCollect: Double?
    /// The time of the last frame `collect` sampled, for `inViewSeconds`.
    @ObservationIgnored private var lastSampleTime: Double?
    @ObservationIgnored private var guidanceHold = GuidanceHold()

    /// Five frames a second are plenty for items that do not move.
    static let collectInterval: Double = 0.2

    init(
        makeScan: (() -> ScanSession)? = nil,
        camera: any CameraPermission = SystemCameraPermission(),
        storageController: StorageController? = nil
    ) {
        self.makeScan = makeScan ?? { ScanSession(demoDepth: { DemoDepth.replacingDepth(of: $0) }) } // Booth demo
        self.cameraPermission = camera
        self.storageController = storageController ?? StorageController.shared
    }

    /// The floor's height: ARKit's floor. Nil until it is found.
    var floorY: Float? { planeFloorY }

    var hasFloor: Bool { planeFloorY != nil }

    /// How long (seconds of frames) the scan looks for the floor before the tip shows (A10-112).
    static let floorWaitBeforeTip: Double = 5

    /// Undo is on once a tap set something.
    var canUndo: Bool { !history.isEmpty }

    /// The first thing still missing, counting only what is usable or done (3 Dec): floor, subject, camera,
    /// light, then Finish.
    var currentStep: ScanStep {
        ScanStep.current(hasFloor: hasFloor, hasSubject: subjectState != .scanning,
                         cameras: addedCount(of: .camera), lights: addedCount(of: .light))
    }

    func clearDone() {
        justDone = nil
    }

    /// Step 1 (A10-112): the floor is ARKit's lowest floor plane, found by pointing the phone at it, with no tap. The
    /// first time there is one, step 1 is done; after `floorWaitBeforeTip` seconds of frames without one, a tip says
    /// what to do, and it goes when the floor is found.
    /// - Returns: true when this frame found the floor for the first time.
    @discardableResult
    private func updateFloor(from frame: ScanFrame) -> Bool {
        let hadFloor = hasFloor
        planeFloorY = FloorPicker.floorY(frame.planes.map(\.horizontalPlane)) ?? planeFloorY
        guard hasFloor else {
            let start = floorSearchStart ?? frame.timestamp
            floorSearchStart = start
            if frame.timestamp - start >= Self.floorWaitBeforeTip { isFloorMissing = true }
            return false
        }
        guard !hadFloor else { return false }
        isFloorMissing = false
        floorFoundAt = frame.timestamp
        justDone = .floor
        return true
    }

    /// After a tap: the next tap sets what is still missing.
    private func advance() {
        kind = currentStep.tapKind ?? .subject
    }

    var arSession: ARSession? { scan?.session as? ARSession }

    /// ✕ asks to leave the scan first only while scanning; the message screens leave straight away.
    var asksBeforeLeaving: Bool { screen == .scanning }

    /// Finish Scan: a subject, one camera and one light, all usable or done, and nothing still being scanned
    /// (`ScanOverlay.canFinish`).
    var canFinish: Bool {
        scanning == nil && ScanOverlay.canFinish(hasSubject: subjectState != .scanning,
                                                 acceptedCameras: addedCount(of: .camera),
                                                 acceptedLights: addedCount(of: .light))
    }

    // MARK: Taps

    /// A tap on the camera view, on the newest frame the scan delivered.
    func tap(atScreen point: CGPoint, screenSize: CGSize) {
        guard let latestFrame else { return }
        tap(atScreen: point, screenSize: screenSize, in: latestFrame)
    }

    /// Same as `tap(atScreen:screenSize:)`, on a given frame. Internal so tests can call it.
    func tap(atScreen point: CGPoint, screenSize: CGSize, in frame: ScanFrame) {
        feedback = nil
        justDone = nil
        camera = frame.camera
        updateFloor(from: frame)
        guard let picture = ScanOverlay.picturePoint(fromScreen: point, camera: frame.camera, screenSize: screenSize)
        else { return }
        guard hasFloor else {
            feedback = .pointAtFloorFirst
            return
        }
        // The hard gate (phase 3): while an item is being scanned, a tap sets nothing new. Undo is the way out.
        if let scanning {
            feedback = .finishFirst(scanning.name)
            return
        }
        // Booth demo: only the subject, the camera and the lights can be tapped; a tap anywhere else does nothing.
        let tapped = DemoDepth.role(atPicture: SIMD2(Float(picture.x), Float(picture.y)), camera: frame.camera)
        guard let tapped, tapped != .set else { return }
        guard let depth = frame.depth,
              let anchor = DepthSampler.nearestPoint(toNormalized: SIMD2(Float(picture.x), Float(picture.y)),
                                                     depth: depth, camera: frame.camera) else {
            feedback = .cannotMeasure
            return
        }
        // A tap on something already added is that thing again, not a new one (A10-106 case 12; 27 Nov: every kind).
        if let name = added(containing: anchor) {
            feedback = .alreadyAdded(name)
            return
        }
        switch kind {
        case .subject:
            history.append(.subject(previous: subject))
            forgetSubject()
            subject = anchor
        case .light, .camera:
            addItem(kind, anchor: anchor)
        }
        advance()
        collect(from: frame)
    }

    private func addItem(_ kind: ScanTapKind, anchor: SIMD3<Float>) {
        let number = (kindCounts[kind] ?? 0) + 1
        kindCounts[kind] = number
        // The same name on the tag, in the instruction and on the saved setup (24 Nov): one camera, numbered lights.
        let name = kind == .camera ? "Camera" : "Light \(number)"
        let equipment = Equipment(category: kind == .camera ? .camera : .light, name: name)
        items.append(ScanItem(id: equipment.id, kind: kind, name: name, anchor: anchor))
        history.append(.item(equipment.id))
        draftSetup.nodes.append(equipment)
        // A light and a camera are measured at the middle of their head (27 Nov: the camera matches the light).
        if kind == .light || kind == .camera { measurements.setRule(.middle, for: equipment.id) }
    }

    /// The name of the newest added thing whose box holds `point`: the box drawn around it, or a light's measured box.
    private func added(containing point: SIMD3<Float>) -> String? {
        let item = items.last { item in
            Self.isNear(point, itemBounds[item.id])
                || (item.kind == .light && Self.isNear(point, measurements.bigBox(for: item.id)))
        }
        if let item { return item.name }
        return Self.isNear(point, subjectBounds) ? "Subject" : nil
    }

    /// How far outside a box a tap still counts as on it (27 Nov): a tapped point comes from one LiDAR frame, which
    /// jitters by 1–2 cm, and the box of a flat surface (a tabletop, a lid) is only 2 cm thick.
    static let addedMargin: Float = 0.05

    /// `point` is in `box` grown by `addedMargin` on every side.
    private static func isNear(_ point: SIMD3<Float>, _ box: WorldBox?) -> Bool {
        guard let box else { return false }
        return WorldBox(min: box.min - addedMargin, max: box.max + addedMargin).contains(point)
    }

    private func remove(_ id: UUID) {
        history.removeAll { $0 == .item(id) }
        items.removeAll { $0.id == id }
        draftSetup.nodes.removeAll { $0.id == id }
        measurements.remove(id)
        itemBounds[id] = nil
        viewSpreads[id] = nil
        inViewSeconds[id] = nil
        lastStates[id] = nil
    }

    /// The subject's points, box and spread, before a new subject or after Undo.
    private func forgetSubject() {
        measurements.remove(subjectID)
        subjectBounds = nil
        viewSpreads[subjectID] = nil
        inViewSeconds[subjectID] = nil
        lastStates[subjectID] = nil
    }

    /// Undo: takes back the newest tap that set something (subject, camera or light), and the next tap sets what is
    /// missing again. The floor is not a tap, so Undo never takes it back.
    func undoTapped() {
        guard let last = history.popLast() else { return }
        feedback = nil
        justDone = nil
        switch last {
        case .subject(let previous):
            forgetSubject()
            subject = previous
        case .item(let id):
            // The next item of the kind takes the undone one's number again.
            if let item = items.first(where: { $0.id == id }), let number = item.name.split(separator: " ").last,
               Int(number) == kindCounts[item.kind] {
                kindCounts[item.kind] = (kindCounts[item.kind] ?? 1) - 1
            }
            remove(id)
        }
        refreshResults()
        advance()
    }

    // MARK: Painting

    /// Takes one frame: picks out the subject and every item that is in view (A10-121, `DepthGrouping.itemPoints`)
    /// and refreshes their outlines and the live results. An item out of view keeps everything it has. Internal so
    /// tests can call it.
    /// - Returns: the ids (the subject's too) whose LiDAR was sampled in this frame. Empty when the frame has no depth
    ///   or there is no floor.
    @discardableResult
    func collect(from frame: ScanFrame) -> Set<UUID> {
        camera = frame.camera
        // A frame that finds the floor moves the scan on to the subject. A tap's own frame does not (`tap`): the tap
        // keeps the kind it was made with.
        if updateFloor(from: frame) { advance() }
        stopPlaneSearchIfDue(at: frame.timestamp)
        guard let depth = frame.depth, let floorY else { return [] }
        /// One frame of an item (27 Nov): its dots join its points, or nil when the frame tells nothing about it
        /// (out of view, or something stands in front of it).
        /// - Returns: how many dots it had in this frame, for the walk-around (`see`).
        func sample(_ kind: ItemKind, at anchor: SIMD3<Float>, for id: UUID) -> Int? {
            // A light was always painted only from a tapped spot in the picture; the others skip a column out of view.
            if kind != .light, !Self.isInView(anchor, floorY: floorY, camera: frame.camera) { return nil }
            guard let points = DepthGrouping.itemPoints(kind, anchor: anchor, depth: depth, camera: frame.camera,
                                                        floorY: floorY) else { return nil }
            measurements.addFrame(points, to: id, kind: kind, camera: frame.camera)
            return points.count
        }
        var sampled: Set<UUID> = []
        if let subject, let count = sample(.subject, at: subject, for: subjectID) {
            sampled.insert(subjectID)
            see(subjectID, at: subject, pointCount: count, camera: frame.camera)
            // The outline follows the newest frames, so it is read after every one (`ScanMeasurements.outline`).
            subjectBounds = measurements.outline(for: subjectID)
        }
        for item in items {
            guard let count = sample(item.kind == .light ? .light : .camera, at: item.anchor, for: item.id) else {
                continue
            }
            sampled.insert(item.id)
            see(item.id, at: item.anchor, pointCount: count, camera: frame.camera)
            itemBounds[item.id] = measurements.outline(for: item.id)
        }
        addInViewTime(to: sampled, at: frame.timestamp)
        refreshResults()
        updateStates()
        return sampled
    }

    /// Booth demo: the time since the last sampled frame (at most `maxInViewGap`) goes to everything in view now.
    private func addInViewTime(to ids: Set<UUID>, at timestamp: Double) {
        let gap = min(max(timestamp - (lastSampleTime ?? timestamp), 0), Self.maxInViewGap)
        lastSampleTime = timestamp
        for id in ids { inViewSeconds[id, default: 0] += gap }
    }

    /// A frame that gave the item enough points counts as a view of it from where the phone is.
    private func see(_ id: UUID, at anchor: SIMD3<Float>, pointCount: Int, camera: CameraModel) {
        guard pointCount >= ViewSpread.minFramePoints else { return }
        let position = camera.cameraToWorld.columns.3
        viewSpreads[id, default: ViewSpread()].add(from: SIMD3(position.x, position.y, position.z), around: anchor)
    }

    /// Says "… added" once when the subject or an item turns usable and "… done" once when it turns done (the newest
    /// one's line when two change in one frame), and moves the next tap on to what is still missing.
    private func updateStates() {
        let states = itemStates
        let changed = states.filter { $0.value != .scanning && $0.value != lastStates[$0.key] }
        lastStates = states
        guard !changed.isEmpty else { return }
        if let item = items.last(where: { changed[$0.id] != nil }) {
            justDone = changed[item.id] == .done ? .item(item.name) : .added(item.name)
        } else {
            justDone = changed[subjectID] == .done ? .subject : .added("Subject")
        }
        advance()
    }

    /// The live results, and the values written onto the draft equipment as soon as they exist, so what a tag says
    /// is saved really is on the equipment.
    private func refreshResults() {
        let results = measurements.cachedResults(subject: subjectID, floorY: floorY ?? 0)
        subjectResult = subject == nil ? nil : results[subjectID]
        for index in items.indices {
            items[index].result = results[items[index].id]
        }
        write(results)
    }
}

// MARK: - Overlay & Tags
extension ScanViewModel {
    /// The one centred instruction (like Apple's Measure): what the last tap did, a step just done, a problem, or the
    /// current step, always with its small line when it has one.
    var instruction: ScanInstruction {
        ScanInstruction.current(step: currentStep, done: justDone,
                                problem: guidance ?? (isFloorMissing ? .floorNotFound : nil), feedback: feedback,
                                scanning: scanning ?? improving)
    }

    /// The view's timer: what a tap did has been shown long enough.
    func clearFeedback() {
        feedback = nil
    }

    /// Where a tag for `spot` goes on a screen of `size`; nil when the spot is not on the screen.
    func tagPosition(of spot: SIMD3<Float>, in size: CGSize) -> CGPoint? {
        camera.flatMap { ScanOverlay.screenPoint(of: spot, camera: $0, screenSize: size) }
    }

    /// The green outline around an item on a screen of `size`: its world box's corners, projected. Nil before it has
    /// points or when it is off the screen.
    func box(for item: ScanItem, in size: CGSize) -> CGRect? {
        box(of: itemBounds[item.id], in: size)
    }

    /// A10-106: the world box of every tapped item and the subject, drawn as 3D outlines in the camera view.
    var outlineBoxes: [UUID: WorldBox] {
        var boxes = itemBounds
        if let subjectBounds { boxes[subjectID] = subjectBounds }
        return boxes
    }

    /// The green outline around the subject.
    func subjectBox(in size: CGSize) -> CGRect? {
        box(of: subjectBounds, in: size)
    }
    private func box(of bounds: WorldBox?, in size: CGSize) -> CGRect? {
        guard let camera, let bounds else { return nil }
        return ScanOverlay.screenBox(of: bounds.corners, camera: camera, screenSize: size)
    }

    func isSaved(_ item: ScanItem) -> Bool {
        Self.values(of: item.result, hasFloor: floorY != nil) != nil
    }

    var subjectIsSaved: Bool { subjectResult?.status == .measured }

    /// What is written onto an item's equipment: the one rule for "measured" that the tag and the writing share.
    private static func values(of result: EquipmentResult?, hasFloor: Bool) -> SavedValues? {
        guard let result, result.status == .measured,
              let distance = result.distanceToSubject, let offset = result.floorOffset else { return nil }
        return SavedValues(distance: distance, offset: offset, height: hasFloor ? result.height : nil)
    }

    private struct SavedValues {
        let distance: Float
        let offset: SIMD2<Float>
        let height: Float?
    }

    // MARK: Finish and the plan

    /// Finish Scan's tap: finishes when it can; before that, sets nothing and says what to finish or add first.
    /// - Returns: true when the scan finished.
    @discardableResult
    func tryFinish() -> Bool {
        guard canFinish else {
            if let scanning {
                feedback = .finishFirst(scanning.name)
            } else {
                feedback = currentStep.tapKind.map(ScanFeedback.addFirst) ?? .pointAtFloorFirst
            }
            return false
        }
        finishTapped()
        return true
    }

    func finishTapped() {
        insertDraftSetup()
        stopListening()
        write(measurements.results(subject: subjectID, floorY: floorY ?? 0))
        draftSetup.alignAndOrientDiagram()
        storageController.save()
        scan?.stop()
    }

    func closeTapped() {
        storageController.deleteSetup(draftSetup)
        stopListening()
        scan?.discard()
    }

    /// Puts the draft setup into storage: at Finish, and for "Add Equipment Manually" on the message screens.
    /// if isManual true, it will add a single camera as a starting equipment
    func insertDraftSetup(isManual: Bool = false) {
        /// add single camera as a initial equipment
        if isManual {
            addStartingCamera()
        }
        storageController.addSetup(draftSetup)
    }

    func addStartingCamera() {
        let name = "Camera"
        let equipment = Equipment(
            category: .camera,
            name: name,
            position: CGPoint(x: 0, y: -100)
        )
        if equipment.distance.isEmpty {
            equipment.distance = "1.00"
        }
        equipment.syncPositionFromDistance()
        draftSetup.nodes.append(equipment)
        draftSetup.alignAndOrientDiagram()
    }

    /// Writes the subject's height onto the setup, and each measured item's distance, height and plan position onto
    /// its draft equipment: the plan has the phone's side at the bottom, 100 points to the metre. An item that could
    /// not be measured keeps empty values and stays at the centre. Done again at Finish with the final camera.
    private func write(_ results: [UUID: EquipmentResult]) {
        guard let subject, let camera else { return }
        if floorY != nil, results[subjectID]?.status == .measured, let height = results[subjectID]?.height {
            draftSetup.subjectHeight = Self.metres(height)
        }
        let phone = camera.cameraToWorld.columns.3
        let towardPhone = SIMD2(phone.x - subject.x, phone.z - subject.z)
        for equipment in draftSetup.nodes {
            guard let values = Self.values(of: results[equipment.id], hasFloor: floorY != nil) else { continue }
            let plan = PlanLayout.planOffset(values.offset, towardViewer: towardPhone)
            equipment.distance = Self.metres(values.distance)
            equipment.position = CGPoint(x: Double(plan.x) * 100, y: Double(plan.y) * 100)
            if let height = values.height {
                equipment.height = Self.metres(height)
            }
        }
    }

    /// "1.28": a plain number of metres, as `Equipment.syncDistanceFromPosition` writes it. The views add the unit.
    private static func metres(_ value: Float) -> String {
        String(format: "%.2f", value)
    }
}

// MARK: - Session Lifecycle & Guidance
extension ScanViewModel {
    private func stopListening() {
        stateTask?.cancel()
        framesTask?.cancel()
        guidance = nil
    }

    /// The tip for this frame, shown only once it held for a moment (`GuidanceHold`). Internal so tests can call it.
    func updateGuidance(for frame: ScanFrame) {
        let tip = ScanGuidance.guidance(tracking: frame.tracking, ambientIntensity: frame.ambientIntensity,
                                        depth: frame.depth, current: guidance)
        guidance = guidanceHold.update(tip, at: frame.timestamp)
    }
}

// MARK: - Session

extension ScanViewModel {
    func start() async {
        guard screen == .starting, scan == nil, !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        let newScan = makeScan()
        guard newScan.isLiDARSupported else {
            screen = .lidarUnsupported
            return
        }
        guard await cameraAllowed() else {
            screen = .cameraDenied
            return
        }
        listen(to: newScan)
        collectFrames(from: newScan)
        do {
            try newScan.start()
            scan = newScan
            screen = .scanning
        } catch {
            stopListening()
            handle(.failed(error as? ScanSessionError ?? ScanSessionError(error)))
        }
    }

    /// Called when the app comes back to the front, for example from Settings.
    func appBecameActive() async {
        guard screen == .cameraDenied, cameraPermission.status == .authorized else { return }
        scan = nil
        screen = .starting
        await start()
    }

    func handle(_ state: ScanSessionState) {
        switch state {
        case .failed(.cameraDenied): screen = .cameraDenied
        case .failed(.lidarUnsupported): screen = .lidarUnsupported
        case .failed(let error): screen = .failed(Self.message(for: error))
        case .idle, .running, .interrupted, .stopped, .discarded: break
        }
    }

    private func cameraAllowed() async -> Bool {
        switch cameraPermission.status {
        case .authorized: true
        case .notDetermined: await cameraPermission.request()
        case .denied: false
        }
    }

    private func listen(to scan: ScanSession) {
        stateTask?.cancel()
        let states = scan.states()
        stateTask = Task { [weak self] in
            for await state in states { self?.handle(state) }
        }
    }

    /// The newest frame for taps, the tips on every frame, and the painting five times a second.
    private func collectFrames(from scan: ScanSession) {
        framesTask?.cancel()
        let frames = scan.frames()
        framesTask = Task { [weak self] in
            for await frame in frames {
                guard !Task.isCancelled, let self else { return }
                self.latestFrame = frame
                self.updateGuidance(for: frame)
                if self.lastCollect.map({ frame.timestamp - $0 >= Self.collectInterval }) ?? true {
                    self.lastCollect = frame.timestamp
                    self.collect(from: frame)
                }
            }
        }
    }

    /// iOS's own error text is written for developers, so the screen says what to do instead.
    private static func message(for error: ScanSessionError) -> String {
        switch error {
        case .sessionFailed, .alreadyStarted: "Something interrupted the scan. Close it and start again."
        case .cameraDenied, .lidarUnsupported: ""
        }
    }
}

/// One tap that set something, with what it replaced, so Undo can put it back.
private enum TapRecord: Equatable {
    case subject(previous: SIMD3<Float>?)
    case item(UUID)
}
