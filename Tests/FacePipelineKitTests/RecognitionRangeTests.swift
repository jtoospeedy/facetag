import CoreGraphics
import FacePipelineKit
import FaceTagCore
import Foundation
import Testing

/// Gate 4: recognition range at the glasses camera's Bluetooth Classic resolutions.
///
/// At the Gate 3 hardware session the stream ran at 504×896, then 360×640, and only 15 of
/// 473 detected faces reached embedding. This sweep measures, per resolution and per
/// candidate recognition gate (minimum face width × capture-quality floor × sharpness floor):
///
/// - how many held-out photos pass the gate;
/// - how many of those rank their own person first;
/// - how many get their own name at 0.6 + 0.08 margin;
/// - how many get **someone else's** name (must be 0).
///
/// Templates come from close-up frames of each person's first usable photos, as in Gate 2.
/// Held-out photos are every other photo, resized to the stream resolution. Runs on a device
/// or "My Mac (Designed for iPad)"; skipped on the Simulator (broken Vision landmarks).
@Suite("Recognition range (private fixtures)",
       .serialized,
       .enabled(if: PrivateFixtures.available, "needs Tests/Fixtures/Private"),
       .enabled(if: VisionTestEnvironment.landmarksAreReliable,
                "Vision landmarks are broken on the iOS Simulator; run on a device or My Mac (Designed for iPad)"))
struct RecognitionRangeTests {
    static let resolutions = [CGSize(width: 360, height: 640), CGSize(width: 504, height: 896), CGSize(width: 720, height: 1280)]
    static let widths: [Double] = [48, 40, 32, 24]
    static let captureFloors: [Float] = [0.3, 0.2]
    static let sharpnessFloors: [Double] = [75, 40, 20]

    struct Tally: CustomStringConvertible {
        var n = 0, detected = 0, pass = 0, rankOne = 0, named = 0, wrong = 0
        var description: String {
            "n=\(n)|detected=\(detected)|pass=\(pass)|rank1=\(rankOne)|named=\(named)|wrong=\(wrong)"
        }
    }

    static func gate(width: Double, capture: Float, sharpness: Double) -> QualityGate {
        QualityGate(minCaptureQuality: capture, minFaceWidthPx: width,
                    maxAbsYawDegrees: QualityGate.recognition.maxAbsYawDegrees,
                    maxAbsRollDegrees: QualityGate.recognition.maxAbsRollDegrees,
                    minSharpness: sharpness)
    }

    static func tally(_ samples: [RangeRun.Sample], gate: QualityGate, templates: [IdentityTemplate]) throws -> Tally {
        var t = Tally()
        let matcher = CosineMatcher()
        for sample in samples {
            t.n += 1
            guard sample.detected else { continue }
            t.detected += 1
            guard let quality = sample.quality, let embedding = sample.embedding,
                  FaceQualityScorer.assess(quality, against: gate).passes else { continue }
            t.pass += 1
            let ranked = templates.map { template in
                (template.identity.displayName,
                 template.embeddings.compactMap { embedding.cosineSimilarity(with: $0) }.max() ?? -1)
            }.max { $0.1 < $1.1 }
            if ranked?.0 == sample.person { t.rankOne += 1 }
            switch try matcher.match(embedding, against: templates).identity?.displayName {
            case nil: break
            case sample.person: t.named += 1
            default: t.wrong += 1
            }
        }
        return t
    }

    @Test func sweepAtStreamResolutions() async throws {
        let run = try await RangeRun.shared.result()
        print("RANGE-TEMPLATES|" + run.templates.map { "\($0.identity.displayName)=\($0.embeddings.count)" }.joined(separator: "|")
              + "|heldOut=\(run.samples[RangeRun.key(for: Self.resolutions[0])]?.count ?? 0)")
        var safeConfigs: [(width: Double, capture: Float, sharpness: Double, passLow: Int, passMid: Int)] = []
        for width in Self.widths {
            for capture in Self.captureFloors {
                for sharpness in Self.sharpnessFloors {
                    let gate = Self.gate(width: width, capture: capture, sharpness: sharpness)
                    var wrongAnywhere = 0
                    var passes: [Int] = []
                    for res in Self.resolutions {
                        let t = try Self.tally(run.samples[RangeRun.key(for: res)] ?? [], gate: gate, templates: run.templates)
                        wrongAnywhere += t.wrong
                        passes.append(t.pass)
                        print(String(format: "RANGE|res=%.0fx%.0f|minWidth=%.0f|captureQ=%.2f|sharp=%.0f|", res.width, res.height,
                                     width, capture, sharpness) + t.description)
                    }
                    if wrongAnywhere == 0 { safeConfigs.append((width, capture, sharpness, passes[0], passes[1])) }
                }
            }
        }
        // The most permissive config with no wrong name at any resolution: most passes at
        // 360×640, then 504×896, then the stricter values (larger width, quality, sharpness).
        let best = safeConfigs.max {
            ($0.passLow, $0.passMid, $0.width, Double($0.capture), $0.sharpness)
                < ($1.passLow, $1.passMid, $1.width, Double($1.capture), $1.sharpness)
        }
        if let best {
            print(String(format: "RANGE-CHOICE|minWidth=%.0f|captureQ=%.2f|sharp=%.0f|pass360=%d|pass504=%d",
                         best.width, best.capture, best.sharpness, best.passLow, best.passMid))
        }
        #expect(!safeConfigs.isEmpty)
    }

    /// The shipped recognition gate never names the wrong person at any stream resolution,
    /// and admits at least as many held-out faces as the Gate 3 gate (48 px, 0.3, 75).
    @Test func shippedGateIsSafeAndNoWorseThanGate3() async throws {
        let run = try await RangeRun.shared.result()
        let gate3 = Self.gate(width: 48, capture: 0.3, sharpness: 75)
        for res in Self.resolutions {
            let samples = run.samples[RangeRun.key(for: res)] ?? []
            let shipped = try Self.tally(samples, gate: .recognition, templates: run.templates)
            let old = try Self.tally(samples, gate: gate3, templates: run.templates)
            print(String(format: "RANGE-SHIPPED|res=%.0fx%.0f|", res.width, res.height) + "shipped(\(shipped))|gate3(\(old))")
            #expect(shipped.wrong == 0, "\(res): \(shipped.wrong) wrong names with the shipped gate")
            #expect(shipped.pass >= old.pass)
        }
    }
}

/// Builds templates and measures every held-out photo once per resolution.
actor RangeRun {
    static let shared = RangeRun()

    struct Sample: Sendable {
        let person: String
        let detected: Bool
        /// Quality of the largest face's aligned crop (nil without landmarks).
        let quality: FaceQuality?
        let embedding: FaceEmbedding?
    }

    struct Result: Sendable {
        let templates: [IdentityTemplate]
        /// Photos not used for enrollment (sorted by person, then file name).
        let heldOut: [PrivateFixtures.Photo]
        /// Keyed by `RangeRun.key(for:)`.
        let samples: [String: [Sample]]
    }

    private var cached: Result?

    nonisolated static func key(for size: CGSize) -> String { "\(Int(size.width))x\(Int(size.height))" }

    func result() async throws -> Result {
        if let cached { return cached }
        let computed = try await compute()
        cached = computed
        return computed
    }

    private func compute() async throws -> Result {
        let pipeline = FacePipeline(detector: VisionFaceDetector(), aligner: FivePointAligner(),
                                    embedder: CoreMLFaceEmbedder(), matcher: CosineMatcher(),
                                    latency: .init())
        // Lower landmark cutoff than production, so the sweep can try gates below 48 px.
        let smallFaceDetector = VisionFaceDetector(minLandmarkFaceWidthPx: 20)
        let aligner = FivePointAligner()
        let embedder = CoreMLFaceEmbedder()

        // Per person: photos whose largest face passes the recognition gate at 720×1280 are
        // usable. Enroll up to 5 of them from close-ups, keeping at least 2 usable photos held
        // out (as Gate 2 does); every other photo is held out.
        var templates: [IdentityTemplate] = []
        var heldOut: [PrivateFixtures.Photo] = []
        for person in PrivateFixtures.people {
            var usable: [(PrivateFixtures.Photo, FaceBox)] = []
            for photo in PrivateFixtures.photos(of: person) {
                let full = try PrivateFixtures.frame(for: photo)
                if let subject = try await pipeline.processFrame(full, templates: []).first, subject.embedding != nil {
                    usable.append((photo, subject.detection.box))
                } else {
                    heldOut.append(photo)
                }
            }
            let enrollCount = min(EnrollmentConstants.framesToCapture, usable.count - 2)
            var embeddings: [FaceEmbedding] = []
            for (photo, box) in usable {
                if embeddings.count < enrollCount,
                   let embedding = try await pipeline.processFrame(
                       try PrivateFixtures.closeUpFrame(for: photo, around: box), templates: []).first?.embedding {
                    embeddings.append(embedding)
                } else {
                    heldOut.append(photo)
                }
            }
            if embeddings.count >= EnrollmentConstants.minimumFrames {
                templates.append(IdentityTemplate(identity: Identity(displayName: person), embeddings: embeddings))
            }
        }

        var samples: [String: [Sample]] = [:]
        for res in RecognitionRangeTests.resolutions {
            var list: [Sample] = []
            for photo in heldOut {
                let image = try PrivateFixtures.loadImage(at: photo.url)
                let frame = try StreamResolution.frame(from: image, size: res)
                guard let face = try await smallFaceDetector.detect(in: frame).max(by: { $0.box.area < $1.box.area }) else {
                    list.append(Sample(person: photo.person, detected: false, quality: nil, embedding: nil))
                    continue
                }
                guard face.landmarks != nil, let aligned = try? aligner.align(face, in: frame) else {
                    list.append(Sample(person: photo.person, detected: true, quality: nil, embedding: nil))
                    continue
                }
                let embedding = try await embedder.embed(aligned)
                list.append(Sample(person: photo.person, detected: true, quality: aligned.detection.quality, embedding: embedding))
            }
            samples[Self.key(for: res)] = list
        }
        heldOut.sort { ($0.person, $0.fileName) < ($1.person, $1.fileName) }
        return Result(templates: templates, heldOut: heldOut, samples: samples)
    }
}

/// Frames at a chosen stream resolution (the glasses' Bluetooth Classic link delivers
/// 504×896 and drops to 360×640).
enum StreamResolution {
    /// Aspect-fills and centre-crops `image` into a `size` BGRA frame.
    static func frame(from image: CGImage, size: CGSize, sequence: UInt64 = 0) throws -> CameraFrame {
        let buffer = try SyntheticImages.makeBGRABuffer(width: Int(size.width), height: Int(size.height))
        try SyntheticImages.draw(into: buffer) { context in
            let scale = max(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        }
        return CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: sequence)
    }
}
