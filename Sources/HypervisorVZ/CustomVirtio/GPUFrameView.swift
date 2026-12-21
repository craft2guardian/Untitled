#if canImport(Virtualization) && compiler(>=6.4)
import AppKit
import QuartzCore
import HypervisorCore

/// Shows what our virtio-gpu scans out, plus the guest's cursor, on top of a
/// `VZVirtualMachineView`. It never takes events (`hitTest` returns nil), so
/// keyboard and pointer input still reach the framework's view underneath,
/// which feeds the VM's USB keyboard and pointer.
///
/// Guest flushes arrive on the device queue. They are coalesced: at most one
/// update is queued to the main thread at a time, so a fast guest cannot
/// flood the UI.
@available(macOS 27, *)
final class GPUFrameView: NSView {
    private weak var probe: VirtioGPUProbe?
    private let pending = PendingFlag()
    private let cursorLayer = CALayer()
    private var frameSize = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        // Layer-hosting (layer set before wantsLayer): AppKit leaves the
        // layer's contents to us.
        let layer = CALayer()
        self.layer = layer
        wantsLayer = true
        layer.backgroundColor = NSColor.black.cgColor
        layer.contentsGravity = .resizeAspect
        layer.magnificationFilter = .linear
        cursorLayer.anchorPoint = .zero
        cursorLayer.magnificationFilter = .nearest
        layer.addSublayer(cursorLayer)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func attach(_ probe: VirtioGPUProbe?) {
        self.probe?.setChangeHandler(nil)
        self.probe = probe
        let pending = self.pending
        probe?.setChangeHandler { [weak self] in
            // Device queue.
            guard pending.setIfClear() else { return }
            DispatchQueue.main.async {
                pending.clear()
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        refresh()
    }

    override func layout() {
        super.layout()
        refresh()
    }

    private func refresh() {
        guard let probe else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        let snapshot = probe.snapshotWithCursor()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let frame = snapshot.frame, let image = FrameImage.cgImage(frame) {
            layer?.contents = image
            frameSize = CGSize(width: frame.width, height: frame.height)
        }
        placeCursor(snapshot.cursor, state: snapshot.state)
        CATransaction.commit()
        let micros = Int((DispatchTime.now().uptimeNanoseconds - start) / 1000)
        probe.record("display refreshes")
        probe.record("display refresh µs total", micros)
    }

    /// Positions the cursor in the same aspect-fit geometry as the frame.
    private func placeCursor(_ cursor: VirtioGPU2D.Frame?, state: VirtioGPU2D.CursorState) {
        guard let cursor, frameSize.width > 0, frameSize.height > 0,
              let image = FrameImage.cgImage(cursor, useAlpha: true) else {
            cursorLayer.isHidden = true
            return
        }
        let scale = min(bounds.width / frameSize.width, bounds.height / frameSize.height)
        let origin = CGPoint(x: (bounds.width - frameSize.width * scale) / 2,
                             y: (bounds.height - frameSize.height * scale) / 2)
        let size = CGSize(width: CGFloat(cursor.width) * scale, height: CGFloat(cursor.height) * scale)
        // Guest coordinates start top-left; the layer's start bottom-left.
        let x = origin.x + (CGFloat(state.x) - CGFloat(state.hotX)) * scale
        let yTop = (CGFloat(state.y) - CGFloat(state.hotY)) * scale
        let y = origin.y + frameSize.height * scale - yTop - size.height
        cursorLayer.contents = image
        cursorLayer.frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
        cursorLayer.isHidden = false
    }
}

/// A flag set from the device queue and cleared on the main thread.
final class PendingFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    /// Sets the flag; returns false if it was already set.
    func setIfClear() -> Bool {
        lock.withLock {
            if isSet { return false }
            isSet = true
            return true
        }
    }

    func clear() { lock.withLock { isSet = false } }
}
#endif
