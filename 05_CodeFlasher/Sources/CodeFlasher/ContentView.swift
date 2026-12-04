import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 320)
        } detail: {
            DetailView()
        }
        .frame(minWidth: 960, minHeight: 660)
        .sheet(item: flashBinding) { request in
            FlashSheet(request: request)
                .environment(model)
        }
    }

    private var flashBinding: Binding<FlashRequest?> {
        Binding(get: { model.flashRequest }, set: { model.flashRequest = $0 })
    }
}

// MARK: - Sidebar

private struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List(selection: selection) {
            Section("Bands") {
                if model.boards.isEmpty {
                    Label("No band connected", systemImage: "cable.connector.slash")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.boards) { board in
                    BoardRow(board: board)
                        .tag(board.id)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            ToolFooter()
        }
    }

    private var selection: Binding<String?> {
        Binding(get: { model.selectedID }, set: { if let id = $0 { model.select(id) } })
    }
}

private struct BoardRow: View {
    @Environment(AppModel.self) private var model
    let board: USBBoard

    var body: some View {
        let state = model.bandStates[board.serialKey]
        HStack(spacing: 10) {
            Circle()
                .fill(dotColor(state))
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.displayName(board))
                    .font(.body.weight(.medium))
                Text("\(modeText(state))  ·  \(board.shortSerial)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 3)
    }

    private func modeText(_ state: String?) -> String {
        if board.mode == .bootloader { return "Bootloader" }
        return state?.capitalized ?? "Application"
    }

    private func dotColor(_ state: String?) -> Color {
        if board.mode == .bootloader { return .orange }
        switch state {
        case "ACTIVE": return .red
        case "INJECT": return .yellow
        case "STANDBY": return .green
        default: return .gray
        }
    }
}

private struct ToolFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let tools = model.tools
        VStack(alignment: .leading, spacing: 4) {
            toolLine("PlatformIO", ok: tools.pio != nil)
            toolLine("adafruit-nrfutil", ok: tools.nrfutil != nil && tools.python != nil)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func toolLine(_ name: String, ok: Bool) -> some View {
        Label {
            Text(name)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? .green : .red)
        }
    }
}

// MARK: - Detail

private struct DetailView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ProgressSection()
                if model.selected == nil {
                    NoBandCard()
                } else {
                    BandHeader()
                    SOSBanner()
                }
                FirmwareCard()
                if model.selected != nil {
                    HealthRow()
                    ChecksCard()
                    StoredCard()
                }
                ActivityCard()
            }
            .padding(20)
            .frame(maxWidth: 920, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(model.selected.map { model.displayName($0) } ?? "CodeFlasher")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                QuietActivity()
                Button {
                    Task { await model.readSelected() }
                } label: {
                    Label("Read", systemImage: "arrow.clockwise")
                }
                .help("Read the band's status (⌘R)")
                .disabled(model.busy || model.selected?.mode != .application)
            }
        }
    }
}

/// Short serial operations show here instead of pushing the page around.
private struct QuietActivity: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let progress = model.progress
        if progress.isRunning && progress.steps.count <= 1 {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(progress.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

private struct ProgressSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let progress = model.progress
        if progress.isRunning && progress.steps.count > 1 {
            OperationPanel(progress: progress) { model.cancelOperation() }
                .transition(.opacity)
        } else if let outcome = model.outcome {
            OutcomeCard(outcome: outcome, steps: progress.steps)
                .transition(.opacity)
        }
    }
}

private struct OperationPanel: View {
    let progress: OperationProgress
    let cancel: () -> Void

    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                Text(progress.title)
                    .font(.title3.weight(.semibold))
                Spacer()
                if let started = progress.started {
                    TimelineView(.periodic(from: started, by: 1)) { context in
                        Text(TextFormat.elapsed(context.date.timeIntervalSince(started)))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(Int((progress.fraction * 100).rounded()))%")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .frame(minWidth: 52, alignment: .trailing)
            }
            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .animation(.easeOut(duration: 0.3), value: progress.fraction)
            HStack(alignment: .firstTextBaseline) {
                Text(progress.detail)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
                if progress.cancellable {
                    Button("Cancel", role: .cancel, action: cancel)
                        .keyboardShortcut(".", modifiers: .command)
                        .disabled(progress.cancelRequested)
                }
            }
            if progress.critical {
                Label("Keep the band plugged in. Cancel and Quit are off until it is back.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.callout.weight(.medium))
            }
            Divider()
            StepList(steps: progress.steps)
        }
    }
}

private struct StepList: View {
    let steps: [OperationProgress.Step]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(steps) { step in
                HStack(alignment: .top, spacing: 10) {
                    StepIcon(state: step.state)
                        .frame(width: 18, height: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(step.title)
                            .foregroundStyle(step.state == .pending || step.state == .skipped ? .secondary : .primary)
                        if let detail = step.detail, step.state != .pending {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(step.state == .failed ? .red : .secondary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    if step.state == .running && step.fraction > 0 {
                        Text("\(Int(step.fraction * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct StepIcon: View {
    let state: OperationProgress.StepState

    var body: some View {
        switch state {
        case .pending:
            Image(systemName: "circle").foregroundStyle(.tertiary)
        case .running:
            ProgressView().controlSize(.small)
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .skipped:
            Image(systemName: "minus.circle").foregroundStyle(.secondary)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }
}

private struct OutcomeCard: View {
    @Environment(AppModel.self) private var model
    let outcome: OperationOutcome
    let steps: [OperationProgress.Step]
    @State private var showSteps = false

    var body: some View {
        Card {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: icon)
                    .font(.system(size: 30))
                    .foregroundStyle(color)
                VStack(alignment: .leading, spacing: 6) {
                    Text(outcome.title)
                        .font(.title3.weight(.semibold))
                    Text(outcome.message)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(TextFormat.time(outcome.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    model.outcome = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Dismiss")
            }
            if !outcome.items.isEmpty {
                Divider()
                ValidationList(items: outcome.items)
            }
            HStack {
                if steps.count > 1 {
                    DisclosureGroup("Steps", isExpanded: $showSteps) {
                        StepList(steps: steps).padding(.top, 6)
                    }
                }
                Spacer()
                if let backup = outcome.backup {
                    Button("Show log backup") { model.reveal(backup) }
                }
            }
        }
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: 4)
                .padding(.vertical, 12)
        }
    }

    private var icon: String {
        switch outcome.kind {
        case .success: return "checkmark.seal.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.octagon.fill"
        case .cancelled: return "stop.circle.fill"
        }
    }

    private var color: Color {
        switch outcome.kind {
        case .success: return .green
        case .warning: return .orange
        case .failure: return .red
        case .cancelled: return .secondary
        }
    }
}

private struct ValidationList: View {
    let items: [ValidationItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { item in
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: symbol(item.proof))
                        .foregroundStyle(color(item.proof))
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title).font(.body.weight(.medium))
                        Text(detail(item.proof))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    private func symbol(_ proof: Proof) -> String {
        switch proof {
        case .passed: return "checkmark.circle.fill"
        case .unproven: return "questionmark.circle.fill"
        case .failed: return "xmark.circle.fill"
        }
    }

    private func color(_ proof: Proof) -> Color {
        switch proof {
        case .passed: return .green
        case .unproven: return .orange
        case .failed: return .red
        }
    }

    private func detail(_ proof: Proof) -> String {
        switch proof {
        case .passed(let text), .unproven(let text), .failed(let text): return text
        }
    }
}

// MARK: - Band

private struct NoBandCard: View {
    var body: some View {
        Card {
            HStack(spacing: 14) {
                Image(systemName: "cable.connector")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("No band connected").font(.title3.weight(.semibold))
                    Text("Plug in a band. The application shows up as Feather nRF52840, the bootloader as nice!nano. You can still choose a folder and build.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct BandHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let board = model.selected {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Text(title(board))
                        .font(.largeTitle.weight(.semibold))
                    if let state = model.status?.state ?? (board.mode == .bootloader ? "BOOTLOADER" : nil) {
                        StatePill(state: state)
                    }
                    Spacer()
                    if let updated = model.updatedAt {
                        Text("Read \(updated, style: .relative) ago")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("\(board.productName)  ·  USB \(board.usbSerial ?? "no serial")  ·  \(board.port ?? "no port")")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if board.mode == .bootloader {
                    Text("The bootloader is running, so battery, heart, and stored data cannot be read. You can still flash. If the band leaves the bootloader on its own, it is read again.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.readError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                HStack(spacing: 8) {
                    Button {
                        Task { await model.readSelected() }
                    } label: {
                        Label("Read status", systemImage: "arrow.clockwise")
                    }
                    Button {
                        Task { await model.standbySelected() }
                    } label: {
                        Label("Standby", systemImage: "moon.zzz")
                    }
                    Button {
                        Task { await model.pulseSelected() }
                    } label: {
                        Label("Test buzzer", systemImage: "speaker.wave.2")
                    }
                }
                .disabled(model.busy || board.mode != .application)
            }
        }
    }

    private func title(_ board: USBBoard) -> String {
        if let name = model.status?.name, !name.isEmpty { return name }
        return model.displayName(board)
    }
}

private struct StatePill: View {
    let state: String

    var body: some View {
        Text(state)
            .font(.caption.weight(.bold))
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var color: Color {
        switch state {
        case "ACTIVE": return .red
        case "INJECT": return .yellow
        case "BOOTLOADER": return .orange
        case "STANDBY": return .green
        default: return .blue
        }
    }
}

private struct SOSBanner: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.status?.state == "ACTIVE" {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "sos.circle.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 6) {
                    Text("This band is in SOS").font(.headline)
                    Text("That radio load on a Mac USB port can freeze the machine. A short status read is fine. Standby clears the SOS latch only. The wearer record stays.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Put in standby") { Task { await model.standbySelected() } }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(model.busy)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

// MARK: - Firmware

private struct FirmwareCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card(title: "Firmware", symbol: "cpu") {
            FolderRow()
            if let report = model.report {
                if !report.recognized {
                    Label(report.problems.joined(separator: " "), systemImage: "xmark.octagon.fill")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    EnvironmentRow(environments: report.environments)
                    ComparisonBlock()
                    PackageLine()
                    ForEach(report.notes, id: \.self) { note in
                        Label(note, systemImage: "info.circle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            } else if model.scanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Reading the folder…").foregroundStyle(.secondary)
                }
            } else {
                Text("No firmware folder yet. Choose the band firmware folder, or any file inside it.")
                    .foregroundStyle(.secondary)
            }
            Divider()
            FlashControls()
        }
    }
}

private struct FolderRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Choose firmware folder…") { model.chooseFolder() }
                .disabled(model.busy)
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var title: String {
        guard let path = model.report?.root ?? model.codebasePath else { return "No folder selected" }
        return TextFormat.homeAbbreviated(path)
    }

    private var subtitle: String {
        guard let report = model.report else { return model.scanning ? "Reading…" : "Select the folder with platformio.ini" }
        guard report.recognized else { return "Not band firmware" }
        guard let git = report.git else { return "Band firmware · not a git checkout" }
        return "Band firmware · \(git.sha)\(git.dirty ? "-dirty" : "") · \(TextFormat.date(git.date)) · \(git.subject)"
    }
}

private struct EnvironmentRow: View {
    @Environment(AppModel.self) private var model
    let environments: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Picker("Environment", selection: envBinding) {
                    ForEach(environments, id: \.self) { env in
                        Text(env).tag(env)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 400, alignment: .leading)
                .disabled(model.busy)
                Text(EnvironmentInfo.summary(model.selectedEnv))
                    .font(.callout)
                    .foregroundStyle(SystemCheck.drivesDevelopmentLED(model.selectedEnv) ? .orange : .secondary)
            }
            if SystemCheck.drivesDevelopmentLED(model.selectedEnv) {
                Toggle("I mean to flash the development-LED build. The protoboard rule is that this LED must never light.", isOn: ledBinding)
                    .disabled(model.busy)
            }
        }
    }

    private var envBinding: Binding<String> {
        Binding(get: { model.selectedEnv }, set: { model.chooseEnv($0) })
    }

    private var ledBinding: Binding<Bool> {
        Binding(get: { model.allowLEDBuild }, set: { model.allowLEDBuild = $0 })
    }
}

private struct ComparisonBlock: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(model.relationSentence, systemImage: symbol)
                .font(.body.weight(.medium))
                .foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                if let status = model.status {
                    GridRow {
                        Text("On the band").foregroundStyle(.secondary)
                        Text("\(status.build ?? "no stamp")  ·  \(status.env ?? "env not reported")")
                            .textSelection(.enabled)
                    }
                }
                if let stamp = model.predictedStamp {
                    GridRow {
                        Text("This folder").foregroundStyle(.secondary)
                        Text("\(stamp)  ·  \(model.selectedEnv)")
                            .textSelection(.enabled)
                    }
                }
            }
            .font(.callout)
        }
    }

    private var symbol: String {
        if model.status == nil || model.comparing { return "arrow.left.arrow.right" }
        switch model.relation {
        case .newer, .bandHasNoStamp: return "arrow.up.circle.fill"
        case .same: return "equal.circle.fill"
        case .older: return "arrow.down.circle.fill"
        case .uncommittedChanges, .bandDirty, .diverged: return "exclamationmark.circle.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    private var color: Color {
        if model.status == nil || model.comparing { return .secondary }
        switch model.relation {
        case .newer, .bandHasNoStamp: return .blue
        case .same: return .green
        case .older, .uncommittedChanges, .bandDirty, .diverged: return .orange
        case .unknown: return .secondary
        }
    }
}

private struct PackageLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if let assessment = model.assessment, assessment.env == model.selectedEnv {
                if let package = assessment.package, !assessment.needsBuild {
                    Label {
                        Text(String(format: "Built package verified: %@, ends at %@, CRC16 0x%04X, application only.", package.stamp ?? "unstamped", TextFormat.address(package.exclusiveEnd), package.crc16))
                    } icon: {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    }
                } else if assessment.missing {
                    Label("No build yet for \(assessment.env). Flash builds it first.", systemImage: "hammer")
                        .foregroundStyle(.secondary)
                } else if let problem = assessment.problem {
                    Label {
                        Text("\(problem) Flash rebuilds it first, and refuses if the new build fails the same check.")
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } else {
                    Label("\(assessment.reason) Flash builds first.", systemImage: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.secondary)
                }
            } else if model.assessing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking the build…").foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FlashControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    Task { await model.buildSelected() }
                } label: {
                    Label("Build only", systemImage: "hammer")
                }
                .disabled(model.busy || model.report?.recognized != true || model.tools.pio == nil)
                .help("Build and verify the package without touching a band (⌘B)")
                Spacer()
                if let reason = model.flashBlockedReason, !model.busy {
                    Text(reason)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    model.requestFlash()
                } label: {
                    Label(model.assessment?.needsBuild == true ? "Build and Flash…" : "Flash…", systemImage: "bolt.fill")
                        .padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.busy || model.flashBlockedReason != nil)
                .help("Review, then flash the selected band (⌘↩)")
            }
            Text("Writes the application area only, from 0x26000 up to at most 0xED000, through the bootloader. The wearer record and the endurance log live above that and are never erased. This app never sends SOS or log-erase.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Health

private struct HealthRow: View {
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            BatteryCard()
            HeartCard()
        }
    }
}

private struct BatteryCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card(title: "Battery", symbol: "battery.75percent") {
            if let status = model.status {
                Text(headline(status))
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                VStack(alignment: .leading, spacing: 3) {
                    if let voltage = status.voltageText { fact("Gauge voltage", voltage) }
                    if let vddh = status.vddhMillivolts { fact("VDDH", "\(vddh) mV") }
                    if let vdd = status.vddMillivolts { fact("VDD", "\(vdd) mV") }
                    if let gauge = status.max17048 { fact("Gauge", gauge) }
                    if let failures = status.gaugeFailures, failures > 0 { fact("Gauge failures", "\(failures)") }
                }
                .font(.callout)
            } else {
                Text("Not read yet.").foregroundStyle(.secondary)
            }
        }
    }

    private func headline(_ status: BandStatus) -> String {
        switch status.batterySource {
        case .gauge: return "\(status.batteryPercent ?? 0)%"
        case .estimate: return "\(status.batteryPercent ?? 0)% (estimate)"
        case .unknown: return "Unknown"
        case .unreported: return "Not reported"
        }
    }
}

private struct HeartCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card(title: "Heart", symbol: "heart.fill") {
            if let status = model.status {
                Text(SystemCheck.bpmText(status.bpm))
                    .font(.system(size: 28, weight: .semibold, design: .rounded))
                VStack(alignment: .leading, spacing: 3) {
                    fact("Sensor", status.heartOn == true ? "confirmed" : "off")
                    fact("Mode", status.heartMode ?? "not reported")
                    fact("Contact", status.heartContact ?? "not reported")
                    fact("Last reading", SystemCheck.heartAgeText(status))
                    if let failures = status.heartI2CFailures {
                        fact("Bus", "\(failures) failures, \(status.i2cTimeouts ?? 0) timeouts")
                    }
                }
                .font(.callout)
            } else {
                Text("Not read yet.").foregroundStyle(.secondary)
            }
        }
    }
}

private struct ChecksCard: View {
    @Environment(AppModel.self) private var model
    @State private var showAll = false

    var body: some View {
        Card(title: "System check", symbol: "stethoscope") {
            if model.checks.isEmpty {
                Text("Read the band to check the battery, the heart sensor, the radio, the LED, and the buzzer gate.")
                    .foregroundStyle(.secondary)
            } else {
                let problems = model.checks.filter { $0.severity == .problem || $0.severity == .warning }
                let rest = model.checks.filter { $0.severity == .ok || $0.severity == .note }
                if problems.isEmpty {
                    Label("Nothing is reporting a fault.", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                ForEach(problems) { CheckRow(check: $0) }
                DisclosureGroup("\(rest.count) other checks", isExpanded: $showAll) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(rest) { CheckRow(check: $0) }
                    }
                    .padding(.top, 6)
                }
            }
        }
    }
}

private struct CheckRow: View {
    let check: Check

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(check.title).font(.body.weight(.medium))
                Text(check.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
    }

    private var symbol: String {
        switch check.severity {
        case .ok: return "checkmark.circle.fill"
        case .note: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .problem: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch check.severity {
        case .ok: return .green
        case .note: return .secondary
        case .warning: return .orange
        case .problem: return .red
        }
    }
}

private struct StoredCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Card(title: "Stored on the band", symbol: "lock.shield") {
            if let status = model.status {
                fact("Wearer record", identityText(status))
                if status.reportsLog {
                    fact("Endurance log", "every \(status.battlogPeriodMinutes.map(String.init) ?? "?") min · \(status.battlogMinutes.map(String.init) ?? "?") min since boot")
                } else {
                    fact("Endurance log", "not in this firmware")
                }
                Text("The identity fields are not on the serial port. A flash keeps them, but reading them needs SOS, which this app never starts over USB.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Not read yet.").foregroundStyle(.secondary)
            }
            HStack {
                Button {
                    Task { await model.loadLog() }
                } label: {
                    Label("Read endurance log", systemImage: "list.bullet.rectangle")
                }
                .disabled(model.busy || model.selected?.mode != .application)
                Spacer()
                Button("Show backups") { model.revealSupportFolder() }
                    .buttonStyle(.link)
            }
            if let log = model.log {
                LogSummary(log: log)
            }
        }
    }

    private func identityText(_ status: BandStatus) -> String {
        let version = status.identityVersion.map { " (v\($0))" } ?? ""
        switch status.identity {
        case "present": return "present\(version)"
        case "empty": return "empty\(version)"
        default: return "not reported"
        }
    }
}

private struct LogSummary: View {
    let log: Battlog
    @State private var showText = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(log.samples.count) samples, \(log.markers.count) boot markers\(log.complete ? "" : ", incomplete")")
                .font(.callout.weight(.medium))
            if let first = log.samples.first, let last = log.samples.last, first.line != last.line {
                Text("\(first.line)  →  \(last.line)")
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
            }
            ForEach(log.markers.suffix(4), id: \.line) { marker in
                Text(marker.line)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            if !log.raw.isEmpty {
                DisclosureGroup("Log text", isExpanded: $showText) {
                    ScrollView {
                        Text(log.raw)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 260)
                }
            }
        }
    }
}

private struct ActivityCard: View {
    @Environment(AppModel.self) private var model
    @State private var showAll = false

    var body: some View {
        Card(title: "Activity", symbol: "clock.arrow.circlepath") {
            if model.activity.isEmpty {
                Text("Nothing yet.").foregroundStyle(.secondary)
            } else {
                let lines = showAll ? Array(model.activity.reversed()) : Array(model.activity.suffix(8).reversed())
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(lines) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(TextFormat.time(line.date))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.tertiary)
                            Image(systemName: symbol(line.kind))
                                .font(.caption)
                                .foregroundStyle(color(line.kind))
                            Text(line.text)
                                .font(.callout)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if model.activity.count > 8 {
                    Button(showAll ? "Show fewer" : "Show all \(model.activity.count)") { showAll.toggle() }
                        .buttonStyle(.link)
                }
            }
        }
    }

    private func symbol(_ kind: ActivityLine.Kind) -> String {
        switch kind {
        case .info: return "circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .failure: return "xmark.circle.fill"
        }
    }

    private func color(_ kind: ActivityLine.Kind) -> Color {
        switch kind {
        case .info: return .secondary
        case .success: return .green
        case .warning: return .orange
        case .failure: return .red
        }
    }
}

// MARK: - Flash confirmation

struct FlashSheet: View {
    @Environment(AppModel.self) private var model
    let request: FlashRequest

    var body: some View {
        let board = model.boards.first { $0.serialKey == request.serial }
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Flash \(name(board))?")
                        .font(.title2.weight(.semibold))
                    Text("USB \(request.serial)")
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 8) {
                GridRow {
                    Text("Now on the band").foregroundStyle(.secondary)
                    Text(nowText(board))
                }
                GridRow {
                    Text("Will install").foregroundStyle(.secondary)
                    Text(installText)
                }
                GridRow {
                    Text("Environment").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(request.env)
                        Text(EnvironmentInfo.summary(request.env))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    Text("Compared").foregroundStyle(.secondary)
                    Text(model.relationSentence)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Stored data stays").font(.headline)
                    Text(storedText(board))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            let warnings = warningList(board)
            if !warnings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Text("Steps: \(model.assessment?.needsBuild == false ? "" : "build, ")verify the package, read the band and back up its log, restart into the bootloader, write, then check the band and its stored data. You can cancel until the restart.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                if model.assessing {
                    ProgressView().controlSize(.small)
                    Text("Checking the folder…").foregroundStyle(.secondary)
                } else if let reason = blockReason(board) {
                    Text(reason).foregroundStyle(.red)
                }
                Spacer()
                Button("Cancel", role: .cancel) { model.flashRequest = nil }
                    .keyboardShortcut(.cancelAction)
                Button(model.assessment?.needsBuild == false ? "Flash" : "Build and Flash") {
                    model.confirmFlash(request)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(model.assessing || blockReason(board) != nil)
            }
        }
        .padding(24)
        .frame(width: 600)
    }

    private func name(_ board: USBBoard?) -> String {
        model.bandNames[request.serial] ?? board.map { model.displayName($0) } ?? "this band"
    }

    private func nowText(_ board: USBBoard?) -> String {
        if board?.mode == .bootloader { return "Bootloader (application not running)" }
        guard let status = model.status else { return "Not read" }
        return "\(status.build ?? "no stamp")  ·  \(status.env ?? "env not reported")  ·  \(status.state ?? "")"
    }

    private var installText: String {
        guard let assessment = model.assessment, assessment.env == request.env else { return "Checking…" }
        if let package = assessment.package, !assessment.needsBuild {
            return "\(package.stamp ?? "unstamped"), verified, ends at \(TextFormat.address(package.exclusiveEnd))"
        }
        return "\(model.predictedStamp ?? "a fresh build"), built first (\(assessment.reason.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))))"
    }

    private func storedText(_ board: USBBoard?) -> String {
        var parts: [String] = []
        if let identity = model.status?.identity, board?.mode == .application {
            parts.append("The wearer record (\(identity)) and the endurance log live at 0xED000 and above.")
        } else {
            parts.append("The wearer record and the endurance log live at 0xED000 and above.")
        }
        if let end = model.assessment?.package?.exclusiveEnd, model.assessment?.needsBuild == false {
            parts.append("This write ends at \(TextFormat.address(end)).")
        } else {
            parts.append("The new build is checked to end before 0xED000, or it is not written.")
        }
        if board?.mode == .application && model.status?.reportsLog == true {
            parts.append("The log is backed up first and compared afterwards.")
        }
        return parts.joined(separator: " ")
    }

    private func warningList(_ board: USBBoard?) -> [String] {
        var list: [String] = []
        if board?.mode == .bootloader {
            list.append("The band is in the bootloader, so its wearer record and log cannot be read or backed up first. The write still stops before them. If it comes back in SOS, it is put in standby right away.")
        }
        if let state = model.status?.state, state == "ACTIVE" || state == "INJECT" {
            list.append("The band is in \(state). It is put in standby first, so it cannot come back in SOS on this USB port. That clears the SOS latch only.")
        }
        if model.report?.git?.dirty == true {
            list.append("This folder has uncommitted firmware changes. The band will report \(model.predictedStamp ?? "a -dirty build").")
        }
        if let bandEnv = model.status?.env, bandEnv != request.env {
            list.append("The band runs \(bandEnv) now. This installs \(request.env).")
        }
        if case .older = model.relation {
            list.append("This folder is older than the firmware on the band.")
        }
        if case .diverged = model.relation {
            list.append("This folder and the band's firmware are on different branches.")
        }
        if SystemCheck.drivesDevelopmentLED(request.env) {
            list.append("This build drives the development LED.")
        }
        return list
    }

    private func blockReason(_ board: USBBoard?) -> String? {
        if model.busy { return "Waiting for the current operation…" }
        guard board != nil, model.selected?.serialKey == request.serial else { return "The band is no longer connected." }
        guard model.selectedEnv == request.env else { return "The environment changed." }
        return model.flashBlockedReason
    }
}

// MARK: - Shared pieces

enum EnvironmentInfo {
    static func summary(_ env: String) -> String {
        switch env {
        case "band_nrf52_active_buzzer": return "Protoboard buzzer. The default for these bands."
        case "band_nrf52_active_buzzer_wake20": return "Protoboard buzzer. Standby listens every 20 s instead of every 4 s."
        case "band_nrf52_piezo": return "Passive piezo instead of the buzzer."
        case "band_nrf52_piezo_1250_eval": return "Passive piezo with a 1250 Hz research tone."
        case "band_nrf52": return "Development LED. Not for the protoboard."
        default: return "Custom environment."
        }
    }
}

struct Card<Content: View>: View {
    var title: String?
    var symbol: String?
    @ViewBuilder var content: () -> Content

    init(title: String? = nil, symbol: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Label(title, systemImage: symbol ?? "square")
                    .font(.headline)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }
}

private func fact(_ title: String, _ value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
        Text(title)
            .foregroundStyle(.secondary)
            .frame(width: 112, alignment: .leading)
        Text(value)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}
