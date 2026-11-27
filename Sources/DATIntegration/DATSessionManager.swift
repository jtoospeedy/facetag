import CoreGraphics
import FaceTagCore
import Foundation
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATMotion
import Observation
import os

/// FaceTag's view of the app's registration with the Meta AI app. Mirrors the SDK's
/// `RegistrationState` so the app target never imports MWDAT.
public enum GlassesRegistration: String, Sendable, Equatable {
    /// Meta AI app not available (not installed, or registration not possible right now).
    case unavailable
    /// Ready to register.
    case available
    case registering
    case registered

    init(_ state: RegistrationState) {
        switch state {
        case .unavailable: self = .unavailable
        case .available: self = .available
        case .registering: self = .registering
        case .registered: self = .registered
        @unknown default: self = .unavailable
        }
    }
}

/// Glasses session lifecycle as the UI sees it.
public enum GlassesSessionStatus: Sendable, Equatable {
    case idle
    case connecting
    case started
    /// Paused by the app or the device (e.g. another experience took over). FaceTag waits
    /// for the device to resume; it never restarts a paused session.
    case paused
    case stopping
    case stopped
    case failed(String)
}

/// One capability's lifecycle (Display, Motion, Camera) as the UI sees it.
public enum CapabilityStatus: Sendable, Equatable {
    /// Not attached.
    case off
    case starting
    /// Attached and ready; the consumer starts it (Motion, Camera).
    case ready
    case running
    case paused
    /// The capability isn't available for this device, tier or frame source; the session goes on without it.
    case unavailable(String)
    case failed(String)

    public var isUsable: Bool {
        switch self {
        case .ready, .running, .paused: true
        default: false
        }
    }
}

/// SDK settings FaceTag asks for (Phase 0 answers 14, 22).
public enum DATConfiguration {
    /// Wi-Fi: 720×1280 portrait at 15 fps. Bluetooth Classic: 504×896 at 15 fps, because
    /// `.high` is reported to fall back to about that within 15–25 s on that link. Decoded
    /// frames either way. Consumers use the delivered frame size, never these constants.
    public static func streamConfiguration(for link: DATCameraLink = .current) -> StreamConfiguration {
        switch link {
        case .wifi:
            StreamConfiguration(videoCodec: .raw, resolution: .high, frameRate: StreamConstants.frameRate)
        case .bluetoothClassic:
            StreamConfiguration(videoCodec: .raw, resolution: bluetoothClassicLow ? .low : .medium,
                                frameRate: bluetoothClassicFrameRate)
        }
    }

    /// Latency A/B (2026-11-26): DEBUG launch args `-FaceTagBTCResolution low` and
    /// `-FaceTagBTCFPS <7|15|24|30>` override the Bluetooth Classic stream request. On the
    /// glasses the SDK kept switching between 504×896 and 360×640, and each switch rebuilds
    /// the overlay.
    static var bluetoothClassicLow: Bool {
        UserDefaults.standard.string(forKey: "FaceTagBTCResolution") == "low"
    }

    static var bluetoothClassicFrameRate: UInt {
        let requested = UserDefaults.standard.integer(forKey: "FaceTagBTCFPS")
        return [7, 15, 24, 30].contains(requested) ? UInt(requested) : StreamConstants.frameRate
    }

    /// The SDK's own frame size for the link's configured resolution (portrait).
    public static func configuredFrameSize(for link: DATCameraLink = .current) -> CGSize {
        let size = streamConfiguration(for: link).resolution.videoFrameSize
        return CGSize(width: Int(size.width), height: Int(size.height))
    }

    /// The configured size for this build's link.
    public static var configuredFrameSize: CGSize { configuredFrameSize(for: .current) }

    public static var configuredFrameRate: UInt { streamConfiguration().frameRate }

    /// True when frames arrive decoded (`.raw`), as the pipeline expects. (`.hvc1` frames would
    /// need decoding; `makeUIImage()` is reported to return nil for them.)
    public static var deliversDecodedFrames: Bool { streamConfiguration().videoCodec == .raw }

    /// Gyro at 60 Hz for overlay compensation.
    public static func motionConfiguration() -> MotionConfiguration {
        MotionConfiguration(samplingRate: .hz60)
    }

    /// The query item the Meta AI app adds to callback URLs.
    public static let callbackQueryItem = "metaWearablesAction"

    /// True if `url` is a Meta AI callback that the SDK should handle.
    public static func isWearablesCallback(_ url: URL) -> Bool {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .contains { $0.name == callbackQueryItem } == true
    }
}

/// Owns the connection to the glasses: SDK configuration, registration with Meta AI,
/// the `DeviceSession`, and the Display, Motion and Camera capabilities on it.
///
/// `startSession` brings up, in order: the session (display-capable glasses only), Display
/// (waits for `DisplayState.started`, then exposes `display` for OverlayKit), Motion
/// (attached stopped; the consumer calls `motionSource.start()`), and, only when the frame
/// source is a DAT camera, the Camera (attached; the consumer calls `frameSource.start()`).
/// Display, Motion and Camera failures don't fail the session: each shows up in its own
/// status, and the rest keeps working.
///
/// Only this module and OverlayKit import MWDAT. The app sees frames through `FrameSource`,
/// motion through `MotionSource`, and the display through `display` (handed to OverlayKit).
@MainActor
@Observable
public final class DATSessionManager {
    public private(set) var registration: GlassesRegistration = .unavailable
    public private(set) var sessionStatus: GlassesSessionStatus = .idle
    public private(set) var displayStatus: CapabilityStatus = .off
    public private(set) var motionStatus: CapabilityStatus = .off
    public private(set) var cameraStatus: CapabilityStatus = .off
    /// The frame source the current session was started for.
    public private(set) var activeFrameSourceKind: FrameSourceKind?
    /// Name of the connected glasses, once a session has a device.
    public private(set) var glassesName: String?
    /// Last user-visible error from a DAT call.
    public private(set) var lastError: String?
    /// Set when the glasses reported that their DAT app needs an update.
    public private(set) var needsGlassesAppUpdate = false
    /// The Display capability once it has started; nil otherwise. OverlayKit sends to it.
    public private(set) var display: Display?

    /// Frames from the glasses camera (DAT). Attached only for `.glassesCamera`/`.mockGlasses`.
    public let frameSource: DATFrameSource
    /// Gyro samples from the glasses IMU.
    public let motionSource: DATMotionSource

    @ObservationIgnored private var registrationTask: Task<Void, Never>?
    @ObservationIgnored private var deviceSelector: AutoDeviceSelector?
    @ObservationIgnored private var deviceSession: DeviceSession?
    @ObservationIgnored private var camera: Camera?
    @ObservationIgnored private var sessionTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var sessionTokens = ListenerTokenBag()
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private let log = Logger(subsystem: LatencySubsystem.name, category: "Session")

    public init() {
        self.frameSource = DATFrameSource()
        self.motionSource = DATMotionSource()
    }

    // MARK: SDK and registration

    /// Configures the SDK. Call once at launch, before anything else touches DAT.
    /// Returns a description of the failure, or nil on success. Already configured counts as success.
    public static func configureSDK() -> String? {
        do throws(WearablesError) {
            try Wearables.configure()
            return nil
        } catch .alreadyConfigured {
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Starts mirroring the SDK's registration state into `registration`.
    public func startObservingRegistration() {
        guard registrationTask == nil else { return }
        let wearables = Wearables.shared
        registration = GlassesRegistration(wearables.registrationState)
        registrationTask = Task { [weak self] in
            for await state in wearables.registrationStateStream() {
                self?.registration = GlassesRegistration(state)
            }
        }
    }

    /// Reads the SDK's registration state now (also refreshes `registration`).
    @discardableResult
    public func refreshRegistration() -> GlassesRegistration {
        registration = GlassesRegistration(Wearables.shared.registrationState)
        return registration
    }

    /// Opens the Meta AI app to register FaceTag. The result arrives through
    /// `handleOpenURL(_:)` and then `registration`.
    public func startRegistration() async {
        lastError = nil
        do {
            try await Wearables.shared.startRegistration()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Unregisters FaceTag from Meta AI (frees the single Developer Mode app slot).
    public func startUnregistration() async {
        lastError = nil
        do {
            try await Wearables.shared.startUnregistration()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Forwards a Meta AI callback URL to the SDK. Returns true if the SDK handled it.
    @discardableResult
    public func handleOpenURL(_ url: URL) async -> Bool {
        guard DATConfiguration.isWearablesCallback(url) else { return false }
        do {
            return try await Wearables.shared.handleUrl(url)
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    /// Opens the Meta AI screen that updates the DAT app on the glasses.
    public func openGlassesAppUpdate() async {
        do {
            try await Wearables.shared.openDATGlassesAppUpdate()
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Camera permission (DAT camera only)

    /// The Meta AI camera permission for FaceTag (silent query).
    public func glassesCameraPermissionGranted() async -> Bool {
        (try? await Wearables.shared.checkPermissionStatus(.camera)) == .granted
    }

    /// Asks Meta AI for camera permission. This switches to the Meta AI app, so call it only
    /// after telling the user.
    public func requestGlassesCameraPermission() async -> Bool {
        do {
            return try await Wearables.shared.requestPermission(.camera) == .granted
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: Session

    /// Creates and starts the `DeviceSession` with display-capable glasses, then attaches
    /// Display, Motion and (for DAT frame sources) Camera.
    ///
    /// - Parameters:
    ///   - frameSourceKind: where the pipeline's frames come from. Personal tier defaults to
    ///     the iPhone camera, so no DAT camera is attached.
    ///   - requestCameraPermission: for DAT cameras, ask Meta AI if not yet granted (switches apps).
    /// - Throws: `DATIntegrationError` when the session itself can't start. Capability
    ///   problems don't throw; they show up in `displayStatus`, `motionStatus` and `cameraStatus`.
    public func startSession(frameSourceKind: FrameSourceKind = .defaultForCurrentBuild,
                             requestCameraPermission: Bool = true) async throws {
        switch sessionStatus {
        case .connecting, .started, .paused, .stopping: return
        case .idle, .stopped, .failed: break
        }
        sessionStatus = .connecting
        lastError = nil
        stopRequested = false
        activeFrameSourceKind = frameSourceKind
        do {
            let session = try await createAndStartSession()
            await attachDisplay(to: session)
            attachMotion(to: session)
            if frameSourceKind.usesDATCamera {
                await attachCamera(to: session, requestPermission: requestCameraPermission)
            } else {
                cameraStatus = .unavailable("Frames come from the \(frameSourceKind.displayName).")
            }
        } catch {
            let message = (error as? DATIntegrationError)?.description ?? error.localizedDescription
            lastError = message
            await tearDown(stopSession: true)
            sessionStatus = .failed(message)
            throw error
        }
    }

    /// Stops Display, then Motion and Camera, then the session, and drops every listener.
    public func stopSession() async {
        guard deviceSession != nil || sessionStatus != .idle else { return }
        stopRequested = true
        sessionStatus = .stopping
        await tearDown(stopSession: true)
        sessionStatus = .stopped
    }

    /// Takes an in-stream photo from the glasses camera (stream ↔ photo calibration).
    public func captureInStreamPhoto() async throws -> Data {
        try await frameSource.captureInStreamPhoto()
    }

    // MARK: Bring-up steps

    private func createAndStartSession() async throws -> DeviceSession {
        let wearables = Wearables.shared
        guard refreshRegistration() == .registered else { throw DATIntegrationError.notRegistered }

        let selector = AutoDeviceSelector(wearables: wearables, filter: { $0.supportsDisplay() })
        deviceSelector = selector
        // Poll rather than wait on activeDeviceStream(): a device that becomes active between
        // a check and the subscription would otherwise be missed. Then wait for the link and
        // check compatibility, as Meta's Display guidance asks, before creating the session.
        try await withTimeout(DATTimeouts.activeDevice, step: "looking for display glasses") {
            while true {
                if let id = selector.activeDevice, let device = wearables.deviceForIdentifier(id),
                   device.linkState == .connected {
                    return
                }
                try await Task.sleep(for: DATTimeouts.pollInterval)
            }
        }
        if let id = selector.activeDevice, let device = wearables.deviceForIdentifier(id) {
            switch device.compatibility() {
            case .deviceUpdateRequired:
                throw DATIntegrationError.session("The glasses need a firmware update. Open Meta AI → Devices to update them.")
            case .sdkUpdateRequired:
                throw DATIntegrationError.session("This FaceTag build's SDK is too old for the glasses. Rebuild with a newer SDK.")
            case .compatible, .undefined:
                break
            @unknown default:
                break
            }
        }

        let session: DeviceSession
        do throws(DeviceSessionError) {
            session = try wearables.createSession(deviceSelector: selector)
        } catch {
            throw mapSessionError(error)
        }
        deviceSession = session
        glassesName = session.device?.nameOrId()

        // Subscribe before start() so no transition is missed.
        let states = session.stateStream()
        let errors = session.errorStream()
        let startupStates = session.stateStream()
        observe(session: session, states: states, errors: errors)

        do throws(DeviceSessionError) {
            try session.start()
        } catch {
            throw mapSessionError(error)
        }
        try await withTimeout(DATTimeouts.sessionStart, step: "starting the glasses session") {
            for await state in startupStates {
                if state == .started { return }
                if state == .stopped { throw DATIntegrationError.sessionStoppedWhileStarting }
            }
            throw DATIntegrationError.sessionStoppedWhileStarting
        }
        sessionStatus = .started
        glassesName = session.device?.nameOrId() ?? glassesName
        return session
    }

    private func attachDisplay(to session: DeviceSession) async {
        displayStatus = .starting
        do {
            let display = try session.addDisplay()
            let (startup, startupContinuation) = AsyncStream.makeStream(of: DisplayState.self)
            display.statePublisher.listen { [weak self] state in
                startupContinuation.yield(state)
                Task { @MainActor in self?.handleDisplayState(state) }
            }.store(in: sessionTokens)
            display.start()
            if display.state != .started {
                try await withTimeout(DATTimeouts.displayStart, step: "starting the glasses display") {
                    for await state in startup where state == .started { return }
                    throw DATIntegrationError.displayNotRunning
                }
            }
            startupContinuation.finish()
            self.display = display
            displayStatus = .running
        } catch {
            let message = describe(error)
            displayStatus = .failed(message)
            lastError = message
            log.error("Display failed to start: \(message, privacy: .public)")
        }
    }

    private func attachMotion(to session: DeviceSession) {
        motionStatus = .starting
        do {
            guard let motion = try session.addMotion(configuration: DATConfiguration.motionConfiguration()) else {
                motionStatus = .unavailable("Motion isn't available on these glasses or for this app (experimental).")
                return
            }
            motionSource.attach(motion) { [weak self] event in
                Task { @MainActor in self?.handleMotionEvent(event) }
            }
            motionStatus = .ready
        } catch {
            motionStatus = .unavailable(describe(error))
            log.error("Motion did not attach: \(self.describe(error), privacy: .public)")
        }
    }

    private func attachCamera(to session: DeviceSession, requestPermission: Bool) async {
        cameraStatus = .starting
        var granted = await glassesCameraPermissionGranted()
        if !granted, requestPermission {
            granted = await requestGlassesCameraPermission()
        }
        guard granted else {
            cameraStatus = .failed("Camera permission isn't granted in the Meta AI app.")
            return
        }
        do {
            guard let camera = try session.addCamera(config: DATConfiguration.streamConfiguration(for: .current)) else {
                cameraStatus = .failed("The glasses didn't provide a camera.")
                return
            }
            self.camera = camera
            frameSource.attach(camera.stream) { [weak self] event in
                Task { @MainActor in self?.handleCameraEvent(event) }
            }
            cameraStatus = .ready
        } catch {
            let message = describe(error)
            cameraStatus = .failed(message)
            lastError = message
        }
    }

    // MARK: Observation

    private func observe(session: DeviceSession,
                         states: AsyncStream<DeviceSessionState>,
                         errors: AsyncStream<DeviceSessionError>) {
        let sessionID = ObjectIdentifier(session)
        sessionTasks.append(Task { [weak self] in
            for await state in states {
                self?.handleSessionState(state, sessionID: sessionID)
            }
        })
        sessionTasks.append(Task { [weak self] in
            for await error in errors {
                await self?.handleSessionError(error)
            }
        })
    }

    private func handleSessionState(_ state: DeviceSessionState, sessionID: ObjectIdentifier) {
        guard let deviceSession, ObjectIdentifier(deviceSession) == sessionID else { return }
        switch state {
        case .idle, .starting:
            break
        case .started:
            // Also the resume after a pause. Startup sets `.started` itself once Display etc. begin.
            if sessionStatus == .paused { sessionStatus = .started }
            if displayStatus == .paused { displayStatus = .running }
        case .paused:
            // Don't restart: wait for the device (or resume()) to bring it back.
            sessionStatus = .paused
            if displayStatus == .running { displayStatus = .paused }
        case .stopping:
            if !stopRequested { sessionStatus = .stopping }
        case .stopped:
            guard !stopRequested else { return }
            // The device ended the session (glasses folded, another app took over, unregistered…).
            log.info("Glasses ended the session")
            Task { [weak self] in
                await self?.tearDown(stopSession: false)
                self?.sessionStatus = .stopped
            }
        @unknown default:
            break
        }
    }

    private func handleSessionError(_ error: DeviceSessionError) async {
        lastError = DATErrorText.message(for: error)
        if error == .datAppOnTheGlassesUpdateRequired {
            needsGlassesAppUpdate = true
            await openGlassesAppUpdate()
        }
    }

    private func handleDisplayState(_ state: DisplayState) {
        switch state {
        case .started:
            if display != nil { displayStatus = .running }
        case .stopped:
            if display != nil, !stopRequested { displayStatus = .failed("The glasses display stopped.") }
        case .starting, .stopping:
            break
        @unknown default:
            break
        }
    }

    private func handleMotionEvent(_ event: GlassesMotionEvent) {
        switch event {
        case .state(.started): motionStatus = .running
        case .state(.stopped): if motionStatus == .running { motionStatus = .ready }
        case .state: break
        case .error(let error):
            let message = DATErrorText.message(for: error)
            motionStatus = .failed(message)
            lastError = message
        }
    }

    private func handleCameraEvent(_ event: GlassesCameraEvent) {
        switch event {
        case .state(.streaming): cameraStatus = .running
        case .state(.paused): cameraStatus = .paused
        case .state(.stopped): if cameraStatus == .running || cameraStatus == .paused { cameraStatus = .ready }
        case .state: break
        case .error(let error):
            let message = DATErrorText.message(for: error)
            cameraStatus = .failed(message)
            lastError = message
        }
    }

    // MARK: Teardown

    /// Display → Motion → Camera → Session, then listeners and tasks.
    private func tearDown(stopSession: Bool) async {
        // From here on a `.stopped` state is expected, not a device-initiated stop.
        stopRequested = true
        if let display {
            display.stop()
        }
        display = nil
        displayStatus = .off

        motionSource.detach()
        if let session = deviceSession {
            try? session.removeMotion()
        }
        motionStatus = .off

        camera?.stop()
        frameSource.detach()
        camera = nil
        cameraStatus = .off

        if stopSession, let session = deviceSession, session.state != .stopped {
            let stopped = session.stateStream()
            session.stop()
            try? await withTimeout(DATTimeouts.sessionStop, step: "stopping the glasses session") {
                for await state in stopped where state == .stopped { return }
            }
        }

        sessionTasks.forEach { $0.cancel() }
        sessionTasks.removeAll()
        sessionTokens.clear()
        sessionTokens = ListenerTokenBag()
        deviceSession = nil
        deviceSelector = nil
        activeFrameSourceKind = nil
    }

    // MARK: Errors

    private func mapSessionError(_ error: DeviceSessionError) -> DATIntegrationError {
        switch error {
        case .notRegistered: return .notRegistered
        case .noEligibleDevice: return .noGlassesFound
        case .datAppOnTheGlassesUpdateRequired:
            needsGlassesAppUpdate = true
            Task { await openGlassesAppUpdate() }
            return .glassesAppUpdateRequired
        default: return .session(DATErrorText.message(for: error))
        }
    }

    private func describe(_ error: any Error) -> String {
        switch error {
        case let error as DeviceSessionError: DATErrorText.message(for: error)
        case let error as DATIntegrationError: error.description
        case let error as DisplayError: DATErrorText.message(for: error)
        case let error as MotionError: DATErrorText.message(for: error)
        case let error as StreamError: DATErrorText.message(for: error)
        default: error.localizedDescription
        }
    }
}
