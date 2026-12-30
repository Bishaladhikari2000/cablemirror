// WireMirror - wired phone mirroring for macOS
// iPhone / iPad: native CoreMediaIO + AVFoundation USB capture (video + audio).
// Android: launches scrcpy over USB when it is installed (video + audio, control).
// Built for long sessions: no recording, no transcoding in this app, auto-reconnect,
// and sleep prevention while mirroring.

import AppKit
import AVFoundation
import CoreMediaIO
import IOKit.pwr_mgt

// MARK: - Preview view

final class PreviewView: NSView {
    var previewLayer: AVCaptureVideoPreviewLayer?
    var onDoubleClick: (() -> Void)?

    let placeholder: NSTextField = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.alignment = .center
        field.textColor = NSColor(calibratedWhite: 0.82, alpha: 1)
        field.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        field.isSelectable = false
        return field
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        addSubview(placeholder)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setPreviewLayer(_ newLayer: AVCaptureVideoPreviewLayer) {
        previewLayer?.removeFromSuperlayer()
        previewLayer = newLayer
        newLayer.frame = bounds
        newLayer.videoGravity = .resizeAspect
        newLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(newLayer)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
        let width = min(bounds.width - 48, 380)
        let height: CGFloat = 260
        placeholder.frame = NSRect(
            x: (bounds.width - width) / 2,
            y: (bounds.height - height) / 2,
            width: max(width, 200),
            height: height
        )
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick?()
        } else {
            super.mouseDown(with: event)
        }
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    private var window: NSWindow!
    private var toolbarView: NSView!
    private var previewView: PreviewView!
    private var statusLabel: NSTextField!
    private var devicePopup: NSPopUpButton!
    private var volumeSlider: NSSlider!
    private var muteButton: NSButton!
    private var topButton: NSButton!
    private var androidButton: NSButton!
    private var resolutionPopup: NSPopUpButton!
    private var infoLabel: NSTextField!
    private var rowButtons: [NSButton] = []

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.bishal.wiremirror.session")
    private var audioOutput: AVCaptureAudioPreviewOutput?
    private var currentDeviceID: String?
    private var currentDeviceName: String?
    private var sessionRunning = false
    private var isStarting = false
    private var mirrorStartDate: Date?
    private var rotationAngle: CGFloat = 0
    private var pollCount = 0
    private var lastDeviceSignature = ""
    private var didShowPermissionAlert = false
    private var currentFormatText = ""
    private var currentVideoWidth: Int32 = 0
    private var currentVideoHeight: Int32 = 0
    private var isLandscape = false
    private let videoDataQueue = DispatchQueue(label: "com.bishal.wiremirror.videodata")

    /// Long-edge pixel cap chosen with the Resolution button. 0 means Auto Best.
    private var resolutionCap: Int {
        get { UserDefaults.standard.integer(forKey: "resolutionCap") }
        set { UserDefaults.standard.set(newValue, forKey: "resolutionCap") }
    }
    private var resolutionCapText: String {
        resolutionCap == 0 ? "Auto Best" : "\(resolutionCap)p"
    }
    private var orientationText: String {
        guard currentVideoWidth > 0, currentVideoHeight > 0 else { return "Orientation: waiting" }
        return isLandscape ? "Landscape" : "Portrait"
    }

    private var androidProcess: Process?
    private var androidLogURL: URL?

    private var displayAssertionID: IOPMAssertionID = 0
    private var systemAssertionID: IOPMAssertionID = 0
    private var activityToken: NSObjectProtocol?

    private var isMuted: Bool {
        get { UserDefaults.standard.bool(forKey: "muted") }
        set { UserDefaults.standard.set(newValue, forKey: "muted") }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        allowScreenCaptureDevices()
        buildWindow()
        buildMenu()
        observeNotifications()
        requestPermissionsThenStart()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        androidProcess?.terminate()
        sessionQueue.sync {
            if session.isRunning { session.stopRunning() }
        }
        releaseKeepAwake()
    }

    // MARK: Window and controls

    private func buildWindow() {
        let contentRect = NSRect(x: 0, y: 0, width: 560, height: 920)
        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "WireMirror"
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 540, height: 560)
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.delegate = self
        window.center()

        let content = NSView(frame: contentRect)
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = content

        toolbarView = NSView(frame: .zero)
        toolbarView.wantsLayer = true
        toolbarView.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1).cgColor
        content.addSubview(toolbarView)

        statusLabel = NSTextField(labelWithString: "Waiting for phone...")
        statusLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        statusLabel.textColor = .white
        statusLabel.lineBreakMode = .byTruncatingTail
        toolbarView.addSubview(statusLabel)

        devicePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        devicePopup.controlSize = .small
        devicePopup.target = self
        devicePopup.action = #selector(deviceSelectionChanged)
        devicePopup.addItem(withTitle: "No iPhone found")
        toolbarView.addSubview(devicePopup)

        let fullScreenButton = makeButton(title: "Full", action: #selector(toggleFullScreen))
        fullScreenButton.toolTip = "Full screen (double-click the picture too)"
        toolbarView.addSubview(fullScreenButton)

        topButton = makeButton(title: "On Top", action: #selector(toggleAlwaysOnTop))
        topButton.toolTip = "Keep WireMirror above other windows"
        topButton.setButtonType(.toggle)
        topButton.state = UserDefaults.standard.bool(forKey: "alwaysOnTop") ? .on : .off
        toolbarView.addSubview(topButton)
        applyAlwaysOnTop()

        let rotateButton = makeButton(title: "Rotate", action: #selector(rotatePreview))
        rotateButton.toolTip = "Rotate the picture by hand. Portrait and landscape are also detected automatically."
        toolbarView.addSubview(rotateButton)

        resolutionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        resolutionPopup.controlSize = .small
        resolutionPopup.font = NSFont.systemFont(ofSize: 12)
        resolutionPopup.toolTip = "Resolution: Auto Best is sharpest. Lower uses less Mac power and can feel faster."
        resolutionPopup.target = self
        resolutionPopup.action = #selector(resolutionChanged)
        for (title, cap) in [("Auto Best", 0), ("2160p", 2160), ("1440p", 1440), ("1080p", 1080), ("720p", 720), ("540p", 540)] {
            resolutionPopup.addItem(withTitle: title)
            resolutionPopup.lastItem?.representedObject = cap
        }
        if let index = [0, 2160, 1440, 1080, 720, 540].firstIndex(of: resolutionCap) {
            resolutionPopup.selectItem(at: index)
        }
        toolbarView.addSubview(resolutionPopup)

        androidButton = makeButton(title: "Android", action: #selector(toggleAndroid))
        toolbarView.addSubview(androidButton)

        muteButton = makeButton(title: isMuted ? "Unmute" : "Mute", action: #selector(toggleMute))
        toolbarView.addSubview(muteButton)

        let infoButton = makeButton(title: "Info", action: #selector(showInfo))
        infoButton.toolTip = "Device, resolution, orientation, session and help"
        toolbarView.addSubview(infoButton)

        volumeSlider = NSSlider(value: Double(savedVolume()), minValue: 0, maxValue: 1, target: self, action: #selector(volumeChanged))
        volumeSlider.controlSize = .small
        volumeSlider.toolTip = "Phone sound volume"
        toolbarView.addSubview(volumeSlider)
        rowButtons = [fullScreenButton, topButton, rotateButton, androidButton, muteButton, infoButton]

        infoLabel = NSTextField(labelWithString: "Plug in a phone to see its details here")
        infoLabel.font = NSFont.systemFont(ofSize: 11.5)
        infoLabel.textColor = NSColor(calibratedWhite: 0.78, alpha: 1)
        infoLabel.lineBreakMode = .byTruncatingTail
        toolbarView.addSubview(infoLabel)

        previewView = PreviewView(frame: .zero)
        previewView.placeholder.stringValue = """
        Connect your iPhone with a cable

        1. Plug the cable into your Mac
        2. Unlock the iPhone
        3. Tap Trust if it asks

        Picture and sound start by themselves.
        Double-click for full screen.

        Android: connect with USB debugging on,
        then press the Android button.
        """
        previewView.onDoubleClick = { [weak self] in
            self?.toggleFullScreen()
        }
        content.addSubview(previewView)

        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewView.setPreviewLayer(previewLayer)

        layoutContent()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeButton(title: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.font = NSFont.systemFont(ofSize: 12)
        return button
    }

    private func layoutContent() {
        guard let content = window.contentView else { return }
        let bounds = content.bounds
        let toolbarHeight: CGFloat = 122
        toolbarView.frame = NSRect(x: 0, y: bounds.height - toolbarHeight, width: bounds.width, height: toolbarHeight)
        previewView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - toolbarHeight)

        let margin: CGFloat = 12
        statusLabel.frame = NSRect(x: margin, y: 88, width: bounds.width - 190, height: 22)
        devicePopup.frame = NSRect(x: bounds.width - 172, y: 86, width: 160, height: 24)
        infoLabel.frame = NSRect(x: margin, y: 56, width: bounds.width - 130, height: 20)
        volumeSlider.frame = NSRect(x: bounds.width - margin - 92, y: 57, width: 92, height: 20)

        // Second row: buttons left, volume right.
        var x = margin
        let rowY: CGFloat = 14
        let buttonHeight: CGFloat = 24
        for button in rowButtons {
            let width = max(52, button.fittingSize.width + 10)
            button.frame = NSRect(x: x, y: rowY, width: width, height: buttonHeight)
            x += width + 6
            if button === rowButtons[2] {
                // Resolution control sits after Rotate.
                resolutionPopup.frame = NSRect(x: x, y: rowY, width: 104, height: buttonHeight)
                x += 104 + 6
            }
        }
    }

    func windowDidResize(_ notification: Notification) {
        layoutContent()
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit WireMirror", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let viewItem = NSMenuItem()
        mainMenu.addItem(viewItem)
        let viewMenu = NSMenu(title: "View")
        let full = NSMenuItem(title: "Full Screen", action: #selector(toggleFullScreen), keyEquivalent: "f")
        full.keyEquivalentModifierMask = [.command, .control]
        viewMenu.addItem(full)
        let top = NSMenuItem(title: "Always on Top", action: #selector(toggleAlwaysOnTop), keyEquivalent: "t")
        top.keyEquivalentModifierMask = [.command]
        viewMenu.addItem(top)
        let rotate = NSMenuItem(title: "Rotate Preview", action: #selector(rotatePreview), keyEquivalent: "r")
        rotate.keyEquivalentModifierMask = [.command]
        viewMenu.addItem(rotate)
        let info = NSMenuItem(title: "Info", action: #selector(showInfo), keyEquivalent: "i")
        info.keyEquivalentModifierMask = [.command]
        viewMenu.addItem(info)
        let mute = NSMenuItem(title: "Mute / Unmute", action: #selector(toggleMute), keyEquivalent: "m")
        mute.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(mute)
        viewItem.submenu = viewMenu

        NSApp.mainMenu = mainMenu
    }

    // MARK: Permissions

    private func requestPermissionsThenStart() {
        let videoStatus = AVCaptureDevice.authorizationStatus(for: .video)
        if videoStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] _ in
                self?.requestAudioThenStart()
            }
        } else {
            requestAudioThenStart()
        }
    }

    private func requestAudioThenStart() {
        let audioStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if audioStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                DispatchQueue.main.async { self?.startPolling() }
            }
        } else {
            DispatchQueue.main.async { [weak self] in self?.startPolling() }
        }
    }

    private func startPolling() {
        if AVCaptureDevice.authorizationStatus(for: .video) == .denied
            || AVCaptureDevice.authorizationStatus(for: .video) == .restricted {
            statusLabel.stringValue = "Camera permission is off"
            previewView.placeholder.stringValue = """
            WireMirror needs Camera permission

            macOS treats the wired iPhone screen
            like a camera. Turn on WireMirror in:

            System Settings > Privacy & Security
            > Camera, and also > Microphone
            for the phone sound.

            Then quit and open WireMirror again.
            """
            previewView.placeholder.isHidden = false
            if !didShowPermissionAlert {
                didShowPermissionAlert = true
                showPermissionAlert()
            }
            return
        }

        // Warm up device discovery. Without this first call, the
        // device-connected notification may never arrive.
        _ = AVCaptureDevice.devices()

        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.poll()
        }
        poll()
    }

    private func showPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "Allow Camera and Microphone"
        alert.informativeText = "macOS treats the wired iPhone screen like a camera, and its sound like a microphone. WireMirror only uses the phone you plug in with a cable."
        alert.addButton(withTitle: "Open Privacy Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: CoreMediaIO opt-in

    private func cmioElement() -> CMIOObjectPropertyElement {
        if #available(macOS 12.0, *) {
            return CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        }
        return CMIOObjectPropertyElement(kCMIOObjectPropertyElementMaster)
    }

    private func allowScreenCaptureDevices() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: cmioElement()
        )
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &allow
        )
        pokeCMIODeviceList()
    }

    /// Reading the CMIO device list wakes the iOS screen capture assistant.
    private func pokeCMIODeviceList() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: cmioElement()
        )
        var dataSize: UInt32 = 0
        let systemObject = CMIOObjectID(kCMIOObjectSystemObject)
        guard CMIOObjectGetPropertyDataSize(systemObject, &address, 0, nil, &dataSize) == 0,
              dataSize > 0 else { return }
        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.size
        guard count > 0 else { return }
        var ids = [CMIOObjectID](repeating: 0, count: count)
        var usedSize: UInt32 = 0
        _ = CMIOObjectGetPropertyData(systemObject, &address, 0, nil, dataSize, &usedSize, &ids)
    }

    // MARK: Device discovery

    private func wiredPhoneDevices() -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType]
        if #available(macOS 14.0, *) {
            types = [.external]
        } else {
            types = [.externalUnknown]
        }

        var devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .muxed,
            position: .unspecified
        ).devices

        if devices.isEmpty {
            devices = AVCaptureDevice.DiscoverySession(
                deviceTypes: types,
                mediaType: nil,
                position: .unspecified
            ).devices.filter { $0.hasMediaType(.muxed) }
        }

        return devices.filter { device in
            if #available(macOS 14.0, *), device.isContinuityCamera {
                return false
            }
            let name = device.localizedName.lowercased()
            if name.contains("obs") || name.contains("virtual") {
                return false
            }
            return device.isConnected
        }
    }

    private func observeNotifications() {
        let center = NotificationCenter.default
        center.addObserver(forName: .AVCaptureDeviceWasConnected, object: nil, queue: .main) { [weak self] _ in
            self?.poll()
        }
        center.addObserver(forName: .AVCaptureDeviceWasDisconnected, object: nil, queue: .main) { [weak self] _ in
            self?.poll()
        }
        center.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            self.sessionRunning = false
            self.currentDeviceID = nil
            self.statusLabel.stringValue = "Reconnecting..."
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { self.poll() }
        }
        center.addObserver(forName: .AVCaptureSessionWasInterrupted, object: session, queue: .main) { [weak self] _ in
            self?.statusLabel.stringValue = "Paused by macOS, reconnecting..."
        }
        center.addObserver(forName: .AVCaptureSessionInterruptionEnded, object: session, queue: .main) { [weak self] _ in
            self?.poll()
        }
    }

    // MARK: Polling and session control

    private func poll() {
        pollCount += 1
        if isStarting { return }

        // While running well, check lightly. While waiting, look every second.
        if sessionRunning, pollCount % 5 != 0 {
            updateStatusElapsed()
            return
        }

        if !sessionRunning {
            pokeCMIODeviceList()
        }

        let devices = wiredPhoneDevices()
        updateDevicePopup(devices)

        guard let device = selectedDevice(from: devices) else {
            if sessionRunning || currentDeviceID != nil {
                stopSession()
            }
            statusLabel.stringValue = androidProcess == nil
                ? "Waiting for phone... plug in the cable"
                : "Android mirroring is running"
            previewView.placeholder.isHidden = false
            return
        }

        if sessionRunning, currentDeviceID == device.uniqueID, session.isRunning {
            updateStatusElapsed()
            return
        }

        startSession(with: device)
    }

    private func selectedDevice(from devices: [AVCaptureDevice]) -> AVCaptureDevice? {
        if let selectedID = devicePopup.selectedItem?.representedObject as? String,
           let match = devices.first(where: { $0.uniqueID == selectedID }) {
            return match
        }
        return devices.first
    }

    private func updateDevicePopup(_ devices: [AVCaptureDevice]) {
        let signature = devices.map { $0.uniqueID }.joined(separator: "|")
        if signature == lastDeviceSignature { return }
        lastDeviceSignature = signature

        let previousID = devicePopup.selectedItem?.representedObject as? String
        devicePopup.removeAllItems()
        if devices.isEmpty {
            devicePopup.addItem(withTitle: "No iPhone found")
            return
        }
        for device in devices {
            devicePopup.addItem(withTitle: device.localizedName)
            devicePopup.lastItem?.representedObject = device.uniqueID
        }
        if let previousID = previousID,
           let index = devices.firstIndex(where: { $0.uniqueID == previousID }) {
            devicePopup.selectItem(at: index)
        }
    }

    @objc private func deviceSelectionChanged() {
        // Force a restart with the newly chosen phone.
        if let selectedID = devicePopup.selectedItem?.representedObject as? String,
           selectedID != currentDeviceID {
            currentDeviceID = nil
            sessionRunning = false
        }
        poll()
    }

    private func startSession(with device: AVCaptureDevice) {
        isStarting = true
        statusLabel.stringValue = "Connecting to \(device.localizedName)..."
        let deviceID = device.uniqueID
        let deviceName = device.localizedName
        let volume = isMuted ? Float(0) : savedVolume()

        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            var formatText = ""
            var failure: String?

            self.session.beginConfiguration()
            // Note: .inputPriority is iOS-only and unavailable on macOS.
            // Leave the preset alone and set the device format directly.

            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }

            do {
                formatText = self.configureBestFormat(for: device)
                let input = try AVCaptureDeviceInput(device: device)
                if self.session.canAddInput(input) {
                    self.session.addInput(input)
                } else {
                    failure = "macOS would not add this phone as an input."
                }

                // Watch frame size only, so portrait and landscape are
                // detected automatically when the phone turns.
                let videoData = AVCaptureVideoDataOutput()
                videoData.alwaysDiscardsLateVideoFrames = true
                videoData.setSampleBufferDelegate(self, queue: self.videoDataQueue)
                if self.session.canAddOutput(videoData) {
                    self.session.addOutput(videoData)
                }

                let audio = AVCaptureAudioPreviewOutput()
                audio.volume = volume
                if self.session.canAddOutput(audio) {
                    self.session.addOutput(audio)
                    DispatchQueue.main.async { self.audioOutput = audio }
                }
            } catch {
                failure = error.localizedDescription
            }
            self.session.commitConfiguration()

            if failure == nil, !self.session.isRunning {
                self.session.startRunning()
            }

            DispatchQueue.main.async {
                self.isStarting = false
                if let failure = failure {
                    self.sessionRunning = false
                    self.currentDeviceID = nil
                    self.statusLabel.stringValue = "Could not start: \(failure)"
                    self.previewView.placeholder.isHidden = false
                    return
                }
                self.sessionRunning = true
                self.currentDeviceID = deviceID
                self.currentDeviceName = deviceName
                if self.mirrorStartDate == nil {
                    self.mirrorStartDate = Date()
                }
                self.previewView.placeholder.isHidden = true
                self.currentFormatText = formatText
                self.refreshInfoLabel()
                self.applyRotation()
                self.updateKeepAwake()
                self.statusLabel.stringValue = "● \(deviceName)\(formatText.isEmpty ? "" : "  •  \(formatText)")"
            }
        }
    }

    /// Pick the sharpest format at or under the Resolution button cap
    /// (Auto Best means no cap), capped at 60 fps for stable playback.
    private func configureBestFormat(for device: AVCaptureDevice) -> String {
        let cap = resolutionCap
        var best: AVCaptureDevice.Format?
        var bestScore = -1.0
        var bestWidth: Int32 = 0
        var bestHeight: Int32 = 0
        var bestFPS = 0.0
        var smallest: AVCaptureDevice.Format?
        var smallestPixels = Double.greatestFiniteMagnitude
        var smallestWidth: Int32 = 0
        var smallestHeight: Int32 = 0
        var smallestFPS = 0.0

        for format in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let pixels = Double(dimensions.width) * Double(dimensions.height)
            let fps = format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            if pixels < smallestPixels {
                smallestPixels = pixels
                smallest = format
                smallestWidth = dimensions.width
                smallestHeight = dimensions.height
                smallestFPS = fps
            }
            let longEdge = max(dimensions.width, dimensions.height)
            if cap > 0, longEdge > Int32(cap) { continue }
            let score = pixels + min(fps, 60) * 1000
            if score > bestScore {
                bestScore = score
                best = format
                bestWidth = dimensions.width
                bestHeight = dimensions.height
                bestFPS = fps
            }
        }
        // Phone offers nothing at or under the cap: use its smallest format.
        if best == nil, let smallest = smallest {
            best = smallest
            bestWidth = smallestWidth
            bestHeight = smallestHeight
            bestFPS = smallestFPS
        }

        guard let format = best else { return "" }

        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            let targetFPS = min(bestFPS, 60)
            if targetFPS >= 24 {
                let duration = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            device.unlockForConfiguration()
        } catch {
            // The default format still works; do not block mirroring.
        }

        if bestWidth > 0, bestHeight > 0 {
            DispatchQueue.main.async { [weak self] in
                self?.updateOrientation(width: bestWidth, height: bestHeight, resizeWindow: false)
            }
            let fpsText = bestFPS >= 59 ? "60 fps" : "\(Int(bestFPS.rounded())) fps"
            return "\(bestWidth)×\(bestHeight)  •  \(fpsText)"
        }
        return ""
    }

    private func stopSession() {
        sessionRunning = false
        currentDeviceID = nil
        currentDeviceName = nil
        currentFormatText = ""
        currentVideoWidth = 0
        currentVideoHeight = 0
        isLandscape = false
        refreshInfoLabel()
        if androidProcess == nil {
            mirrorStartDate = nil
        }
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
        updateKeepAwake()
    }

    private func sessionElapsedText() -> String {
        guard let start = mirrorStartDate else { return "00:00:00" }
        let seconds = Int(Date().timeIntervalSince(start))
        return String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
    }

    private func refreshInfoLabel() {
        guard infoLabel != nil else { return }
        if sessionRunning, let name = currentDeviceName {
            var parts = [name]
            if !currentFormatText.isEmpty { parts.append(currentFormatText) }
            parts.append(orientationText)
            parts.append("Resolution \(resolutionCapText)")
            parts.append(isMuted ? "Sound muted" : "Sound on")
            parts.append("⏱ \(sessionElapsedText())")
            infoLabel.stringValue = parts.joined(separator: "  •  ")
        } else if androidProcess != nil {
            infoLabel.stringValue = "Android by USB  •  Resolution \(resolutionCapText)  •  ⏱ \(sessionElapsedText())"
        } else {
            infoLabel.stringValue = "Plug in a phone to see its details here  •  Resolution \(resolutionCapText)"
        }
    }

    private func updateStatusElapsed() {
        refreshInfoLabel()
        guard sessionRunning, let name = currentDeviceName else { return }
        if let start = mirrorStartDate {
            let seconds = Int(Date().timeIntervalSince(start))
            let text = String(format: "%02d:%02d:%02d", seconds / 3600, (seconds / 60) % 60, seconds % 60)
            // Keep the device name and show how long this session has run.
            if !statusLabel.stringValue.contains(text) {
                let base = statusLabel.stringValue.components(separatedBy: "  •  ⏱").first ?? "● \(name)"
                statusLabel.stringValue = "\(base)  •  ⏱ \(text)"
            }
        }
    }

    // MARK: Controls

    @objc private func toggleFullScreen() {
        window.toggleFullScreen(nil)
    }

    @objc private func toggleAlwaysOnTop() {
        let on = topButton.state == .on
        UserDefaults.standard.set(on, forKey: "alwaysOnTop")
        applyAlwaysOnTop()
    }

    private func applyAlwaysOnTop() {
        window.level = UserDefaults.standard.bool(forKey: "alwaysOnTop") ? .floating : .normal
    }

    @objc private func resolutionChanged() {
        guard let cap = resolutionPopup.selectedItem?.representedObject as? Int else { return }
        resolutionCap = cap
        refreshInfoLabel()
        // Restart the iPhone session so the new resolution applies now.
        // Android picks it up next time the Android button starts scrcpy.
        if sessionRunning {
            sessionRunning = false
            currentDeviceID = nil
            poll()
        }
    }

    @objc private func showInfo() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let deviceLine: String
        if sessionRunning, let name = currentDeviceName {
            deviceLine = "\(name) by USB cable"
        } else if androidProcess != nil {
            deviceLine = "Android by USB cable (scrcpy window)"
        } else {
            deviceLine = "No phone connected yet"
        }
        let alert = NSAlert()
        alert.messageText = "WireMirror for Mac \(version)"
        alert.informativeText = """
        Device: \(deviceLine)
        Picture: \(currentFormatText.isEmpty ? "waiting for phone" : currentFormatText)
        Orientation: \(orientationText) (detected automatically, window turns with the phone)
        Resolution setting: \(resolutionCapText)
        Sound: \(isMuted ? "muted" : "on, volume \(Int(savedVolume() * 100))%")
        Session time: \(sessionElapsedText())
        Always on top: \(UserDefaults.standard.bool(forKey: "alwaysOnTop") ? "yes" : "no")

        Tips
        • Double-click the picture for full screen
        • Turn the phone sideways for landscape video and games
        • Lower resolution uses less Mac power and can feel faster
        • Rotate button turns the picture by hand if you ever need it
        • Nothing is recorded or uploaded. The cable is the connection.
        """
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: Orientation detection

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        guard width > 0, height > 0 else { return }
        DispatchQueue.main.async { [weak self] in
            self?.updateOrientation(width: width, height: height, resizeWindow: true)
        }
    }

    private func updateOrientation(width: Int32, height: Int32, resizeWindow: Bool) {
        let landscape = width > height
        let changed = landscape != isLandscape || currentVideoWidth == 0
        currentVideoWidth = width
        currentVideoHeight = height
        isLandscape = landscape
        if changed {
            refreshInfoLabel()
            if resizeWindow, sessionRunning {
                fitWindowToOrientation()
            }
        }
    }

    /// Turn the window wide for landscape and tall for portrait,
    /// keeping its centre where it is. Full screen is left alone.
    private func fitWindowToOrientation() {
        guard !window.styleMask.contains(.fullScreen) else { return }
        let screen = window.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let toolbarHeight: CGFloat = 122
        var size: NSSize
        if isLandscape {
            let width = min(visible.width - 40, 1020)
            size = NSSize(width: width, height: width * 9 / 16 + toolbarHeight)
        } else {
            let height = min(visible.height - 40, 920)
            size = NSSize(width: 560, height: height)
        }
        let centre = NSPoint(x: window.frame.midX, y: window.frame.midY)
        var frame = NSRect(x: centre.x - size.width / 2, y: centre.y - size.height / 2,
                           width: size.width, height: size.height)
        frame.origin.x = max(visible.minX, min(frame.origin.x, visible.maxX - frame.width))
        frame.origin.y = max(visible.minY, min(frame.origin.y, visible.maxY - frame.height))
        window.setFrame(frame, display: true, animate: true)
        layoutContent()
    }

    @objc private func rotatePreview() {
        rotationAngle = (rotationAngle + 90).truncatingRemainder(dividingBy: 360)
        applyRotation()
    }

    private func applyRotation() {
        guard let connection = previewView.previewLayer?.connection else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        if connection.isVideoMirroringSupported {
            connection.isVideoMirrored = false
        }
        if #available(macOS 14.0, *) {
            if connection.isVideoRotationAngleSupported(rotationAngle) {
                connection.videoRotationAngle = rotationAngle
            }
        } else if connection.isVideoOrientationSupported {
            switch rotationAngle {
            case 90: connection.videoOrientation = .landscapeRight
            case 180: connection.videoOrientation = .portraitUpsideDown
            case 270: connection.videoOrientation = .landscapeLeft
            default: connection.videoOrientation = .portrait
            }
        }
    }

    private func savedVolume() -> Float {
        let value = UserDefaults.standard.object(forKey: "volume") as? Float
        return value ?? 0.9
    }

    @objc private func volumeChanged() {
        let value = Float(volumeSlider.doubleValue)
        UserDefaults.standard.set(value, forKey: "volume")
        if !isMuted {
            audioOutput?.volume = value
        }
    }

    @objc private func toggleMute() {
        isMuted.toggle()
        muteButton.title = isMuted ? "Unmute" : "Mute"
        audioOutput?.volume = isMuted ? 0 : savedVolume()
        refreshInfoLabel()
        layoutContent()
    }

    // MARK: Android via scrcpy

    @objc private func toggleAndroid() {
        if let process = androidProcess, process.isRunning {
            process.terminate()
            return
        }
        startAndroid()
    }

    private func startAndroid() {
        let candidates = [
            "/opt/homebrew/bin/scrcpy",
            "/usr/local/bin/scrcpy",
            "/opt/local/bin/scrcpy"
        ]
        guard let scrcpyPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            let alert = NSAlert()
            alert.messageText = "Android mirroring needs scrcpy"
            alert.informativeText = """
            WireMirror found no scrcpy on this Mac.

            Install it once in Terminal:
            brew install scrcpy
            brew install --cask android-platform-tools

            Then connect the Android phone with a cable, turn on USB debugging, allow this computer on the phone, and press Android again. Sound needs Android 11 or newer.
            """
            alert.addButton(withTitle: "Copy Install Command")
            alert.addButton(withTitle: "OK")
            if alert.runModal() == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew install scrcpy && brew install --cask android-platform-tools", forType: .string)
            }
            return
        }

        let logURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("wiremirror-scrcpy.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        androidLogURL = logURL

        let process = Process()
        process.executableURL = URL(fileURLWithPath: scrcpyPath)
        var arguments = [
            "--stay-awake",
            "--max-fps=60",
            "--video-bit-rate=16M",
            "--audio-bit-rate=128K",
            "--window-title=WireMirror Android"
        ]
        if UserDefaults.standard.bool(forKey: "alwaysOnTop") {
            arguments.append("--always-on-top")
        }
        if resolutionCap > 0 {
            arguments.append("--max-size=\(resolutionCap)")
        }
        process.arguments = arguments

        var environment = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin"
        environment["PATH"] = extraPath + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        process.environment = environment

        if let logHandle = try? FileHandle(forWritingTo: logURL) {
            process.standardOutput = logHandle
            process.standardError = logHandle
        }

        process.terminationHandler = { [weak self] finished in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.androidProcess = nil
                self.androidButton.title = "Android"
                self.layoutContent()
                if !self.sessionRunning {
                    self.mirrorStartDate = nil
                    self.statusLabel.stringValue = "Waiting for phone... plug in the cable"
                }
                self.updateKeepAwake()
                if finished.terminationStatus != 0 {
                    self.showAndroidError()
                }
            }
        }

        do {
            try process.run()
            androidProcess = process
            androidButton.title = "Stop Android"
            layoutContent()
            if mirrorStartDate == nil { mirrorStartDate = Date() }
            statusLabel.stringValue = "Android mirroring starting..."
            refreshInfoLabel()
            updateKeepAwake()
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not start Android mirroring"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func showAndroidError() {
        var detail = ""
        if let logURL = androidLogURL,
           let log = try? String(contentsOf: logURL, encoding: .utf8) {
            detail = log.split(separator: "\n").suffix(6).joined(separator: "\n")
        }
        let alert = NSAlert()
        alert.messageText = "Android mirroring stopped"
        alert.informativeText = """
        Check these things, then press Android again:

        1. Cable is plugged in and the phone is unlocked
        2. USB debugging is on in Developer options
        3. You tapped Allow for this computer on the phone
        4. Sound needs Android 11 or newer

        \(detail)
        """
        alert.runModal()
    }

    // MARK: Keep awake for long sessions

    private func updateKeepAwake() {
        let shouldKeepAwake = sessionRunning || (androidProcess?.isRunning ?? false)
        if shouldKeepAwake {
            acquireKeepAwake()
        } else {
            releaseKeepAwake()
        }
    }

    private func acquireKeepAwake() {
        if activityToken == nil {
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiated, .latencyCritical],
                reason: "WireMirror is mirroring a phone"
            )
        }
        if displayAssertionID == 0 {
            var assertionID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(255),
                "WireMirror phone mirroring" as CFString,
                &assertionID
            )
            if result == kIOReturnSuccess {
                displayAssertionID = assertionID
            }
        }
        if systemAssertionID == 0 {
            var assertionID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(255),
                "WireMirror phone mirroring" as CFString,
                &assertionID
            )
            if result == kIOReturnSuccess {
                systemAssertionID = assertionID
            }
        }
    }

    private func releaseKeepAwake() {
        if displayAssertionID != 0 {
            IOPMAssertionRelease(displayAssertionID)
            displayAssertionID = 0
        }
        if systemAssertionID != 0 {
            IOPMAssertionRelease(systemAssertionID)
            systemAssertionID = 0
        }
        if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
