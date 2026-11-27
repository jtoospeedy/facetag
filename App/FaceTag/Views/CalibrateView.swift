import DATIntegration
import FaceTagCore
import SwiftUI

/// FOV calibration (Gate 4): A camera crop (stream ↔ photo), B display mapping (5-point
/// crosshair), C head motion (gyro axes, px/rad, clock offset). See README → FOV calibration.
struct CalibrateView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppModel.self) private var model
    @State private var calibration: CalibrationSession?

    var body: some View {
        NavigationStack {
            Group {
                if let calibration {
                    CalibrationContent(calibration: calibration, live: model.live)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Calibrate")
        }
        .onAppear {
            if calibration == nil {
                calibration = CalibrationSession(live: model.live, session: model.session)
            }
            calibration?.activate()
        }
        .onDisappear {
            Task { await calibration?.deactivate() }
        }
        .onChange(of: scenePhase) { _, phase in
            // Leaving the app (e.g. to start a recording) must not leave the overlay paused.
            if phase != .active { Task { await calibration?.deactivate() } }
        }
    }
}

private struct CalibrationContent: View {
    let calibration: CalibrationSession
    let live: LiveSession
    @State private var confirmReset = false

    var body: some View {
        let flow = calibration.flow
        List {
            StatusSection(calibration: flow.calibration)
            if live.activeKind == .phoneCamera {
                Section {
                    Text(CalibrationFlow.phoneCameraReason).font(.footnote)
                }
            }
            cameraCropSection(flow)
            displayMappingSection(flow)
            headMotionSection(flow)
            if let message = calibration.lastError ?? flow.lastMessage {
                Section("Last result") {
                    Text(message).font(.footnote)
                }
            }
            Section {
                Button("Reset to uncalibrated", role: .destructive) { confirmReset = true }
                    .disabled(flow.phase != .idle || calibration.busy)
            } footer: {
                Text("Calibration is geometry (named constants plus a saved override), never frames or faces.")
            }
        }
        .confirmationDialog("Reset calibration?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset", role: .destructive) { Task { await calibration.reset() } }
        } message: {
            Text("The overlay goes back to the uncalibrated mapping until you calibrate again.")
        }
        .onChange(of: live.state) { _, state in
            if state != .running { calibration.liveStopped() }
        }
    }

    // MARK: A

    @ViewBuilder
    private func cameraCropSection(_ flow: CalibrationFlow) -> some View {
        Section {
            Text("Look at a detailed, well-lit scene, hold still for about 2 s, and tap Measure. "
                 + "FaceTag takes one photo while streaming and lines it up with the current frame.")
                .font(.footnote)
            AvailabilityNote(calibration.availability(.cameraCrop))
            Button(flow.phase == .measuringCrop ? "Measuring…" : "Measure camera crop") {
                Task { await calibration.measureCameraCrop() }
            }
            .disabled(!calibration.availability(.cameraCrop).isReady || flow.phase != .idle || calibration.busy)
            if let estimate = flow.cropEstimate {
                LabeledContent("Width shown", value: Self.percent(estimate.horizontalCoverage))
                LabeledContent("Height shown", value: Self.percent(estimate.verticalCoverage))
            }
        } header: {
            Text("A · Camera crop (stream ↔ photo)")
        }
    }

    // MARK: B

    @ViewBuilder
    private func displayMappingSection(_ flow: CalibrationFlow) -> some View {
        Section {
            switch flow.phase {
            case .displayMapping, .capturingPoint:
                let index = flow.targetIndex
                if let index {
                    Text("Point \(index + 1) of \(flow.collection.targets.count): look at a face so the crosshair on "
                         + "the glasses sits on the centre of the face, hold still, then tap Capture.")
                        .font(.footnote)
                    Button(calibration.isCapturing ? "Capturing…" : "Capture point \(index + 1)") {
                        Task { await calibration.capturePoint() }
                    }
                    .disabled(calibration.isCapturing)
                } else if flow.collection.isComplete {
                    Text("All points captured.").font(.footnote)
                }
                ForEach(flow.collection.targets.indices, id: \.self) { i in
                    PointRow(index: i, target: flow.collection.targets[i], stream: flow.collection.streamPoints[i],
                             residual: flow.displayFit?.residualsPx[safe: residualIndex(i, flow)],
                             isCurrent: flow.targetIndex == i) {
                        Task { await calibration.redoPoint(i) }
                    } show: {
                        Task { await calibration.showPoint(i) }
                    }
                    .disabled(calibration.isCapturing)
                }
                if let fit = flow.displayFit {
                    LabeledContent("RMS error", value: String(format: "%.1f px", fit.rmsErrorPx))
                    LabeledContent("Worst point", value: String(format: "%.1f px", fit.maxErrorPx))
                    let ok = DisplayMappingAcceptance.isAcceptable(fit)
                    Text(ok ? "Pass" : String(format: "Too loose (need RMS ≤ %.0f px, worst ≤ %.0f px). Redo the worst point.",
                                               DisplayMappingAcceptance.maxRMSPx, DisplayMappingAcceptance.maxPointErrorPx))
                        .font(.footnote)
                        .foregroundStyle(ok ? .green : .orange)
                    Button("Save display mapping") { Task { await calibration.saveDisplayMapping() } }
                        .disabled(!ok)
                    if !ok, fit.rmsErrorPx <= DisplayMappingAcceptance.maxForcedRMSPx {
                        Button("Save anyway (less accurate)") {
                            Task { await calibration.saveDisplayMapping(force: true) }
                        }
                        .foregroundStyle(.orange)
                    }
                } else if let error = flow.displayFitError {
                    Text(error.description).font(.footnote).foregroundStyle(.orange)
                }
                Button("Cancel", role: .cancel) { Task { await calibration.cancelDisplayMapping() } }
                    .disabled(calibration.isCapturing)
            default:
                Text("A crosshair appears on the glasses at 5 positions. At each one, line it up with the centre of a "
                     + "person's face (or a photo of one) and tap Capture. The live overlay pauses until you save or cancel.")
                    .font(.footnote)
                AvailabilityNote(calibration.availability(.displayMapping))
                Button("Start 5-point routine") { Task { await calibration.beginDisplayMapping() } }
                    .disabled(!calibration.availability(.displayMapping).isReady || flow.phase != .idle || calibration.busy)
            }
        } header: {
            Text("B · Display mapping (5 points)")
        }
    }

    /// Residuals are listed in captured-point order.
    private func residualIndex(_ target: Int, _ flow: CalibrationFlow) -> Int {
        flow.collection.streamPoints.prefix(target).compactMap { $0 }.count
    }

    // MARK: C

    @ViewBuilder
    private func headMotionSection(_ flow: CalibrationFlow) -> some View {
        Section {
            Text("Keep one face in view, then slowly turn your head left↔right, then up↕down, for about "
                 + "\(Int(HeadMotionCalibration.duration)) s.")
                .font(.footnote)
            AvailabilityNote(calibration.availability(.headMotion))
            if flow.phase == .headMotionRecording {
                ProgressView(value: calibration.headMotionProgress) { Text("Recording…") }
            } else {
                Button("Record head motion") { Task { await calibration.recordHeadMotion() } }
                    .disabled(!calibration.availability(.headMotion).isReady || flow.phase != .idle || calibration.busy)
            }
            if let result = flow.headMotion {
                let axes = result.axisFit.axes
                LabeledContent("Horizontal", value: "\(Self.axisName(axes.horizontalAxis)) \(axes.horizontalSign < 0 ? "−" : "+")")
                LabeledContent("Vertical", value: "\(Self.axisName(axes.verticalAxis)) \(axes.verticalSign < 0 ? "−" : "+")")
                LabeledContent("Display px / rad", value: String(format: "%.0f, %.0f", result.axisFit.displayPixelsPerRadian.dx,
                                                                 result.axisFit.displayPixelsPerRadian.dy))
                LabeledContent("Fit R²", value: String(format: "%.2f / %.2f", result.axisFit.rSquaredHorizontal,
                                                       result.axisFit.rSquaredVertical))
                LabeledContent("Clock offset", value: result.clockOffset.map {
                    String(format: "%.0f ms (corr %.2f)", $0.offsetMs, $0.correlation)
                } ?? String(format: "not measurable, kept %.0f ms", result.motionClockOffsetMs))
                Button("Save head-motion calibration") { Task { await calibration.saveHeadMotion() } }
            }
        } header: {
            Text("C · Head motion (gyro)")
        }
    }

    static func percent(_ value: Double) -> String { String(format: "%.1f%%", value * 100) }
    static func axisName(_ axis: Int) -> String { ["x", "y", "z"][safe: axis] ?? "?" }
}

private struct StatusSection: View {
    let calibration: FOVCalibration

    var body: some View {
        let m = calibration.measurements
        Section("Current calibration") {
            LabeledContent("Status", value: calibration.isCalibrated ? "Calibrated" : "Uncalibrated")
            LabeledContent("Stream size", value: "\(Int(calibration.referenceStreamSize.width))×\(Int(calibration.referenceStreamSize.height))")
            LabeledContent("Stream → display", value: String(format: "×%.3f/%.3f %+.0f,%+.0f",
                                                             calibration.streamToDisplay.scaleX, calibration.streamToDisplay.scaleY,
                                                             calibration.streamToDisplay.offsetX, calibration.streamToDisplay.offsetY))
            if let rms = m?.displayRMSPx, let max = m?.displayMaxPx {
                LabeledContent("Display fit", value: String(format: "RMS %.1f px, worst %.1f px", rms, max))
            }
            LabeledContent("Measured (B)", value: Self.date(m?.displayMappingMeasuredAt))
            if let coverage = m?.horizontalCoverage {
                LabeledContent("Stream width of photo", value: String(format: "%.1f%%", coverage * 100))
            }
            LabeledContent("Measured (A)", value: Self.date(m?.cameraCropMeasuredAt))
            LabeledContent("Gyro axes", value: String(format: "h %@%@, v %@%@",
                                                      ["x", "y", "z"][safe: calibration.gyroAxes.horizontalAxis] ?? "?",
                                                      calibration.gyroAxes.horizontalSign < 0 ? "−" : "+",
                                                      ["x", "y", "z"][safe: calibration.gyroAxes.verticalAxis] ?? "?",
                                                      calibration.gyroAxes.verticalSign < 0 ? "−" : "+"))
            LabeledContent("Display px / rad", value: String(format: "%.0f, %.0f", calibration.displayPixelsPerRadian.dx,
                                                             calibration.displayPixelsPerRadian.dy))
            LabeledContent("Motion clock offset", value: String(format: "%.0f ms", calibration.motionClockOffsetMs))
            LabeledContent("Measured (C)", value: Self.date(m?.headMotionMeasuredAt))
        }
    }

    static func date(_ date: Date?) -> String {
        date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never"
    }
}

private struct PointRow: View {
    let index: Int
    let target: CGPoint
    let stream: CGPoint?
    let residual: Double?
    let isCurrent: Bool
    let redo: () -> Void
    let show: () -> Void

    var body: some View {
        HStack {
            Image(systemName: stream == nil ? (isCurrent ? "scope" : "circle") : "checkmark.circle.fill")
                .foregroundStyle(stream == nil ? .secondary : Color.green)
            VStack(alignment: .leading) {
                Text("Point \(index + 1) · display (\(Int(target.x)), \(Int(target.y)))")
                if let stream {
                    Text(String(format: "stream (%.0f, %.0f)", stream.x, stream.y)
                         + (residual.map { String(format: " · error %.1f px", $0) } ?? ""))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if stream != nil {
                Button("Redo", action: redo).buttonStyle(.borderless)
            } else if !isCurrent {
                Button("Show", action: show).buttonStyle(.borderless)
            }
        }
    }
}

private struct AvailabilityNote: View {
    let availability: StepAvailability

    init(_ availability: StepAvailability) {
        self.availability = availability
    }

    var body: some View {
        if case .unavailable(let why) = availability {
            Text(why).font(.footnote).foregroundStyle(.orange)
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
