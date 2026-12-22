import Foundation

/// The host libraries of the experimental 3D GPU: virglrenderer, the Vulkan
/// loader and Mesa's KosmicKrisp driver. HYPERVISOR does not need them to
/// build or run; `HYPERVISOR_GPU=1 scripts/build.sh` puts them in the app
/// (scripts/bundle-gpu.sh), where hvctl next to the app finds them too.
public struct GPUHostFiles: Sendable, Equatable {
    public struct Unavailable: Error, LocalizedError, Sendable, Equatable {
        public let reason: String
        public var errorDescription: String? { reason }
    }

    public var library: URL
    /// The Vulkan driver manifest to use. Nil when the library came from
    /// `HYPERVISOR_VIRGL_LIBRARY`: then the environment names the driver.
    public var driverManifest: URL?

    static let libraryName = "Contents/Frameworks/libvirglrenderer.1.dylib"
    static let manifestName = "Contents/Resources/gpu/kosmickrisp_icd.json"
    static let guestToolsName = "Contents/Resources/gpu/guest"

    /// The virtiofs tag of the read-only folder with the guest setup script.
    public static let guestToolsTag = "hypervisor-gpu"
    /// What to run in the guest, once.
    public static let guestSetupCommand =
        "sudo mount -t virtiofs \(guestToolsTag) /mnt && sudo bash /mnt/gpu-setup.sh install"

    /// App bundles to look in: this process's own, or the app next to hvctl.
    static var defaultBundles: [URL] {
        var urls = [Bundle.main.bundleURL]
        if let folder = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() {
            urls.append(folder.appendingPathComponent("HYPERVISOR.app"))
        }
        return urls
    }

    public static func locate(environment: [String: String] = ProcessInfo.processInfo.environment,
                              bundles: [URL]? = nil) -> Result<GPUHostFiles, Unavailable> {
        if let path = environment["HYPERVISOR_VIRGL_LIBRARY"], !path.isEmpty {
            guard FileManager.default.fileExists(atPath: path) else {
                return .failure(Unavailable(reason: "HYPERVISOR_VIRGL_LIBRARY names a missing file: \(path)"))
            }
            return .success(GPUHostFiles(library: URL(fileURLWithPath: path), driverManifest: nil))
        }
        for bundle in bundles ?? defaultBundles {
            let library = bundle.appendingPathComponent(libraryName)
            let manifest = bundle.appendingPathComponent(manifestName)
            if FileManager.default.fileExists(atPath: library.path),
               FileManager.default.fileExists(atPath: manifest.path) {
                return .success(GPUHostFiles(library: library, driverManifest: manifest))
            }
        }
        return .failure(Unavailable(reason: "This build has no 3D GPU libraries. Build them with scripts/build-kosmickrisp.sh, then the app with HYPERVISOR_GPU=1 scripts/build.sh (Documentation/GPU.md)."))
    }

    /// Why a VM cannot use the GPU on this Mac with this build, or nil.
    public static var unavailableReason: String? {
        guard ExperimentalVirtioDevice.isCompiledIn else {
            return "The 3D GPU needs a build made with the macOS 27 SDK or later."
        }
        guard ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) else {
            return "The 3D GPU needs macOS 27 or later."
        }
        if case let .failure(error) = locate() { return error.reason }
        return nil
    }

    /// The folder to share with the guest, if this build has it.
    static func guestTools(bundles: [URL]? = nil) -> URL? {
        (bundles ?? defaultBundles).map { $0.appendingPathComponent(guestToolsName, isDirectory: true) }
            .first { FileManager.default.fileExists(atPath: $0.appendingPathComponent("gpu-setup.sh").path) }
    }

    /// Settings the Vulkan loader and KosmicKrisp read when they start.
    /// `linear_render_target` and `custom_border` are what KWin on Zink needs
    /// (GPU.md, stage 5). Call before the library is opened.
    func setEnvironment() {
        guard let driverManifest else { return }
        setenv("VK_DRIVER_FILES", driverManifest.path, 1)
        setenv("MESA_KK_EXPERIMENTAL", "custom_border,linear_render_target", 1)
    }
}
