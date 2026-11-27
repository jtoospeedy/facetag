// No SwiftUI in this module: MWDATDisplay's `Text`, `Image` and `Button` would collide.
import CoreGraphics
import FaceTagCore
import LatencyKit
import MWDATDisplay
import os
import UIKit

/// The two ways of drawing faces on a display that has no absolute positioning
/// (Phase 0 answer 10). Both are built; Gate 3 measures them and keeps the faster one.
public enum OverlayStrategyKind: String, CaseIterable, Sendable {
    /// Phone draws boxes + labels into a display-sized image sent with `Image(image:)`.
    /// True face-sized boxes; larger Bluetooth payload.
    case bitmap
    /// `IconName.fourCornerFrame` + `Text`, positioned with FlexBox padding.
    /// Tiny payload; fixed-size marker.
    case iconLabel
    /// A face-sized hollow box of four thin `.card` bars plus `Text`, positioned with
    /// FlexBox padding. Small payload; real box size (Gate 4).
    case boxFrame

    /// The strategy implementation for this kind.
    public func makeStrategy() -> any OverlayLayoutStrategy {
        switch self {
        case .bitmap: BitmapOverlayStrategy()
        case .iconLabel: IconLabelOverlayStrategy()
        case .boxFrame: BoxFrameOverlayStrategy()
        }
    }
}

/// Something that can show a display tree. `MWDATDisplay.Display` in the app; a fake in tests.
public protocol DisplaySending: Sendable {
    func sendRoot(_ root: FlexBox) async throws
    func clearDisplay() async throws
}

extension Display: DisplaySending {
    public func sendRoot(_ root: FlexBox) async throws {
        try await send(root)
    }
}

/// One built display tree.
public struct OverlayRoot: Sendable {
    public let root: FlexBox
    /// The image inside the tree (strategy A), kept so its size can be estimated.
    public let image: UIImage?

    public init(root: FlexBox, image: UIImage?) {
        self.root = root
        self.image = image
    }
}

/// Turns a display model into one root `FlexBox`. Each send replaces the whole screen.
public protocol OverlayLayoutStrategy: Sendable {
    var kind: OverlayStrategyKind { get }
    func makeRoot(for model: OverlayModel) throws -> OverlayRoot
}

/// What the renderer has done. Read with `DisplayRenderer.counters()`.
public struct RendererCounters: Sendable, Equatable {
    /// States handed to `submit`/`render`.
    public var statesSubmitted = 0
    /// States replaced by a newer one before they were sent (newest wins).
    public var statesCoalesced: UInt64 = 0
    /// Display sends started / completed / failed (clears not included).
    public var sendsStarted = 0
    public var sendsCompleted = 0
    public var sendsFailed = 0
    /// States not re-sent because nothing structural changed and no marker moved by at
    /// least `SendPacingPolicy.minMoveDisplayPx` (identical pictures included).
    public var duplicatesSkipped = 0
    /// Move-only states that waited for the pacing gap before being sent.
    public var pacedWaits = 0
    /// States taken while pacing and then replaced by a newer one (also in `statesCoalesced`).
    public var supersededWhilePacing: UInt64 = 0
    /// States dropped because no display was attached.
    public var droppedWhileDetached = 0
    /// `clearDisplay()` calls made.
    public var clears = 0
    /// Most sends ever in flight at once. Must stay ≤ 1.
    public var maxConcurrentSends = 0
    /// Last completed send, building included (ms).
    public var lastSendMs: Double?
    /// Strategy A: PNG size of the last sent image, a proxy for the Bluetooth payload
    /// (the SDK's own encoding is not visible). Nil for strategy B.
    public var lastImagePNGBytes: Int?
    public var lastError: String?

    public init() {}
}

/// Draws `OverlayState` on the glasses.
///
/// Two-tier: boxes are sent as soon as a face is detected, then the same faces are sent
/// again with labels when matching finishes (callers just submit each new state).
/// Sends are gated and paced by `pacing` (`SendPacingPolicy`): move-only states below the
/// movement threshold are skipped, and move-only states wait for the pacing gap after the
/// last completion; structural changes (faces, labels, edge arrows) go at once.
/// **At most one send is in flight**: states go into a one-value `LatestValueSlot`, a
/// single pump task sends them one at a time, and a newer state replaces any state still
/// waiting (Phase 0 answer 12).
///
/// Each send is timed as `PipelineStage.displaySend` (tree building + `Display.send`
/// round trip) on `latency`. If `feltLatency` is given, it also records the felt latency
/// at send completion: `.endToEndBox` (frame arrival → first send showing that frame's
/// boxes) and `.endToEndLabel` (match's frame arrival → first send showing a *changed*
/// label text for that face; a re-match with the same text shows nothing new).
public final class DisplayRenderer: OverlayRenderer {
    public let mapping: any DisplayCoordinateMapping
    public let positioner: OverlayPositioner?
    public let latency: LatencyTracker?
    public let feltLatency: LatencyTracker?

    private let core: Core

    public init(strategy: OverlayStrategyKind = .iconLabel,
                mapping: any DisplayCoordinateMapping,
                positioner: OverlayPositioner? = nil,
                latency: LatencyTracker?,
                feltLatency: LatencyTracker? = nil,
                pacing: SendPacingPolicy = .standard) {
        self.mapping = mapping
        self.positioner = positioner
        self.latency = latency
        self.feltLatency = feltLatency
        self.core = Core(strategy: strategy.makeStrategy(), mapping: mapping, positioner: positioner,
                         latency: latency, feltLatency: feltLatency, pacing: pacing)
        let core = self.core
        Task.detached(priority: .userInitiated) { await core.pump() }
    }

    deinit {
        core.slot.finish()
    }

    /// Starts sending to `display` (call once the Display capability reports `.started`).
    public func attach(_ display: any DisplaySending) {
        core.state.withLock {
            $0.sink = display
            $0.lastModel = nil
            $0.lastWasClear = false
        }
    }

    public func detach() {
        core.state.withLock { $0.sink = nil }
    }

    public var isAttached: Bool { core.state.withLock { $0.sink != nil } }

    /// The current strategy. Switching forces the next state to be re-sent.
    /// Forgets the last sent picture, so the next state is sent even if its model is
    /// unchanged (e.g. after an `OverlayAppearance` change).
    public func invalidate() {
        core.state.withLock { $0.lastModel = nil }
    }

    public var strategyKind: OverlayStrategyKind {
        get { core.state.withLock { $0.strategy.kind } }
        set {
            core.state.withLock {
                guard $0.strategy.kind != newValue else { return }
                $0.strategy = newValue.makeStrategy()
                $0.lastModel = nil
            }
        }
    }

    /// The send gating and pacing policy. Switchable at runtime (A/B at hardware sessions).
    public var pacing: SendPacingPolicy {
        get { core.state.withLock { $0.pacer.policy } }
        set { core.state.withLock { $0.pacer.policy = newValue } }
    }

    /// Queues `state` for display and returns at once. Newest wins.
    @discardableResult
    public func submit(_ state: OverlayState) -> UInt64 {
        core.enqueue(.state(state))
    }

    /// `OverlayRenderer`: queues `state` (see `submit`). Does not wait for the send.
    public func render(_ state: OverlayState) async throws {
        submit(state)
    }

    /// Queues a clear and waits until it (or a newer state that replaced it) has been
    /// handled. Throws if the clear itself failed.
    public func clear() async throws {
        let generation = core.enqueue(.clear)
        await core.waitUntilHandled(generation)
        if let error = core.state.withLock({ $0.clearErrors[generation] }) {
            core.state.withLock { _ = $0.clearErrors.removeValue(forKey: generation) }
            throw DisplayRendererError.clearFailed(error)
        }
    }

    /// Waits until everything submitted so far has been sent, skipped or replaced.
    public func waitUntilIdle() async {
        let generation = core.state.withLock { $0.submittedGeneration }
        await core.waitUntilHandled(generation)
    }

    public func counters() -> RendererCounters {
        var c = core.state.withLock { $0.counters }
        c.statesCoalesced = core.slot.droppedCount + c.supersededWhilePacing
        return c
    }

    /// The model the last completed send showed (nil after a clear).
    public var lastSentModel: OverlayModel? { core.state.withLock { $0.lastModel } }
}

public enum DisplayRendererError: Error, Equatable, CustomStringConvertible {
    case clearFailed(String)

    public var description: String {
        switch self {
        case .clearFailed(let reason): "Clearing the glasses display failed: \(reason)"
        }
    }
}

// MARK: - Pump

extension DisplayRenderer {
    enum JobKind: Sendable {
        case state(OverlayState)
        case clear
    }

    struct Job: Sendable {
        let generation: UInt64
        let kind: JobKind
    }

    struct State: Sendable {
        var strategy: any OverlayLayoutStrategy
        var sink: (any DisplaySending)?
        var lastModel: OverlayModel?
        var lastWasClear = false
        var counters = RendererCounters()
        var submittedGeneration: UInt64 = 0
        var handledGeneration: UInt64 = 0
        var waiters: [(UInt64, CheckedContinuation<Void, Never>)] = []
        var clearErrors: [UInt64: String] = [:]
        var inFlight = 0
        /// Completed sends that carried an image (strategy A), for size sampling.
        var imageSends = 0
        /// Felt-latency bookkeeping: newest box frame and per-track label frame already recorded.
        var feltBoxFrame: MonotonicTime?
        var feltLabelFrames: [UInt64: MonotonicTime] = [:]
        /// Label text last measured per face: re-matches with the same text aren't new.
        var feltLabelTexts: [UInt64: String] = [:]
        var pacer: SendPacer

        init(strategy: any OverlayLayoutStrategy, pacing: SendPacingPolicy) {
            self.strategy = strategy
            self.pacer = SendPacer(policy: pacing)
        }
    }

    /// Everything the pump needs, owned separately so the pump task does not keep the
    /// renderer alive (deinit finishes the slot, which ends the pump).
    final class Core: Sendable {
        let slot = LatestValueSlot<Job>()
        let state: OSAllocatedUnfairLock<State>
        let mapping: any DisplayCoordinateMapping
        let positioner: OverlayPositioner?
        let latency: LatencyTracker?
        let feltLatency: LatencyTracker?
        /// Sample the PNG size every this many image sends (encoding costs a few ms).
        static let imageSizeSampleEvery = 5
        /// While pacing, how often the pump checks for a newer state.
        static let pacingPoll: Duration = .milliseconds(4)

        init(strategy: any OverlayLayoutStrategy, mapping: any DisplayCoordinateMapping,
             positioner: OverlayPositioner?, latency: LatencyTracker?, feltLatency: LatencyTracker?,
             pacing: SendPacingPolicy) {
            self.state = OSAllocatedUnfairLock(initialState: State(strategy: strategy, pacing: pacing))
            self.mapping = mapping
            self.positioner = positioner
            self.latency = latency
            self.feltLatency = feltLatency
        }

        func enqueue(_ kind: JobKind) -> UInt64 {
            let generation = state.withLock { s -> UInt64 in
                s.submittedGeneration += 1
                if case .state = kind { s.counters.statesSubmitted += 1 }
                return s.submittedGeneration
            }
            slot.put(Job(generation: generation, kind: kind))
            return generation
        }

        func waitUntilHandled(_ generation: UInt64) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = state.withLock { s -> Bool in
                    if s.handledGeneration >= generation { return true }
                    s.waiters.append((generation, continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        }

        private func markHandled(_ generation: UInt64) {
            let ready = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                s.handledGeneration = max(s.handledGeneration, generation)
                let (done, waiting) = s.waiters.reduce(into: ([CheckedContinuation<Void, Never>](), [(UInt64, CheckedContinuation<Void, Never>)]())) {
                    if $1.0 <= s.handledGeneration { $0.0.append($1.1) } else { $0.1.append($1) }
                }
                s.waiters = waiting
                return done
            }
            ready.forEach { $0.resume() }
        }

        func pump() async {
            while let job = await slot.next() {
                let handled = await handle(job)
                markHandled(handled)
            }
            // Finished: release anyone still waiting.
            let leftover = state.withLock { s -> [CheckedContinuation<Void, Never>] in
                let w = s.waiters.map(\.1)
                s.waiters = []
                s.handledGeneration = s.submittedGeneration
                return w
            }
            leftover.forEach { $0.resume() }
        }

        /// Handles `job`, or a newer job that replaced it while pacing. Returns the
        /// generation actually handled (everything up to it is done).
        private func handle(_ first: Job) async -> UInt64 {
            var job = first
            while true {
                guard let sink = state.withLock({ $0.sink }) else {
                    if case .state = job.kind { state.withLock { $0.counters.droppedWhileDetached += 1 } }
                    return job.generation
                }
                guard case .state(let overlay) = job.kind else {
                    await sendClear(to: sink, generation: job.generation)
                    return job.generation
                }
                let now = MonotonicTime.now()
                let shift = positioner?.shift(since: overlay.timestamp, now: now) ?? .zero
                let model = OverlayModelBuilder.build(overlay, mapping: mapping, shift: shift)
                if model.isEmpty {
                    await sendClear(to: sink, generation: nil)
                    return job.generation
                }
                let (strategy, decision) = state.withLock { s in
                    (s.strategy, s.pacer.decide(model, lastSent: s.lastModel, now: now))
                }
                switch decision {
                case .skip:
                    state.withLock { $0.counters.duplicatesSkipped += 1 }
                    return job.generation
                case .send:
                    await send(model, with: strategy, to: sink)
                    return job.generation
                case .wait(let until):
                    state.withLock { $0.counters.pacedWaits += 1 }
                    // Wait out the gap, but take any newer state at once: it may be priority,
                    // and either way it replaces this one (newest wins).
                    if let newer = await waitForGapOrNewerJob(until: until) {
                        state.withLock { $0.counters.supersededWhilePacing += 1 }
                        job = newer
                    }
                    // Re-evaluate: the gap has passed (send) or a newer state arrived.
                }
            }
        }

        /// Sleeps until `until`, returning early with a newer job if one arrives.
        private func waitForGapOrNewerJob(until: MonotonicTime) async -> Job? {
            while MonotonicTime.now() < until {
                if slot.hasPending { return await slot.next() }
                let remaining = until.seconds(since: .now())
                try? await Task.sleep(for: min(Self.pacingPoll, .seconds(max(0, remaining))))
            }
            return slot.hasPending ? await slot.next() : nil
        }

        private func send(_ model: OverlayModel, with strategy: any OverlayLayoutStrategy,
                          to sink: any DisplaySending) async {
            state.withLock { s in
                s.inFlight += 1
                s.counters.sendsStarted += 1
                s.counters.maxConcurrentSends = max(s.counters.maxConcurrentSends, s.inFlight)
            }
            let start = MonotonicTime.now()
            let interval = latency?.begin(.displaySend)
            var image: UIImage?
            do {
                let built = try strategy.makeRoot(for: model)
                image = built.image
                try await sink.sendRoot(built.root)
                let completed = MonotonicTime.now()
                let ms = completed.milliseconds(since: start)
                if let interval { latency?.end(interval) }
                state.withLock { s in
                    s.pacer.recordSend(ms: ms, completedAt: completed)
                    s.inFlight -= 1
                    s.counters.sendsCompleted += 1
                    s.counters.lastSendMs = ms
                    s.lastModel = model
                    s.lastWasClear = false
                }
                recordFeltLatency(for: model)
            } catch {
                state.withLock { s in
                    s.inFlight -= 1
                    s.counters.sendsFailed += 1
                    s.counters.lastError = String(describing: error)
                }
            }
            if let image {
                // The first image send and every `imageSizeSampleEvery`-th one after it.
                let sample = state.withLock { s -> Bool in
                    s.imageSends += 1
                    return (s.imageSends - 1) % Self.imageSizeSampleEvery == 0
                }
                if sample {
                    let bytes = image.pngData()?.count
                    state.withLock { $0.counters.lastImagePNGBytes = bytes }
                }
            }
        }

        private func sendClear(to sink: any DisplaySending, generation: UInt64?) async {
            let alreadyClear = state.withLock { $0.lastWasClear }
            if alreadyClear { return }
            do {
                try await sink.clearDisplay()
                state.withLock { s in
                    s.counters.clears += 1
                    s.lastWasClear = true
                    s.lastModel = nil
                }
            } catch {
                state.withLock { s in
                    s.counters.lastError = String(describing: error)
                    if let generation { s.clearErrors[generation] = String(describing: error) }
                }
            }
        }

        private func recordFeltLatency(for model: OverlayModel) {
            guard let feltLatency else { return }
            let now = MonotonicTime.now()
            let (newBox, newLabels) = state.withLock { s -> (Bool, [MonotonicTime]) in
                var newBox = false
                if s.feltBoxFrame.map({ model.boxFrameTime > $0 }) ?? true {
                    s.feltBoxFrame = model.boxFrameTime
                    newBox = true
                }
                var labels: [MonotonicTime] = []
                for item in model.items {
                    guard let t = item.labelFrameTime, let text = item.label else { continue }
                    if s.feltLabelFrames[item.id].map({ t > $0 }) ?? true, s.feltLabelTexts[item.id] != text {
                        s.feltLabelFrames[item.id] = t
                        s.feltLabelTexts[item.id] = text
                        labels.append(t)
                    }
                }
                let live = Set(model.items.map(\.id))
                s.feltLabelFrames = s.feltLabelFrames.filter { live.contains($0.key) }
                s.feltLabelTexts = s.feltLabelTexts.filter { live.contains($0.key) }
                return (newBox, labels)
            }
            if newBox { feltLatency.record(.endToEndBox, milliseconds: now.milliseconds(since: model.boxFrameTime)) }
            for t in newLabels { feltLatency.record(.endToEndLabel, milliseconds: now.milliseconds(since: t)) }
        }
    }
}
