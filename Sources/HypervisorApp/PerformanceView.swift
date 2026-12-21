#if os(macOS)
import Charts
import SwiftUI
import HypervisorCore
import HypervisorMonitoring

/// Live monitoring. Every number here is measured on the host; nothing is
/// read from inside the guest (that needs a guest agent, not yet built).
struct PerformanceView: View {
    let bundle: VMBundle
    let session: VMSession?

    struct Point: Identifiable {
        let id = UUID()
        let time: Date
        let value: Double
    }

    @State private var monitor = VirtualizationProcessMonitor()
    @State private var memory: HostMemorySample?
    @State private var process: VirtualizationProcessMonitor.Reading?
    @State private var cpuHistory: [Point] = []
    @State private var footprintHistory: [Point] = []

    private static let interval: Duration = .seconds(2)
    private static let historyLength = 90 // three minutes

    var body: some View {
        let c = bundle.configuration
        Form {
            Section {
                LabeledContent("Allotted vCPUs", value: "\(c.cpuCount)")
                LabeledContent("Allotted memory", value: ByteSize.format(c.memoryBytes))
                LabeledContent("Uptime", value: session?.uptime.map(format) ?? "—")
                LabeledContent("Last start (call → running)",
                               value: session?.lastStartDuration.map { String(format: "%.2f s", $0) } ?? "—")
            } header: {
                Text("Configuration")
            }

            Section {
                LabeledContent("VM service processes", value: process.map { "\($0.sample.processCount)" } ?? "—")
                LabeledContent("Physical footprint", value: process.map { ByteSize.format($0.sample.physicalFootprintBytes) } ?? "—")
                LabeledContent("CPU", value: process?.cpuCores.map { String(format: "%.0f%% of one core", $0 * 100) } ?? "—")
                if cpuHistory.count > 1 {
                    Chart(cpuHistory) { LineMark(x: .value("Time", $0.time), y: .value("CPU %", $0.value)) }
                        .chartYAxisLabel("CPU %")
                        .frame(height: 120)
                }
                if footprintHistory.count > 1 {
                    Chart(footprintHistory) { AreaMark(x: .value("Time", $0.time), y: .value("GiB", $0.value)) }
                        .chartYAxisLabel("Footprint (GiB)")
                        .frame(height: 120)
                }
            } header: {
                Text("Host-measured: Virtualization service")
            } footer: {
                Text("Measured from the \(VirtualizationProcessMonitor.serviceIdentifier) processes. Includes device emulation overhead and covers all running VMs together.")
            }

            Section {
                LabeledContent("Pressure", value: memory?.pressure.rawValue.capitalized ?? "—")
                LabeledContent("Used", value: memory.map { ByteSize.format($0.usedBytes) } ?? "—")
                LabeledContent("Wired", value: memory.map { ByteSize.format($0.wiredBytes) } ?? "—")
                LabeledContent("Compressed", value: memory.map { ByteSize.format($0.compressedBytes) } ?? "—")
                LabeledContent("Swap used", value: memory.map { ByteSize.format($0.swapUsedBytes) } ?? "—")
            } header: {
                Text("Host-measured: memory")
            }

            Section("Not yet measured") {
                Text("Guest-internal CPU, disk and network throughput need a guest agent or VirtIO statistics that Virtualization.framework does not expose. They are not estimated here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task { await sampleLoop() } // cancelled automatically when the view disappears
    }

    private func sampleLoop() async {
        while !Task.isCancelled {
            memory = HostMetrics.sampleMemory()
            if let reading = monitor.read() {
                process = reading
                let now = reading.sample.timestamp
                if let cores = reading.cpuCores { append(&cpuHistory, Point(time: now, value: cores * 100)) }
                append(&footprintHistory, Point(time: now, value: Double(reading.sample.physicalFootprintBytes) / Double(ByteSize.gib)))
            }
            try? await Task.sleep(for: Self.interval)
        }
    }

    private func append(_ series: inout [Point], _ p: Point) {
        series.append(p)
        if series.count > Self.historyLength { series.removeFirst(series.count - Self.historyLength) }
    }

    private func format(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
    }
}

struct AboutHostView: View {
    var body: some View {
        let info = SystemInformation.current()
        Form {
            LabeledContent("Model", value: info.machineModel)
            LabeledContent("CPU", value: info.cpuBrand)
            LabeledContent("Cores", value: "\(info.activeProcessorCount)")
            LabeledContent("Memory", value: ByteSize.format(info.physicalMemoryBytes))
            LabeledContent("Architecture", value: info.architecture + (SystemInformation.isTranslated ? " (Rosetta)" : ""))
            LabeledContent("macOS", value: info.operatingSystem)
            if let root = try? VMRegistry.defaultRootURL() {
                LabeledContent("VM library") {
                    Button(root.path) { NSWorkspace.shared.open(root) }.buttonStyle(.link)
                }
            }
        }
    }
}
#endif
