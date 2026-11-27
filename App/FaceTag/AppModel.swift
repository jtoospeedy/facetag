import DATIntegration
import EnrollmentKit
import FacePipelineKit
import FaceTagCore
import LatencyKit
import Observation

/// The app's composition root: one instance of each module, wired together here and
/// nowhere else.
@MainActor
@Observable
final class AppModel {
    let session: DATSessionManager
    /// Pipeline stage timings (owned by the live session).
    var latency: LatencyTracker { live.latency }
    let enrollmentStore: EnrollmentStore
    /// What the live pipeline matches against; refreshed after enroll, delete and wipe.
    let templateCache: TemplateCache
    let ownerAuthenticator: any OwnerAuthenticating
    let live: LiveSession
    var calibration: FOVCalibration

    /// Non-nil if `Wearables.configure()` failed at launch.
    let sdkConfigurationError: String?

    /// The owner tapped "Not now" on the registration screen.
    var registrationDeferred = false

    init(sdkConfigurationError: String?) {
        self.sdkConfigurationError = sdkConfigurationError
        self.session = DATSessionManager()
        self.enrollmentStore = EnrollmentStore()
        self.templateCache = TemplateCache()
        self.ownerAuthenticator = DeviceOwnerAuthenticator()
        self.live = LiveSession(session: session, templates: templateCache)
        self.calibration = .uncalibrated
        refreshTemplates()
    }

    /// Last error from loading the enrolled people, if any.
    private(set) var templateLoadError: String?

    /// Reloads the live templates from the Keychain. Call after any enrollment change.
    func refreshTemplates() {
        do {
            try templateCache.refresh(from: enrollmentStore)
            templateLoadError = nil
        } catch {
            templateLoadError = String(describing: error)
        }
    }

    /// A pipeline for enrollment (separate from the live loop's, so captures never contend
    /// with live detection for the same detector instance).
    @ObservationIgnored private(set) lazy var enrollmentPipeline = FacePipeline(
        detector: VisionFaceDetector(), aligner: FivePointAligner(), embedder: CoreMLFaceEmbedder(),
        matcher: CosineMatcher(), latency: LatencyTracker(category: "Enrollment"))

    var needsRegistration: Bool {
        session.registration != .registered && !registrationDeferred
    }
}
