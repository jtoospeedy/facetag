import DATIntegration
import EnrollmentKit
import FacePipelineKit
import FaceTagCore
import OverlayKit
import SwiftUI

/// Live recognition: source and strategy pickers, phone preview, counters, latency HUD.
struct LiveView: View {
    @Environment(AppModel.self) private var model
    @State private var kind: FrameSourceKind = .defaultForCurrentBuild
    @State private var dimmed = false

    var body: some View {
        @Bindable var live = model.live
        NavigationStack {
            List {
                Section("Glasses") {
                    LabeledContent("Registration", value: model.session.registration.rawValue.capitalized)
                    LabeledContent("Session", value: String(describing: model.session.sessionStatus))
                    LabeledContent("Display", value: String(describing: model.session.displayStatus))
                    LabeledContent("Motion", value: String(describing: model.session.motionStatus))
                    LabeledContent("Camera", value: String(describing: model.session.cameraStatus))
                    LabeledContent("Build link", value: "\(SigningTier.current.rawValue), \(DATCameraLink.current)")
                    if let error = model.session.lastError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
                Section("Live") {
                    Picker("Frames from", selection: $kind) {
                        ForEach(Self.availableKinds, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .disabled(live.state != .idle && !live.state.canRestart)
                    Picker("Overlay", selection: $live.strategy) {
                        Text("Box").tag(OverlayStrategyKind.boxFrame)
                        Text("Icon + label").tag(OverlayStrategyKind.iconLabel)
                        Text("Bitmap").tag(OverlayStrategyKind.bitmap)
                    }
                    .pickerStyle(.segmented)
                    switch live.state {
                    case .idle, .failed:
                        Button("Start") { Task { await live.start(kind: kind) } }
                    case .starting:
                        ProgressView("Starting…")
                    case .running:
                        Button("Stop", role: .destructive) { Task { await live.stop() } }
                    case .stopping:
                        ProgressView("Stopping…")
                    }
                    if live.isOverlaySuspended {
                        Label("Glasses overlay paused for calibration: nothing is drawn on the lens.",
                              systemImage: "pause.circle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                        Button("Resume overlay") { Task { await live.resumeOverlay() } }
                    }
                    if case .failed(let message) = live.state {
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                    Picker("Send pacing", selection: $live.pacing) {
                        Text("Gate 4").tag(SendPacingPolicy.standard)
                        Text("Gate 3 (off)").tag(SendPacingPolicy.gate3)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Box size", value: "\(Int(live.boxScale * 100))% of face")
                    Slider(value: $live.boxScale, in: 0.3...1.0, step: 0.05)
                    Toggle("Corners only", isOn: $live.cornersOnly)
                    Toggle("Phone preview", isOn: $live.previewEnabled)
                    Toggle("Head-motion correction (glasses camera)", isOn: $live.imuCompensation)
                    if live.state == .running, !live.headMotionCalibrated {
                        Text("Off until Calibrate → Step C saves: it needs measured head-motion values.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Dim screen (keep alive)") { dimmed = true }
                        .disabled(live.state != .running)
                }
                if live.previewEnabled, let image = live.previewImage {
                    Section("Preview (memory only)") {
                        PreviewWithBoxes(image: image, tracks: live.previewTracks)
                    }
                }
                Section("Counters") {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let rows = live.diagnostics()
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                            ForEach(rows.indices, id: \.self) { index in
                                GridRow {
                                    Text(rows[index].0)
                                    Text(rows[index].1)
                                }
                            }
                        }
                        .font(.caption.monospacedDigit())
                    }
                }
                Section("Latency, pipeline") {
                    LatencyHUDView(tracker: live.latency)
                }
                Section("Latency, felt (frame → sent)") {
                    LatencyHUDView(tracker: live.feltLatency, stages: [.endToEndBox, .endToEndLabel])
                }
            }
            .navigationTitle("Live")
            .fullScreenCover(isPresented: $dimmed) {
                KeepAliveView(live: live)
            }
        }
    }

    private static var availableKinds: [FrameSourceKind] {
        #if DEBUG
        [.phoneCamera, .glassesCamera, .mockGlasses]
        #else
        [.phoneCamera, .glassesCamera]
        #endif
    }
}

/// The phone preview: the latest frame with each tracked face's box and label.
struct PreviewWithBoxes: View {
    let image: CGImage
    let tracks: [TrackedFace]

    var body: some View {
        let size = CGSize(width: image.width, height: image.height)
        Image(decorative: image, scale: 1)
            .resizable()
            .aspectRatio(size, contentMode: .fit)
            .overlay {
                GeometryReader { proxy in
                    let scale = proxy.size.width / size.width
                    ForEach(tracks) { track in
                        let rect = track.box.rect
                        ZStack(alignment: .topLeading) {
                            Rectangle()
                                .stroke(track.match?.identity == nil ? Color.yellow : Color.green, lineWidth: 2)
                                .frame(width: rect.width * scale, height: rect.height * scale)
                            Text(track.match?.glassesLabel ?? RecognitionConstants.unknownLabel)
                                .font(.caption.bold())
                                .padding(2)
                                .background(.black.opacity(0.6))
                                .foregroundStyle(.white)
                                .offset(y: -18)
                        }
                        .offset(x: rect.minX * scale, y: rect.minY * scale)
                    }
                }
            }
    }
}

private extension LiveSession.State {
    var canRestart: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Debug: SDK state, constants, full latency table.
struct DebugView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            List {
                #if DEBUG
                if model.live.activeKind == .mockGlasses, model.live.state == .running {
                    Section("Mock glasses display") {
                        MockDisplayPreview(live: model.live)
                            .frame(height: 300)
                    }
                }
                #endif
                Section("SDK") {
                    LabeledContent("Configured", value: model.sdkConfigurationError == nil ? "Yes" : "Failed")
                    if let error = model.sdkConfigurationError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                    LabeledContent("Registration", value: model.session.registration.rawValue.capitalized)
                    Button("Show registration screen") { model.registrationDeferred = false }
                    Button("Unregister from Meta AI", role: .destructive) {
                        Task { await model.session.startUnregistration() }
                    }
                    .disabled(model.session.registration != .registered)
                    if let error = model.session.lastError {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
                #if DEBUG
                Section("Display layout probe") {
                    Text("Sends three test boxes: TL (top-left), C (centre), BR (bottom-right). Pauses the live overlay.")
                        .font(.footnote).foregroundStyle(.secondary)
                    ForEach([OverlayStrategyKind.boxFrame, .iconLabel, .bitmap], id: \.self) { kind in
                        Button("Probe: \(kind.rawValue)") { Task { await model.live.runLayoutProbe(kind) } }
                    }
                    .disabled(model.live.state != .running)
                    Button("Resume live overlay") { Task { await model.live.resumeOverlay() } }
                        .disabled(!model.live.isOverlaySuspended)
                }
                #endif
                Section("Recognition threshold (debug)") {
                    @Bindable var live = model.live
                    LabeledContent("Live threshold", value: String(format: "%.2f", live.threshold))
                    Slider(value: $live.threshold,
                           in: AdjustableThresholdMatcher.allowedRange, step: 0.01)
                    Button("Reset to \(String(format: "%.2f", RecognitionConstants.similarityThreshold))") {
                        live.threshold = RecognitionConstants.similarityThreshold
                    }
                    LabeledContent("Margin", value: String(format: "%.2f", RecognitionConstants.minimumMargin))
                    Text("Takes effect immediately. The committed default (RecognitionConstants) is unchanged.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Recent matches (newest first)") {
                    if model.live.recentMatches.isEmpty {
                        Text("No matches yet").foregroundStyle(.secondary)
                    }
                    ForEach(Array(model.live.recentMatches.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospacedDigit())
                    }
                }
                Section("Recognition constants") {
                    LabeledContent("Stream", value: "\(StreamConstants.width)×\(StreamConstants.height) @ \(StreamConstants.frameRate) fps")
                    LabeledContent("Max tracks", value: "\(TrackerConstants.maxTracks)")
                }
                Section("Latency (p50 / p95)") {
                    LatencyHUDView(tracker: model.latency, showsAllStages: true)
                }
            }
            .navigationTitle("Debug")
        }
    }
}

#if DEBUG
/// The mock glasses' in-lens display, rendered on the phone (MockDeviceKit preview).
struct MockDisplayPreview: UIViewRepresentable {
    let live: LiveSession

    func makeUIView(context: Context) -> UIView {
        live.makeMockDisplayPreview() ?? UIView()
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}
#endif
