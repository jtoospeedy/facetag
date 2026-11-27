import EnrollmentKit
import FacePipelineKit
import FaceTagCore
import Foundation
import LatencyKit
import Testing

/// Enrollment from photos, through the same code the app uses (`PhotoEnrollmentProcessor` →
/// `EnrollmentFlow`), on the owner's private fixtures. Riley is the person under test; Jordan
/// and Sam are enrolled the same way so she has to beat them.
///
/// Per person, photos run in filename order:
/// - Every photo becomes an aspect-fit 720×1280 frame (nothing cropped away, like a stream frame
///   of the whole scene). Photos whose subject passes the recognition gate there are usable for
///   recognition; the last `heldOutPerPerson` of those are held out.
/// - All other photos go through photo-import enrollment (close-up, `.photoImport` gate), and the
///   flow keeps the best 5.
/// - Held-out frames are recognised against everyone's templates at the configured threshold.
///
/// Skipped without fixtures, without a `Riley` folder, and on the iOS Simulator (Vision bug).
@Suite("Photo-import enrollment (private fixtures)",
       .serialized,
       .enabled(if: PrivateFixtures.people.contains("Riley"), "needs Tests/Fixtures/Private/Riley"),
       .enabled(if: VisionTestEnvironment.landmarksAreReliable,
                "Vision landmarks are broken on the iOS Simulator; run on a device or My Mac (Designed for iPad)"))
struct PhotoImportEnrollmentTests {
    /// Riley's held-out photos (the person under test).
    static let heldOutPerPerson = 2
    /// The others only need to be enrolled so Riley has to beat them; hold out one each so
    /// they keep enough photos to enroll (Sam has only 5 usable).
    static let heldOutPerOtherPerson = 1
    static let subject = "Riley"

    struct HeldOut {
        let photo: PrivateFixtures.Photo
        let face: ProcessedFace
        /// Best cosine against each person's template, highest first.
        let ranking: [(String, Float)]
    }

    @Test func rileyEnrollsFromPhotosAndIsRecognised() async throws {
        let latency = LatencyTracker()
        let pipeline = FacePipeline(detector: VisionFaceDetector(latency: latency),
                                    aligner: FivePointAligner(latency: latency),
                                    embedder: CoreMLFaceEmbedder(latency: latency),
                                    matcher: CosineMatcher(), latency: latency)
        let processor = PhotoEnrollmentProcessor(pipeline: pipeline)

        var templates: [IdentityTemplate] = []
        var heldOutPhotos: [(PrivateFixtures.Photo, CameraFrame)] = []
        var sequence: UInt64 = 0

        for person in PrivateFixtures.people {
            // Which photos are usable for recognition (aspect-fit stream frame passes the gate).
            var usable: [(PrivateFixtures.Photo, CameraFrame)] = []
            for photo in PrivateFixtures.photos(of: person) {
                sequence += 1
                let image = try PhotoFrames.decode(contentsOf: photo.url, maxPixelSize: PhotoFrames.detectionDecodeMaxPixelSize)
                let (frame, _) = try PhotoFrames.aspectFitFrame(from: image, sequence: sequence)
                let faces = try await pipeline.processFrame(frame, templates: [])
                if faces.first?.embedding != nil { usable.append((photo, frame)) }
            }
            let held = Array(usable.suffix(person == Self.subject ? Self.heldOutPerPerson : Self.heldOutPerOtherPerson))
            let heldNames = Set(held.map { $0.0.description })
            heldOutPhotos += held

            // Enroll from every other photo, exactly as the app's photo import does.
            var flow = EnrollmentFlow()
            flow.setTypedName(person)
            try flow.confirmConsent()
            try flow.chooseSource(.photos)
            for photo in PrivateFixtures.photos(of: person) where !heldNames.contains(photo.description) {
                sequence += 1
                let result = await processor.process(contentsOf: photo.url, label: photo.description, sequence: sequence)
                switch result.outcome {
                case .accepted(let embedding, let quality):
                    try flow.add(EnrollmentCandidate(label: result.label, embedding: embedding,
                                                     captureQuality: quality.captureQuality))
                    print(String(format: "PHOTOENROLL|%@|accepted|captureQ=%.3f|width=%.0f|yaw=%.1f|sharp=%.0f",
                                 photo.description, quality.captureQuality, quality.faceWidthPx,
                                 quality.yawDegrees, quality.sharpness))
                case .rejected(let reason):
                    try flow.reject(EnrollmentRejection(label: result.label, reason: reason))
                    print("PHOTOENROLL|\(photo)|rejected|\(reason)")
                }
            }
            try flow.finishCapture()
            print("PHOTOENROLL-SUMMARY|\(person)|photos=\(PrivateFixtures.photos(of: person).count)"
                  + "|usableForRecognition=\(usable.count)|heldOut=\(held.count)"
                  + "|accepted=\(flow.candidates.count)|rejected=\(flow.rejections.count)|kept=\(flow.selected.count)")
            if person == Self.subject {
                #expect(flow.canSave, "\(person): only \(flow.selected.count) usable photos for enrollment")
                #expect(held.count >= Self.heldOutPerPerson, "\(person): only \(held.count) photos usable to hold out")
            }
            guard flow.canSave else { continue }
            let enrolled = try flow.makePerson()
            try EnrollmentStore.validate(enrolled)
            templates.append(enrolled.template)
        }
        #expect(templates.contains { $0.identity.displayName == Self.subject })
        #expect(templates.count == PrivateFixtures.people.count, "everyone must be enrolled so Riley competes with all of them")

        // Recognise every held-out frame against everyone.
        var results: [HeldOut] = []
        for (photo, frame) in heldOutPhotos {
            let faces = try await pipeline.processFrame(frame, templates: templates)
            let face = try #require(faces.first, "\(photo): subject lost")
            let embedding = try #require(face.embedding, "\(photo): not embedded")
            let ranking = templates.map { template in
                (template.identity.displayName,
                 template.embeddings.compactMap { embedding.cosineSimilarity(with: $0) }.max() ?? -1)
            }.sorted { $0.1 > $1.1 }
            results.append(HeldOut(photo: photo, face: face, ranking: ranking))
            let scores = ranking.map { String(format: "%@=%.3f", $0.0, $0.1) }.joined(separator: "|")
            print("PHOTOENROLL-HELDOUT|\(photo)|label=\(face.match.glassesLabel)|\(scores)")
        }

        // Riley: rank-1 for every held-out photo, and never someone else's name at 0.6.
        let riley = results.filter { $0.photo.person == Self.subject }
        #expect(riley.count >= Self.heldOutPerPerson)
        for sample in riley {
            #expect(sample.ranking.first?.0 == Self.subject, "\(sample.photo): rank-1 was \(sample.ranking.first?.0 ?? "nobody")")
        }
        // Nobody (Riley, Jordan or Sam) gets another person's name.
        var named = 0, unknown = 0, wrong = 0
        for sample in results {
            switch sample.face.match.identity?.displayName {
            case nil: unknown += 1
            case sample.photo.person: named += 1
            case let other?:
                wrong += 1
                Issue.record("\(sample.photo): named \(other)")
            }
        }
        let rileyNamed = riley.filter { $0.face.match.identity?.displayName == Self.subject }.count
        let crossToRiley = results.filter { $0.photo.person != Self.subject }
            .compactMap { sample in sample.ranking.first { $0.0 == Self.subject }?.1 }.max() ?? .nan
        let rileyCross = riley.flatMap { sample in sample.ranking.filter { $0.0 != Self.subject }.map(\.1) }.max() ?? .nan
        print(String(format: "RILEY-RESULT|heldOut=%d|rank1=%d|namedAt%.2f=%d|wrong=%d|maxOtherScoreOnRiley=%.3f|maxRileyScoreOnOthers=%.3f",
                     riley.count, riley.filter { $0.ranking.first?.0 == Self.subject }.count,
                     RecognitionConstants.similarityThreshold, rileyNamed,
                     riley.filter { ($0.face.match.identity?.displayName).map { $0 != Self.subject } ?? false }.count,
                     rileyCross, crossToRiley))
        print("PHOTOENROLL-ALL|heldOut=\(results.count)|named=\(named)|unknown=\(unknown)|wrong=\(wrong)")
        #expect(wrong == 0)
    }
}
