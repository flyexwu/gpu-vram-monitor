import Cocoa
import Darwin
import IOKit

// MARK: - 系统开机时间与硬件统计模型

/// 通过内核 sysctl (KERN_BOOTTIME) 获取真实开机时间，避免休眠唤醒导致 systemUptime 漂移
func kernelBootDate() -> Date {
    var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
    var tv = timeval()
    var size = MemoryLayout<timeval>.stride
    if sysctl(&mib, u_int(mib.count), &tv, &size, nil, 0) == 0, tv.tv_sec > 0 {
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000.0)
    }
    return Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)
}

/// GPU 显存与负载统计
struct GPUStats {
    let modelName: String
    let orphan: UInt64
    let free: UInt64
    let inUse: UInt64
    let total: UInt64
    let utilization: Int

    var orphanGB: Double { Double(orphan) / 1_073_741_824.0 }
    var freeGB: Double { Double(free) / 1_073_741_824.0 }
    var inUseGB: Double { Double(inUse) / 1_073_741_824.0 }
    var totalGB: Double { Double(total) / 1_073_741_824.0 }
}

/// 通过 IOKit IOAccelerator 读取显存与显卡型号信息
enum GPUReader {
    static func read() -> GPUStats? {
        let matching = IOServiceMatching("IOAccelerator")
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var best: GPUStats?
        var service = IOIteratorNext(iterator)
        while service != 0 {
            if let stats = read(service: service) {
                if best == nil || (stats.total > best!.total) || (stats.orphan + stats.free > best!.orphan + best!.free) {
                    best = stats
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
        return best
    }

    private static func read(service: io_object_t) -> GPUStats? {
        guard let cf = IORegistryEntryCreateCFProperty(
            service,
            "PerformanceStatistics" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }

        guard let dict = cf as? [String: Any] else { return nil }
        func number(_ key: String) -> UInt64 {
            (dict[key] as? NSNumber)?.uint64Value ?? 0
        }

        let orphan = number("orphanedReusableVidMemoryBytes")
        let free = number("vramFreeBytes")
        let inUse = number("inUseVidMemoryBytes")
        let utilization = Int(number("Device Utilization %"))

        let (pciModel, pciTotalBytes) = readParentPCIInfo(service: service)
        let ioClassModel = IORegistryEntryCreateCFProperty(service, "IOClass" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        let modelName = pciModel ?? ioClassModel ?? "AMD GPU"

        let sumBytes = inUse &+ free &+ orphan
        let perfTotal = number("vramTotalBytes")
        let reportedTotal = max(perfTotal, pciTotalBytes)
        let total = max(reportedTotal, sumBytes)

        return GPUStats(
            modelName: modelName,
            orphan: orphan,
            free: free,
            inUse: inUse,
            total: total,
            utilization: utilization
        )
    }

    /// 向上遍历父级 IOPCIDevice 获取显卡型号与总显存大小
    private static func readParentPCIInfo(service: io_object_t) -> (model: String?, totalBytes: UInt64) {
        var current = service
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }

        for _ in 0..<4 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else {
                break
            }
            IOObjectRelease(current)
            current = parent

            var foundModel: String?
            if let modelCF = IORegistryEntryCreateCFProperty(current, "model" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() {
                if let str = modelCF as? String {
                    foundModel = str.trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let data = modelCF as? Data {
                    let cleaned = data.prefix { $0 != 0 }
                    let str = String(decoding: cleaned, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !str.isEmpty {
                        foundModel = str
                    }
                }
            }

            var totalBytes: UInt64 = 0
            if let mbCF = IORegistryEntryCreateCFProperty(current, "VRAM,totalMB" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() {
                if let num = mbCF as? NSNumber {
                    totalBytes = num.uint64Value &* 1_048_576
                } else if let data = mbCF as? Data, data.count >= 4 {
                    let mb = data.withUnsafeBytes { $0.load(as: UInt32.self) }
                    totalBytes = UInt64(mb) &* 1_048_576
                }
            }

            if foundModel != nil || totalBytes > 0 {
                return (foundModel, totalBytes)
            }
        }
        return (nil, 0)
    }
}

// MARK: - 内核 AMD ERROR 日志监控（线程安全）

final class LogMonitor {
    /// 兼容 Polaris (X4000)、Vega (X5000)、Navi (X6000) 等全系 AMD 驱动错误日志
    private let predicate = #"process == "kernel" AND eventMessage CONTAINS "AMD ERROR" AND eventMessage CONTAINS "AMDRadeonX""#
    private let bootDate: Date
    private let queue = DispatchQueue(label: "com.flyex.gpuvrammonitor.log")

    private let lineFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private var baseCount = 0
    private var streamCount = 0
    private var recentDates: [Date] = []
    private var lastError: Date?
    private var initialProcess: Process?
    private var streamProcess: Process?
    private var stopped = false

    var onChange: (() -> Void)?

    init(bootDate: Date = kernelBootDate()) {
        self.bootDate = bootDate
    }

    func snapshot() -> (total: Int, recent: Int, lastDate: Date?) {
        return queue.sync {
            purgeRecentLocked()
            return (baseCount + streamCount, recentDates.count, lastError)
        }
    }

    func start() {
        queue.async { [weak self] in
            self?.countInitialLocked()
        }
    }

    /// 同步扫描开机以来的历史日志（供 --once 诊断模式使用）
    func runInitialSync() {
        queue.sync {
            self.countInitialLocked(startStreamAfter: false)
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            initialProcess?.terminate()
            streamProcess?.terminate()
            initialProcess = nil
            streamProcess = nil
        }
    }

    private func countInitialLocked(startStreamAfter: Bool = true) {
        guard !stopped else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = [
            "show", "--start", lineFormatter.string(from: bootDate),
            "--predicate", predicate,
            "--style", "compact"
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        var count = 0
        var initRecent: [Date] = []
        var initLast: Date?
        let cutoff = Date().addingTimeInterval(-60)

        do {
            try process.run()
            initialProcess = process
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            initialProcess = nil

            let text = String(decoding: data, as: UTF8.self)
            for rawLine in text.split(separator: "\n") {
                if let errDate = parseCurrentAMDErrorDate(String(rawLine)) {
                    count += 1
                    if initLast == nil || errDate > initLast! {
                        initLast = errDate
                    }
                    if errDate >= cutoff {
                        initRecent.append(errDate)
                    }
                }
            }
        } catch {
            initialProcess = nil
        }

        guard !stopped else { return }
        baseCount = count
        recentDates.append(contentsOf: initRecent)
        if let initLast = initLast, (lastError == nil || initLast > lastError!) {
            lastError = initLast
        }
        purgeRecentLocked()

        DispatchQueue.main.async { [weak self] in
            self?.onChange?()
        }

        if startStreamAfter {
            startStreamLocked()
        }
    }

    private func startStreamLocked() {
        guard !stopped else { return }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = [
            "stream", "--style", "compact",
            "--predicate", predicate
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return }
            self?.queue.async {
                guard let self = self, !self.stopped else { return }
                buffer.append(data)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<newline]
                    buffer.removeSubrange(...newline)
                    let line = String(decoding: lineData, as: UTF8.self)
                    if let errDate = self.parseCurrentAMDErrorDate(line) {
                        self.noteErrorLocked(at: errDate)
                    }
                }
            }
        }

        process.terminationHandler = { [weak self] _ in
            pipe.fileHandleForReading.readabilityHandler = nil
            self?.queue.asyncAfter(deadline: .now() + 2) {
                guard let self = self, !self.stopped else { return }
                self.startStreamLocked()
            }
        }

        do {
            try process.run()
            streamProcess = process
        } catch {
            queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self = self, !self.stopped else { return }
                self.startStreamLocked()
            }
        }
    }

    /// 校验并解析日志时间戳，确保只统计本次开机之后的 AMD 驱动错误
    private func parseCurrentAMDErrorDate(_ line: String) -> Date? {
        guard line.contains("AMD ERROR"), line.contains("AMDRadeonX") else {
            return nil
        }
        guard line.count >= 19 else { return nil }
        let prefix = String(line.prefix(19))
        guard let date = lineFormatter.date(from: prefix) else { return nil }
        guard date >= bootDate.addingTimeInterval(-2) else { return nil }
        return date
    }

    private func noteErrorLocked(at date: Date) {
        streamCount += 1
        let now = max(date, Date())
        recentDates.append(now)
        if lastError == nil || date > lastError! {
            lastError = date
        }
        purgeRecentLocked()
        DispatchQueue.main.async { [weak self] in
            self?.onChange?()
        }
    }

    private func purgeRecentLocked() {
        let cutoff = Date().addingTimeInterval(-60)
        recentDates.removeAll { $0 < cutoff }
    }
}

// MARK: - 轻量纯色分段显存条与缩放手柄

/// 纯 CALayer 分段显存条（不使用毛玻璃，避免 WindowServer 额外分配显存）
final class SegmentedVRAMBarView: NSView {
    private let inUseLayer = CALayer()
    private let orphanLayer = CALayer()
    private let freeLayer = CALayer()

    private var inUseRatio: CGFloat = 0
    private var orphanRatio: CGFloat = 0
    private var freeRatio: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 3.5
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.18, alpha: 1.0).cgColor

        inUseLayer.backgroundColor = NSColor(calibratedRed: 0.23, green: 0.55, blue: 0.96, alpha: 1.0).cgColor
        orphanLayer.backgroundColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.14, alpha: 1.0).cgColor
        freeLayer.backgroundColor = NSColor(calibratedRed: 0.28, green: 0.33, blue: 0.40, alpha: 1.0).cgColor

        layer?.addSublayer(inUseLayer)
        layer?.addSublayer(orphanLayer)
        layer?.addSublayer(freeLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(inUse: UInt64, orphan: UInt64, free: UInt64, total: UInt64) {
        let denom = max(Double(total), Double(inUse &+ orphan &+ free), 1.0)
        inUseRatio = CGFloat(Double(inUse) / denom)
        orphanRatio = CGFloat(Double(orphan) / denom)
        freeRatio = CGFloat(Double(free) / denom)
        layoutSegments()
    }

    override func layout() {
        super.layout()
        layoutSegments()
    }

    private func layoutSegments() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let inUseW = (w * inUseRatio).rounded(.toNearestOrAwayFromZero)
        let orphanW = (w * orphanRatio).rounded(.toNearestOrAwayFromZero)
        let freeW = max(0, min(w - inUseW - orphanW, (w * freeRatio).rounded(.toNearestOrAwayFromZero)))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        inUseLayer.frame = CGRect(x: 0, y: 0, width: inUseW, height: h)
        orphanLayer.frame = CGRect(x: inUseW, y: 0, width: orphanW, height: h)
        freeLayer.frame = CGRect(x: inUseW + orphanW, y: 0, width: freeW, height: h)
        CATransaction.commit()
    }
}

final class ResizeGripView: NSView {
    private var startFrame: NSRect = .zero
    private var startMouse: NSPoint = .zero

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        startFrame = window?.frame ?? .zero
        startMouse = NSEvent.mouseLocation
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window = window else { return }
        let now = NSEvent.mouseLocation
        let dx = now.x - startMouse.x
        let dy = startMouse.y - now.y

        let newWidth = min(max(startFrame.width + dx, 270), 520)
        let newHeight = min(max(startFrame.height + dy, 116), 340)
        let newOrigin = NSPoint(x: startFrame.minX, y: startFrame.maxY - newHeight)
        window.setFrame(
            NSRect(origin: newOrigin, size: NSSize(width: newWidth, height: newHeight)),
            display: true
        )
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedWhite: 0.72, alpha: 0.55).setStroke()
        let path = NSBezierPath()
        path.lineWidth = 1
        for i in 0..<3 {
            let offset = CGFloat(i) * 4 + 3
            path.move(to: NSPoint(x: bounds.maxX - offset, y: bounds.minY + 2))
            path.line(to: NSPoint(x: bounds.maxX - 2, y: bounds.minY + offset))
        }
        path.stroke()
    }
}

// MARK: - 主应用代理

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let panelFrameKey = "panelFrame"
    private let refreshIntervalKey = "refreshInterval"
    private let alwaysOnTopKey = "alwaysOnTop"
    private let panelVisibleKey = "panelVisible"

    private let defaultWidth: CGFloat = 320
    private let defaultHeight: CGFloat = 136

    private var bootDate = kernelBootDate()
    private var monitor = LogMonitor()
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var panel: NSPanel!

    private var titleLabel: NSTextField!
    private var vramBar: SegmentedVRAMBarView!
    private var vramLabel: NSTextField!
    private var errorLabel: NSTextField!
    private var lastLabel: NSTextField!

    private var timer: Timer?
    private var refreshInterval: TimeInterval = 2.0
    private var alwaysOnTop = false
    private var lastStats: GPUStats?

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private let menuModel = NSMenuItem(title: "GPU: --", action: nil, keyEquivalent: "")
    private let menuOrphan = NSMenuItem(title: "Orphan: --", action: nil, keyEquivalent: "")
    private let menuFree = NSMenuItem(title: "Free: --", action: nil, keyEquivalent: "")
    private let menuInUse = NSMenuItem(title: "In use: --", action: nil, keyEquivalent: "")
    private let menuUtil = NSMenuItem(title: "Util: --", action: nil, keyEquivalent: "")
    private let menuTotal = NSMenuItem(title: "AMD ERROR total: --", action: nil, keyEquivalent: "")
    private let menuRecent = NSMenuItem(title: "AMD ERROR last 60s: --", action: nil, keyEquivalent: "")
    private let menuLast = NSMenuItem(title: "Last error: --", action: nil, keyEquivalent: "")

    private var intervalItems: [TimeInterval: NSMenuItem] = [:]
    private var alwaysOnTopItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        loadPreferences()
        buildMenu()
        buildPanel()

        monitor = LogMonitor(bootDate: bootDate)
        monitor.onChange = { [weak self] in
            self?.refresh()
        }
        monitor.start()

        rescheduleTimer()
        refresh()

        let shouldShowPanel = UserDefaults.standard.object(forKey: panelVisibleKey) as? Bool ?? true
        if shouldShowPanel {
            panel.orderFrontRegardless()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        savePanelFrame()
        monitor.stop()
    }

    private func loadPreferences() {
        let savedInterval = UserDefaults.standard.double(forKey: refreshIntervalKey)
        if [2.0, 5.0, 10.0].contains(savedInterval) {
            refreshInterval = savedInterval
        }
        alwaysOnTop = UserDefaults.standard.bool(forKey: alwaysOnTopKey)
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusItem.button?.title = "GPU --"

        menu = NSMenu()
        let heading = NSMenuItem(title: "GPU VRAM Monitor v1.1.0", action: nil, keyEquivalent: "")
        heading.isEnabled = false
        menu.addItem(heading)
        menu.addItem(.separator())

        for item in [menuModel, menuOrphan, menuFree, menuInUse, menuUtil, menuTotal, menuRecent, menuLast] {
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "显示/隐藏悬浮窗", action: #selector(togglePanel), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)

        alwaysOnTopItem = NSMenuItem(title: "悬浮窗始终置顶", action: #selector(toggleAlwaysOnTop), keyEquivalent: "")
        alwaysOnTopItem.target = self
        alwaysOnTopItem.state = alwaysOnTop ? .on : .off
        menu.addItem(alwaysOnTopItem)

        let intervalMenu = NSMenu()
        for sec in [2.0, 5.0, 10.0] {
            let item = NSMenuItem(title: "\(Int(sec)) 秒", action: #selector(selectRefreshInterval(_:)), keyEquivalent: "")
            item.target = self
            item.tag = Int(sec)
            item.state = (refreshInterval == sec) ? .on : .off
            intervalItems[sec] = item
            intervalMenu.addItem(item)
        }
        let intervalParent = NSMenuItem(title: "刷新频率", action: nil, keyEquivalent: "")
        intervalParent.submenu = intervalMenu
        menu.addItem(intervalParent)

        menu.addItem(.separator())

        let bigger = NSMenuItem(title: "放大窗口", action: #selector(enlargePanel), keyEquivalent: "")
        bigger.target = self
        menu.addItem(bigger)

        let smaller = NSMenuItem(title: "缩小窗口", action: #selector(shrinkPanel), keyEquivalent: "")
        smaller.target = self
        menu.addItem(smaller)

        let resetSize = NSMenuItem(title: "重置窗口大小", action: #selector(resetPanelSize), keyEquivalent: "")
        resetSize.target = self
        menu.addItem(resetSize)

        menu.addItem(.separator())

        let copyItem = NSMenuItem(title: "复制诊断摘要", action: #selector(copyDiagnostics), keyEquivalent: "c")
        copyItem.target = self
        menu.addItem(copyItem)

        let rescanLogItem = NSMenuItem(title: "重新统计内核日志", action: #selector(rescanLogs), keyEquivalent: "")
        rescanLogItem.target = self
        menu.addItem(rescanLogItem)

        let refreshItem = NSMenuItem(title: "立即刷新", action: #selector(refreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 GPU VRAM Monitor", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
    }

    private func buildPanel() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: defaultWidth, height: defaultHeight),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        // 显式强制深色外观，防止系统浅色模式下出现黑底黑字
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.level = alwaysOnTop ? .floating : .normal
        panel.isFloatingPanel = alwaysOnTop
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces]
        panel.minSize = NSSize(width: 270, height: 116)
        panel.maxSize = NSSize(width: 520, height: 340)

        // 不使用 NSVisualEffectView 毛玻璃，避免每秒合成背景导致 WindowServer 反复分配 VRAM
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedRed: 0.08, green: 0.10, blue: 0.14, alpha: 0.96).cgColor
        card.layer?.cornerRadius = 12
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        titleLabel = NSTextField(labelWithString: "GPU VRAM Monitor")
        titleLabel.font = NSFont.boldSystemFont(ofSize: 13)
        titleLabel.textColor = NSColor(calibratedWhite: 0.96, alpha: 1.0)
        titleLabel.lineBreakMode = .byTruncatingTail

        vramBar = SegmentedVRAMBarView(frame: .zero)
        vramBar.translatesAutoresizingMaskIntoConstraints = false
        vramBar.heightAnchor.constraint(equalToConstant: 7).isActive = true

        vramLabel = NSTextField(wrappingLabelWithString: "Orphan --    Free --\nIn use --    Util --")
        vramLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        vramLabel.textColor = NSColor(calibratedWhite: 0.80, alpha: 1.0)

        errorLabel = NSTextField(wrappingLabelWithString: "AMD ERROR total --    last 60s --")
        errorLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        errorLabel.textColor = NSColor(calibratedWhite: 0.94, alpha: 1.0)

        lastLabel = NSTextField(labelWithString: "Last error: --")
        lastLabel.font = NSFont.systemFont(ofSize: 9.5)
        lastLabel.textColor = NSColor(calibratedWhite: 0.58, alpha: 1.0)

        let stack = NSStackView(views: [titleLabel, vramBar, vramLabel, errorLabel, lastLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            vramBar.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])

        let grip = ResizeGripView()
        grip.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(grip)
        NSLayoutConstraint.activate([
            grip.widthAnchor.constraint(equalToConstant: 20),
            grip.heightAnchor.constraint(equalToConstant: 20),
            grip.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -5),
            grip.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -5)
        ])

        panel.contentView = card
        restorePanelFrame()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(panelFrameDidChange),
            name: NSWindow.didMoveNotification,
            object: panel
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(panelFrameDidChange),
            name: NSWindow.didResizeNotification,
            object: panel
        )
    }

    private func defaultPanelFrame() -> NSRect {
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSRect(
            x: screen.minX + 40,
            y: screen.maxY - 230 - defaultHeight,
            width: defaultWidth,
            height: defaultHeight
        )
    }

    private func restorePanelFrame() {
        guard
            let saved = UserDefaults.standard.string(forKey: panelFrameKey),
            !saved.isEmpty
        else {
            panel.setFrame(defaultPanelFrame(), display: false)
            return
        }

        var frame = NSRectFromString(saved)
        guard frame.width.isFinite, frame.height.isFinite,
              frame.width > 0, frame.height > 0 else {
            panel.setFrame(defaultPanelFrame(), display: false)
            return
        }

        frame.size.width = min(max(frame.width, 270), 520)
        frame.size.height = min(max(frame.height, 116), 340)

        let visible = NSScreen.screens.map { $0.visibleFrame }
        guard visible.contains(where: { $0.intersects(frame) }) else {
            panel.setFrame(defaultPanelFrame(), display: false)
            return
        }

        panel.setFrame(frame, display: false)
    }

    private func rescheduleTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer!, forMode: .common)
    }

    @objc private func panelFrameDidChange() {
        savePanelFrame()
    }

    private func savePanelFrame() {
        guard let panel = panel else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: panelFrameKey)
    }

    @objc private func togglePanel() {
        if panel.isVisible {
            panel.orderOut(nil)
            UserDefaults.standard.set(false, forKey: panelVisibleKey)
        } else {
            panel.orderFrontRegardless()
            UserDefaults.standard.set(true, forKey: panelVisibleKey)
        }
    }

    @objc private func toggleAlwaysOnTop() {
        alwaysOnTop.toggle()
        UserDefaults.standard.set(alwaysOnTop, forKey: alwaysOnTopKey)
        alwaysOnTopItem.state = alwaysOnTop ? .on : .off
        panel.level = alwaysOnTop ? .floating : .normal
        panel.isFloatingPanel = alwaysOnTop
    }

    @objc private func selectRefreshInterval(_ sender: NSMenuItem) {
        let sec = TimeInterval(sender.tag)
        guard [2.0, 5.0, 10.0].contains(sec) else { return }
        refreshInterval = sec
        UserDefaults.standard.set(sec, forKey: refreshIntervalKey)
        for (key, item) in intervalItems {
            item.state = (key == sec) ? .on : .off
        }
        rescheduleTimer()
    }

    @objc private func enlargePanel() {
        resizePanel(dw: 40, dh: 20)
    }

    @objc private func shrinkPanel() {
        resizePanel(dw: -40, dh: -20)
    }

    @objc private func resetPanelSize() {
        let frame = panel.frame
        panel.setFrame(
            NSRect(x: frame.minX, y: frame.maxY - defaultHeight, width: defaultWidth, height: defaultHeight),
            display: true
        )
    }

    private func resizePanel(dw: CGFloat, dh: CGFloat) {
        let frame = panel.frame
        let width = min(max(frame.width + dw, 270), 520)
        let height = min(max(frame.height + dh, 116), 340)
        panel.setFrame(
            NSRect(x: frame.minX, y: frame.maxY - height, width: width, height: height),
            display: true
        )
    }

    @objc private func copyDiagnostics() {
        let snap = monitor.snapshot()
        let lastStr = snap.lastDate.map { timeFormatter.string(from: $0) } ?? "none"
        let bootStr = ISO8601DateFormatter().string(from: bootDate)
        let text: String
        if let s = lastStats {
            text = String(
                format: "GPU: %@ (Total %.2f GB)\nOrphan: %.2f GB | Free: %.2f GB | In use: %.2f GB | Util: %d%%\nBoot: %@\nAMD ERROR total: %d | last 60s: %d | Last error: %@",
                s.modelName, s.totalGB, s.orphanGB, s.freeGB, s.inUseGB, s.utilization,
                bootStr, snap.total, snap.recent, lastStr
            )
        } else {
            text = "GPU: unavailable\nBoot: \(bootStr)\nAMD ERROR total: \(snap.total) | last 60s: \(snap.recent) | Last error: \(lastStr)"
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func rescanLogs() {
        bootDate = kernelBootDate()
        restartMonitor()
    }

    @objc private func refreshNow() {
        refresh()
    }

    private func restartMonitor() {
        monitor.stop()
        monitor = LogMonitor(bootDate: bootDate)
        monitor.onChange = { [weak self] in
            self?.refresh()
        }
        monitor.start()
        refresh()
    }

    @objc private func quitApp() {
        monitor.stop()
        NSApp.terminate(nil)
    }

    private func setLabel(_ field: NSTextField, _ value: String) {
        if field.stringValue != value {
            field.stringValue = value
        }
    }

    private func setMenuTitle(_ item: NSMenuItem, _ value: String) {
        if item.title != value {
            item.title = value
        }
    }

    private func setStatusTitle(_ value: String) {
        if statusItem.button?.title != value {
            statusItem.button?.title = value
        }
    }

    private func refresh() {
        let currentBoot = kernelBootDate()
        if abs(currentBoot.timeIntervalSince(bootDate)) > 10 {
            bootDate = currentBoot
            restartMonitor()
            return
        }

        let stats = GPUReader.read()
        self.lastStats = stats
        let snap = monitor.snapshot()
        let total = snap.total
        let recent = snap.recent

        if let s = stats {
            setLabel(titleLabel, "\(s.modelName) (\(String(format: "%.1fG", s.totalGB)))")
            setStatusTitle(String(format: "GPU %.1f/%.1fG E%d", s.orphanGB, s.freeGB, total))
            setLabel(
                vramLabel,
                String(
                    format: "Orphan %.2f GB    Free %.2f GB\nIn use %.2f GB    Util %d%%",
                    s.orphanGB, s.freeGB, s.inUseGB, s.utilization
                )
            )
            vramBar.update(inUse: s.inUse, orphan: s.orphan, free: s.free, total: s.total)

            setMenuTitle(menuModel, "GPU: \(s.modelName) (\(String(format: "%.2f GB", s.totalGB)))")
            setMenuTitle(menuOrphan, String(format: "Orphan: %.2f GB", s.orphanGB))
            setMenuTitle(menuFree, String(format: "Free: %.2f GB", s.freeGB))
            setMenuTitle(menuInUse, String(format: "In use: %.2f GB", s.inUseGB))
            setMenuTitle(menuUtil, "Util: \(s.utilization)%")

            let danger = s.freeGB < 0.5 || recent > 0
            statusItem.button?.contentTintColor = danger ? .systemRed : .labelColor
            errorLabel.textColor = danger
                ? NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.34, alpha: 1.0)
                : NSColor(calibratedWhite: 0.94, alpha: 1.0)
        } else {
            setLabel(titleLabel, "GPU VRAM Monitor")
            setStatusTitle("GPU --/--G E\(total)")
            setLabel(vramLabel, "GPU 读取失败")
            vramBar.update(inUse: 0, orphan: 0, free: 0, total: 1)
            setMenuTitle(menuModel, "GPU: 读取失败")
            statusItem.button?.contentTintColor = .labelColor
        }

        setLabel(errorLabel, "AMD ERROR total \(total)    last 60s \(recent)")
        setMenuTitle(menuTotal, "AMD ERROR total: \(total)")
        setMenuTitle(menuRecent, "AMD ERROR last 60s: \(recent)")

        if let last = snap.lastDate {
            let text = timeFormatter.string(from: last)
            setLabel(lastLabel, "Last error: \(text)")
            setMenuTitle(menuLast, "Last error: \(text)")
        } else {
            setLabel(lastLabel, "Last error: none")
            setMenuTitle(menuLast, "Last error: none")
        }
    }
}

// MARK: - 命令行单次诊断入口（供自动化验证与排查使用）

func runOnceCLIIfRequested() -> Bool {
    let args = CommandLine.arguments
    guard args.contains("--once") else { return false }
    let skipLog = args.contains("--skip-log")

    let boot = kernelBootDate()
    let stats = GPUReader.read()
    var total = 0
    var recent = 0
    var lastStr = ""

    if !skipLog {
        let mon = LogMonitor(bootDate: boot)
        mon.runInitialSync()
        let snap = mon.snapshot()
        total = snap.total
        recent = snap.recent
        if let d = snap.lastDate {
            lastStr = ISO8601DateFormatter().string(from: d)
        }
    }

    var payload: [String: Any] = [
        "bootTime": ISO8601DateFormatter().string(from: boot),
        "totalErrors": total,
        "recentErrors60s": recent,
        "lastErrorTime": lastStr.isEmpty ? NSNull() : lastStr,
        "skipLog": skipLog
    ]
    if let s = stats {
        payload["gpu"] = [
            "model": s.modelName,
            "totalBytes": s.total,
            "orphanBytes": s.orphan,
            "freeBytes": s.free,
            "inUseBytes": s.inUse,
            "utilizationPercent": s.utilization,
            "orphanGB": (s.orphanGB * 100).rounded() / 100,
            "freeGB": (s.freeGB * 100).rounded() / 100,
            "inUseGB": (s.inUseGB * 100).rounded() / 100,
            "totalGB": (s.totalGB * 100).rounded() / 100
        ]
    } else {
        payload["gpu"] = NSNull()
    }

    if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    }
    return true
}

// MARK: - 程序入口

if runOnceCLIIfRequested() {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
