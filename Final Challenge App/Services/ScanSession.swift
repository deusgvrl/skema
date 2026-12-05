/// Runs the ARKit + LiDAR scan and collects depth points (A10-4).

import ARKit
import Foundation
import Synchronization

nonisolated final class ScanSession: NSObject, ARSessionDelegate, @unchecked Sendable {
    /// The session to draw the camera and the points with (A10-68). It is a real `ARSession` in the app.
    let session: any ARSessionControlling

    private let supportsLiDAR: @Sendable () -> Bool
    private let delegateQueue = DispatchQueue(label: "ScanSession.delegate", qos: .userInitiated)
    private let frameBroadcast = Broadcast<ScanFrame>(bufferSize: 1)
    private let stateBroadcast = Broadcast<ScanSessionState>(bufferSize: 8)
    private let store: Mutex<Store>
    /// Booth demo (branch `demo/booth`): replaces each frame's LiDAR depth with the virtual studio's (`DemoDepth`).
    /// It runs on its own queue so ARKit never waits for it; a frame that comes while it is busy is skipped.
    private let demoDepth: (@Sendable (ScanFrame) -> ScanFrame)?
    private let demoQueue = DispatchQueue(label: "ScanSession.demoDepth", qos: .userInitiated)
    private let demoBusy = Mutex(false)

    private struct Store {
        var state = ScanSessionState.idle
        var throttle: FrameThrottle
        var planes = PlaneStore()
        /// False once `stopPlaneDetection` ran: ARKit no longer looks for planes.
        var detectsPlanes = true
    }

    init(
        session: any ARSessionControlling = ARSession(),
        frameInterval: TimeInterval = 1.0 / 15.0,
        supportsLiDAR: @escaping @Sendable () -> Bool = { ScanSession.deviceSupportsLiDAR() },
        demoDepth: (@Sendable (ScanFrame) -> ScanFrame)? = nil
    ) {
        self.session = session
        self.supportsLiDAR = supportsLiDAR
        self.demoDepth = demoDepth
        self.store = Mutex(Store(throttle: FrameThrottle(minimumInterval: frameInterval)))
        super.init()
        session.delegateQueue = delegateQueue
        session.delegate = self
    }

    static func deviceSupportsLiDAR() -> Bool {
        ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
    }

    /// LiDAR depth and (until `stopPlaneDetection`) floor planes. The scan never asks for the room mesh (D1): the Metal
    /// view hides outlines with the LiDAR depth, not with a mesh.
    static func makeConfiguration(detectsPlanes: Bool = true) -> ARWorldTrackingConfiguration {
        let configuration = ARWorldTrackingConfiguration()
        // Booth demo: an iPhone without LiDAR runs too; the scan measures the studio's fake depth (`DemoDepth`).
        configuration.frameSemantics = deviceSupportsLiDAR() ? [.sceneDepth] : []
        configuration.planeDetection = detectsPlanes ? [.horizontal] : []
        return configuration
    }

    /// False on iPhones without LiDAR. A10-67 shows its message when this is false. Booth demo: always true with
    /// `demoDepth`, which needs no LiDAR.
    var isLiDARSupported: Bool {
        demoDepth != nil || supportsLiDAR()
    }

    var state: ScanSessionState {
        store.withLock { $0.state }
    }

    var planes: [ScanPlane] {
        store.withLock { $0.planes.planes }
    }

    func frames() -> AsyncStream<ScanFrame> {
        frameBroadcast.stream()
    }

    func states() -> AsyncStream<ScanSessionState> {
        stateBroadcast.stream()
    }

    func start() throws {
        guard isLiDARSupported else { throw ScanSessionError.lidarUnsupported }
        try store.withLock { current in
            guard current.state == .idle else { throw ScanSessionError.alreadyStarted }
            current.state = .running
        }
        stateBroadcast.yield(.running)
        session.run(Self.makeConfiguration(), options: [.resetTracking, .removeExistingAnchors])
    }

    /// Stops ARKit's search for planes (A10-121). It runs the session once more with the same configuration minus plane
    /// detection and with no run options, so tracking and the anchors stay. It does nothing when the scan is not
    /// running or when the search is already off.
    func stopPlaneDetection() {
        let shouldStop = store.withLock { current -> Bool in
            guard current.state == .running, current.detectsPlanes else { return false }
            current.detectsPlanes = false
            return true
        }
        guard shouldStop else { return }
        session.run(Self.makeConfiguration(detectsPlanes: false), options: [])
    }

    func stop() {
        end(as: .stopped)
    }

    func discard() {
        end(as: .discarded)
    }

    // MARK: - Steps the delegate methods take (internal so tests can call them)

    /// True when the scan is running and the frame is not too soon after the last one.
    func acceptsFrame(at timestamp: TimeInterval) -> Bool {
        store.withLock { current in
            current.state == .running && current.throttle.accepts(timestamp)
        }
    }

    func deliver(_ frame: ScanFrame) {
        frameBroadcast.yield(frame)
    }

    func updatePlanes(_ planes: [ScanPlane]) {
        guard !planes.isEmpty else { return }
        store.withLock { current in
            guard !current.state.isFinished else { return }
            current.planes.upsert(planes)
        }
    }

    func removePlanes(_ ids: [UUID]) {
        store.withLock { $0.planes.remove(ids) }
    }

    func fail(with error: any Error) {
        end(as: .failed(ScanSessionError(error)))
    }

    func setInterrupted(_ interrupted: Bool) {
        let newState = store.withLock { current -> ScanSessionState? in
            switch (current.state, interrupted) {
            case (.running, true):
                current.state = .interrupted
            case (.interrupted, false):
                current.state = .running
            default:
                return nil
            }
            return current.state
        }
        if let newState {
            stateBroadcast.yield(newState)
        }
    }

    private func end(as endState: ScanSessionState) {
        let changed = store.withLock { current -> Bool in
            guard !current.state.isFinished else { return false }
            current.state = endState
            if endState == .discarded {
                current.planes.removeAll()
            }
            return true
        }
        guard changed else { return }
        session.pause()
        stateBroadcast.yield(endState)
        stateBroadcast.finish()
        frameBroadcast.finish()
    }

    // MARK: - ARSessionDelegate (runs on `delegateQueue`)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard acceptsFrame(at: frame.timestamp) else { return }
        let scanFrame = ScanFrame(frame, planes: planes)
        guard let demoDepth else {
            deliver(scanFrame)
            return
        }
        let isFree = demoBusy.withLock { busy -> Bool in
            guard !busy else { return false }
            busy = true
            return true
        }
        guard isFree else { return }
        demoQueue.async { [weak self] in
            guard let self else { return }
            deliver(demoDepth(scanFrame))
            demoBusy.withLock { $0 = false }
        }
    }

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) {
        updatePlanes(anchors.compactMap { ScanPlane($0) })
    }

    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) {
        updatePlanes(anchors.compactMap { ScanPlane($0) })
    }

    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) {
        removePlanes(anchors.map(\.identifier))
    }

    func session(_ session: ARSession, didFailWithError error: any Error) {
        fail(with: error)
    }

    func sessionWasInterrupted(_ session: ARSession) {
        setInterrupted(true)
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        setInterrupted(false)
    }
}
