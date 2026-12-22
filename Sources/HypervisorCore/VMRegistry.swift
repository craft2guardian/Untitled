import Foundation

/// A VM on disk: a `.hypervm` directory holding `config.json`, disk images,
/// NVRAM and logs. VM data lives under Application Support, never next to the
/// application binary.
public struct VMBundle: Sendable, Identifiable, Equatable {
    public var url: URL
    public var configuration: VMConfiguration
    public var id: UUID { configuration.id }
    public var context: VMBundleContext { VMBundleContext(bundleURL: url) }
}

/// Discovers, creates and persists VM bundles.
///
/// Safety rules:
/// * `create` never overwrites: an existing bundle or disk image is an error.
/// * Configuration writes are atomic (write to temp file, then rename).
/// * `remove` moves bundles to the Trash where the platform has one.
public final class VMRegistry: @unchecked Sendable {
    public static let bundleExtension = "hypervm"
    public let rootURL: URL
    private let fileManager: FileManager

    public init(rootURL: URL, fileManager: FileManager = .default) {
        self.rootURL = rootURL
        self.fileManager = fileManager
    }

    /// `~/Library/Application Support/HYPERVISOR/VMs` on macOS, or the folder
    /// in `HYPERVISOR_LIBRARY`: a separate library, so tests with throwaway
    /// VMs never touch the user's own.
    public static func defaultRootURL(fileManager: FileManager = .default,
                                      environment: [String: String] = ProcessInfo.processInfo.environment) throws -> URL {
        if let path = environment["HYPERVISOR_LIBRARY"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let base = try fileManager.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                       appropriateFor: nil, create: true)
        return base.appendingPathComponent("HYPERVISOR", isDirectory: true)
            .appendingPathComponent("VMs", isDirectory: true)
    }

    public func bundleURL(forName name: String) -> URL {
        rootURL.appendingPathComponent("\(name).\(Self.bundleExtension)", isDirectory: true)
    }

    /// All readable bundles, sorted by name. Unreadable bundles are reported, not hidden.
    public func loadAll() throws -> (bundles: [VMBundle], failures: [(URL, Error)]) {
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let entries = try fileManager.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil)
        var bundles: [VMBundle] = []
        var failures: [(URL, Error)] = []
        for url in entries where url.pathExtension == Self.bundleExtension {
            do { bundles.append(try load(bundleAt: url)) } catch { failures.append((url, error)) }
        }
        bundles.sort { $0.configuration.name.localizedStandardCompare($1.configuration.name) == .orderedAscending }
        return (bundles, failures)
    }

    public func load(bundleAt url: URL) throws -> VMBundle {
        let configURL = url.appendingPathComponent(VMBundleFile.configuration.rawValue)
        guard let data = fileManager.contents(atPath: configURL.path) else {
            throw VMError.notFound(path: configURL.path)
        }
        let config: VMConfiguration
        do {
            config = try Self.decoder.decode(VMConfiguration.self, from: data)
        } catch {
            throw VMError.persistence("Unreadable \(configURL.lastPathComponent): \(error)")
        }
        guard config.schemaVersion <= VMConfiguration.currentSchemaVersion else {
            throw VMError.persistence("\(url.lastPathComponent) was written by a newer version of HYPERVISOR.")
        }
        return VMBundle(url: url, configuration: config)
    }

    /// Create a new bundle and its sparse disk images.
    /// - Throws: `VMError.alreadyExists` if a bundle with this name exists.
    @discardableResult
    public func create(_ configuration: VMConfiguration, limits: HostLimits) throws -> VMBundle {
        let report = VMConfigurationValidator.validate(configuration, limits: limits)
        guard report.isValid else { throw VMError.invalidConfiguration(report.errors) }

        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let url = bundleURL(forName: configuration.name)
        if fileManager.fileExists(atPath: url.path) { throw VMError.alreadyExists(path: url.path) }
        // Non-intermediate create fails if another process won the race.
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
        } catch {
            throw VMError.alreadyExists(path: url.path)
        }

        do {
            for disk in configuration.disks {
                try DiskImageManager.createSparseImage(at: url.appendingPathComponent(disk.fileName),
                                                       capacityBytes: disk.capacityBytes)
            }
            let bundle = VMBundle(url: url, configuration: configuration)
            try save(bundle)
            return bundle
        } catch {
            // Only this call created the directory and its contents; roll back.
            try? fileManager.removeItem(at: url)
            throw error
        }
    }

    /// Persist an updated configuration. The bundle must already exist and the
    /// configuration must keep its identity.
    public func save(_ bundle: VMBundle) throws {
        guard fileManager.fileExists(atPath: bundle.url.path) else { throw VMError.notFound(path: bundle.url.path) }
        let configURL = bundle.url.appendingPathComponent(VMBundleFile.configuration.rawValue)
        if let existing = try? load(bundleAt: bundle.url), existing.configuration.id != bundle.configuration.id {
            throw VMError.alreadyExists(path: bundle.url.path)
        }
        do {
            let data = try Self.encoder.encode(bundle.configuration)
            try data.write(to: configURL, options: .atomic)
        } catch {
            throw VMError.persistence(error.localizedDescription)
        }
    }

    /// Move a bundle to the Trash (macOS) so deletion is recoverable.
    /// Returns the resulting URL in the Trash, if any.
    @discardableResult
    public func moveToTrash(_ bundle: VMBundle) throws -> URL? {
        #if os(macOS)
        var resulting: NSURL?
        try fileManager.trashItem(at: bundle.url, resultingItemURL: &resulting)
        return resulting as URL?
        #else
        throw VMError.capabilityUnavailable("Trash is only available on macOS; remove \(bundle.url.path) manually.")
        #endif
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
