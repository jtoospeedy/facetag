import CoreGraphics
import FaceTagCore
import FacePipelineKit
import Foundation
import LatencyKit
import Testing

/// Gate 2: the headless pipeline on the owner's private fixtures (two or more consenting people).
///
/// Protocol:
/// 1. Every photo is replayed as a 720×1280 stream frame with an increasing sequence number
///    and run through `FacePipeline.processFrame`. The largest face counts as the subject.
/// 2. Each person's photos whose subject passes the recognition gate are split in filename
///    order. The first `enrollCount` become enrollment captures and at least
///    `minimumHeldOut` are held out.
/// 3. Enrollment embeddings come from close-up frames of the enrollment photos (as if the
///    friend stood about 1 m away, as in the real flow), through the same pipeline.
/// 4. Held-out photos are recognised from their full frames against both templates.
///
/// Skipped where fixtures are missing, and on the iOS Simulator, where Vision's landmark
/// detector is broken. Run on a device or "My Mac (Designed for iPad)".
@Suite("Gate 2: headless pipeline (private fixtures)",
       .serialized,
       .enabled(if: PrivateFixtures.available, "needs Tests/Fixtures/Private"),
       .enabled(if: VisionTestEnvironment.landmarksAreReliable,
                "Vision landmarks are broken on the iOS Simulator; run on a device or My Mac (Designed for iPad)"))
struct Gate2PipelineTests {
    static let minimumHeldOut = 2
    /// Thresholds reported for the gate review. The configured value is always included.
    static let sweepThresholds: [Float] = [0.35, 0.40, 0.45, 0.50, 0.55, 0.60]

    @Test func enrolledFixturesAreRecognisedFromReplayedFrames() async throws {
        let run = try await Gate2Run.shared.result()

        // Everyone in the fixtures enrolled with a usable template (at least two people).
        #expect(run.templates.count >= 2)
        #expect(run.templates.count == PrivateFixtures.people.count)
        for template in run.templates {
            #expect(template.embeddings.count >= EnrollmentConstants.minimumFrames,
                    "\(template.identity.displayName): only \(template.embeddings.count) enrollment embeddings")
            #expect(template.embeddings.count <= EnrollmentConstants.framesToCapture)
        }
        #expect(!run.heldOut.isEmpty)

        // Replay: every frame's subject carries the frame's own sequence number.
        for sample in run.heldOut {
            #expect(sample.face.detection.frameSequence == sample.sequence, "\(sample.photo)")
        }

        // The Gate 2 criterion. Identification: for every held-out photo the enrolled person
        // with the highest score is the right one (rank-1). Acceptance: at the configured
        // threshold and margin a face gets either its own name or "?", never another
        // person's name. A "?" for an enrolled person is the owner's chosen safe failure,
        // counted and reported, not hidden.
        var named = 0, rankOne = 0
        for sample in run.heldOut {
            let embedding = try #require(sample.face.embedding, "\(sample.photo): not embedded")
            let ranked = run.templates.map { template in
                (template.identity.displayName,
                 template.embeddings.compactMap { embedding.cosineSimilarity(with: $0) }.max() ?? -1)
            }.sorted { $0.1 > $1.1 }
            if ranked.first?.0 == sample.photo.person { rankOne += 1 }
            #expect(ranked.first?.0 == sample.photo.person,
                    "\(sample.photo): rank-1 was \(ranked.first?.0 ?? "nobody"), scores \(ranked)")
            switch sample.face.match.identity?.displayName {
            case nil: break
            case sample.photo.person: named += 1
            case let other?: Issue.record("\(sample.photo): named \(other)")
            }
        }
        print(String(format: "GATE2-RESULT|rank1=%d/%d|namedAtConfiguredThreshold=%d/%d|threshold=%.2f|margin=%.2f",
                     rankOne, run.heldOut.count, named, run.heldOut.count,
                     RecognitionConstants.similarityThreshold, RecognitionConstants.minimumMargin))
    }

    @Test func nobodyIsEverConfusedAtAnySweptThreshold() async throws {
        let run = try await Gate2Run.shared.result()
        for threshold in Self.sweepThresholds {
            let matcher = CosineMatcher(threshold: threshold)
            var correct = 0, unknown = 0, wrong = 0
            for sample in run.heldOut {
                let embedding = try #require(sample.face.embedding)
                let result = try matcher.match(embedding, against: run.templates)
                switch result.identity?.displayName {
                case nil: unknown += 1
                case sample.photo.person: correct += 1
                default: wrong += 1
                }
            }
            print(String(format: "GATE2-SWEEP|threshold=%.2f|margin=%.2f|correct=%d|unknown=%d|wrong=%d|n=%d",
                         threshold, RecognitionConstants.minimumMargin, correct, unknown, wrong, run.heldOut.count))
            #expect(wrong == 0, "threshold \(threshold): \(wrong) held-out photos matched the wrong person")
        }
    }

    /// Pose-rejected subjects and any other people in the photos must never get a name.
    @Test func rejectedAndBystanderFacesAreNeverNamed() async throws {
        let run = try await Gate2Run.shared.result()
        print("GATE2-NEGATIVES|rejectedSubjects=\(run.rejected.count)|bystanderFaces=\(run.bystanders.count)")
        for sample in run.rejected {
            #expect(sample.face.match.identity == nil, "\(sample.photo): rejected face was named")
            #expect(sample.face.match.glassesLabel == RecognitionConstants.unknownLabel)
        }
        for bystander in run.bystanders {
            #expect(bystander.face.match.identity == nil,
                    "\(bystander.photo): a second face was labelled \(bystander.face.match.glassesLabel)")
        }
    }

    @Test func reportStageLatency() async throws {
        let run = try await Gate2Run.shared.result()
        for stats in run.latency where stats.totalCount > 0 {
            print(String(format: "GATE2-LATENCY|%@|n=%d|p50=%.2fms|p95=%.2fms|env=%@",
                         stats.stage.displayName, stats.totalCount, stats.p50Ms ?? .nan, stats.p95Ms ?? .nan,
                         VisionTestEnvironment.name))
        }
        #expect(run.latency.contains { $0.stage == .embedding && $0.totalCount > 0 })
    }
}

/// Runs the Gate 2 protocol once and shares the result across the suite's tests.
actor Gate2Run {
    static let shared = Gate2Run()

    struct Sample: Sendable {
        let photo: PrivateFixtures.Photo
        let sequence: UInt64
        let face: ProcessedFace
    }

    struct Result: Sendable {
        let templates: [IdentityTemplate]
        let heldOut: [Sample]
        let rejected: [Sample]
        let bystanders: [Sample]
        let latency: [StageStats]
    }

    private var cached: Result?

    func result() async throws -> Result {
        if let cached { return cached }
        let computed = try await compute()
        cached = computed
        return computed
    }

    private func compute() async throws -> Result {
        let latency = LatencyTracker()
        let pipeline = FacePipeline(detector: VisionFaceDetector(latency: latency),
                                    aligner: FivePointAligner(latency: latency),
                                    embedder: CoreMLFaceEmbedder(latency: latency),
                                    matcher: CosineMatcher(),
                                    latency: latency)
        var sequence: UInt64 = 0
        var templates: [IdentityTemplate] = []
        var heldOutFrames: [(PrivateFixtures.Photo, UInt64, CameraFrame)] = []
        var rejected: [Sample] = []
        var bystanders: [Sample] = []

        for person in PrivateFixtures.people {
            // Pass 1: replay every photo as a stream frame; keep the ones whose subject
            // passes the recognition gate.
            var usable: [(PrivateFixtures.Photo, UInt64, CameraFrame, FaceDetection)] = []
            for photo in PrivateFixtures.photos(of: person) {
                sequence += 1
                let frame = try PrivateFixtures.frame(for: photo, sequence: sequence)
                let faces = try await pipeline.processFrame(frame, templates: [])
                guard let subject = faces.first else { continue }
                for other in faces.dropFirst() {
                    bystanders.append(Sample(photo: photo, sequence: sequence, face: other))
                }
                if subject.embedding != nil {
                    usable.append((photo, sequence, frame, subject.detection))
                } else {
                    rejected.append(Sample(photo: photo, sequence: sequence, face: subject))
                }
            }

            let enrollCount = min(EnrollmentConstants.framesToCapture,
                                  usable.count - Gate2PipelineTests.minimumHeldOut)
            guard enrollCount >= EnrollmentConstants.minimumFrames else {
                throw Gate2Error.notEnoughUsablePhotos(person: person, usable: usable.count)
            }

            // Pass 2: enrollment embeddings from close-up frames, in filename order. A
            // close-up that fails the gate is skipped (the live flow would just wait for a
            // better frame), and that photo is held out for recognition instead.
            var embeddings: [FaceEmbedding] = []
            var enrolledPhotos: Set<String> = []
            var enrollmentGatePasses = 0
            for (photo, _, _, subject) in usable where embeddings.count < enrollCount {
                sequence += 1
                let closeUp = try PrivateFixtures.closeUpFrame(for: photo, around: subject.box, sequence: sequence)
                let faces = try await pipeline.processFrame(closeUp, templates: [])
                guard let face = faces.first, let embedding = face.embedding else {
                    let reasons = faces.first?.assessment?.failures.map(\.rawValue).joined(separator: ",") ?? "no face"
                    print("GATE2-ENROLL-SKIP|\(photo)|\(reasons)")
                    continue
                }
                if let quality = face.assessment?.quality, quality.passes(.enrollment) { enrollmentGatePasses += 1 }
                embeddings.append(embedding)
                enrolledPhotos.insert(photo.description)
                print(String(format: "GATE2-ENROLL|%@|captureQ=%.3f|width=%.0f|sharp=%.1f",
                             photo.description, face.assessment?.quality.captureQuality ?? -1,
                             face.detection.box.width, face.assessment?.quality.sharpness ?? -1))
            }
            guard embeddings.count >= EnrollmentConstants.minimumFrames else {
                throw Gate2Error.notEnoughUsablePhotos(person: person, usable: embeddings.count)
            }
            let held = usable.filter { !enrolledPhotos.contains($0.0.description) }
            print("GATE2-ENROLL-SUMMARY|\(person)|usable=\(usable.count)|enrolled=\(embeddings.count)"
                  + "|passEnrollmentGate=\(enrollmentGatePasses)|heldOut=\(held.count)")
            templates.append(IdentityTemplate(identity: Identity(displayName: person), embeddings: embeddings))
            heldOutFrames += held.map { ($0.0, $0.1, $0.2) }
        }

        // Pass 3: recognise each held-out full frame against both templates.
        var heldOut: [Sample] = []
        for (photo, frameSequence, frame) in heldOutFrames {
            let faces = try await pipeline.processFrame(frame, templates: templates)
            guard let subject = faces.first else { throw Gate2Error.subjectLost(photo: photo.description) }
            heldOut.append(Sample(photo: photo, sequence: frameSequence, face: subject))
            let scores = templates.map { template -> String in
                let best = subject.embedding.flatMap { embedding in
                    template.embeddings.compactMap { embedding.cosineSimilarity(with: $0) }.max()
                } ?? .nan
                return String(format: "%@=%.3f", template.identity.displayName, best)
            }.joined(separator: "|")
            print("GATE2-HELDOUT|\(photo)|label=\(subject.match.glassesLabel)|\(scores)")
        }

        return Result(templates: templates, heldOut: heldOut, rejected: rejected,
                      bystanders: bystanders, latency: latency.snapshot())
    }
}

enum Gate2Error: Error, CustomStringConvertible {
    case notEnoughUsablePhotos(person: String, usable: Int)
    case subjectLost(photo: String)

    var description: String {
        switch self {
        case .notEnoughUsablePhotos(let person, let usable):
            "\(person): only \(usable) usable photos or close-ups; need \(EnrollmentConstants.minimumFrames) to enroll plus \(Gate2PipelineTests.minimumHeldOut) held out"
        case .subjectLost(let photo): "\(photo): no face on the second pass"
        }
    }
}
