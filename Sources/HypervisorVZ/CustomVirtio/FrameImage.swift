#if canImport(CoreGraphics) && canImport(ImageIO)
import CoreGraphics
import Foundation
import HypervisorCore
import ImageIO
import UniformTypeIdentifiers

/// Turns a virtio-gpu frame into a CGImage or PNG.
public enum FrameImage {
    /// - Parameter useAlpha: honour the alpha channel of formats that have one
    ///   (cursor images, treated as premultiplied as KMS does). Scanouts pass
    ///   false: their alpha carries no meaning for the display.
    public static func cgImage(_ frame: VirtioGPU2D.Frame, useAlpha: Bool = false) -> CGImage? {
        // Formats are named by byte order in memory.
        let alphaFirst: CGImageAlphaInfo, alphaLast: CGImageAlphaInfo
        switch frame.format {
        case .b8g8r8a8, .a8r8g8b8, .r8g8b8a8, .a8b8g8r8:
            alphaFirst = useAlpha ? .premultipliedFirst : .noneSkipFirst
            alphaLast = useAlpha ? .premultipliedLast : .noneSkipLast
        default:
            alphaFirst = .noneSkipFirst
            alphaLast = .noneSkipLast
        }
        let info: CGBitmapInfo
        switch frame.format {
        case .b8g8r8a8, .b8g8r8x8:
            info = [.byteOrder32Little, CGBitmapInfo(rawValue: alphaFirst.rawValue)]
        case .a8r8g8b8, .x8r8g8b8:
            info = [.byteOrder32Big, CGBitmapInfo(rawValue: alphaFirst.rawValue)]
        case .r8g8b8a8, .r8g8b8x8:
            info = [.byteOrder32Big, CGBitmapInfo(rawValue: alphaLast.rawValue)]
        case .a8b8g8r8, .x8b8g8r8:
            info = [.byteOrder32Little, CGBitmapInfo(rawValue: alphaLast.rawValue)]
        }
        guard let provider = CGDataProvider(data: Data(frame.bytes) as CFData) else { return nil }
        return CGImage(width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: frame.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false,
                       intent: .defaultIntent)
    }

    /// Writes a PNG. Refuses to replace an existing file.
    public static func writePNG(_ frame: VirtioGPU2D.Frame, to url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw VMError.alreadyExists(path: url.path)
        }
        guard let image = cgImage(frame),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw VMError.backend("Could not encode the frame as PNG.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw VMError.backend("Could not write \(url.path).")
        }
    }
}
#endif
