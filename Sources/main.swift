// CableMirror - wired phone mirroring for macOS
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

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var window: NSWindow!
    private var toolbarView: NSView!
    private var previewView: PreviewView!
    private var statusLabel: NSTextField!
    private var devicePopup: NSPopUpButton!
    private var volumeSlider: NSSlider!
    private var muteButton: NSButton!
    private var topButton: NSButton!
    private var androidButton: NSButton!
    private var rowButtons: [NSButton] = []

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.bishal.cablemirror.session")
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
        let contentRect = NSRect(x: 0, y: 0, width: 460, height: 900)
        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "CableMirror"
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 400, height: 620)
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
        topButton.toolTip = "Keep CableMirror above other windows"
        topButton.setButtonType(.toggle)
        topButton.state = UserDefaults.standard.bool(forKey: "alwaysOnTop") ? .on : .off
        toolbarView.addSubview(topButton)
        applyAlwaysOnTop()

        let rotateButton = makeButton(title: "Rotate", action: #selector(rotatePreview))
        toolbarView.addSubview(rotateButton)

        androidButton = makeButton(title: "Android", action: #selector(toggleAndroid))
        toolbarView.addSubview(androidButton)

        muteButton = makeButton(title: isMuted ? "Unmute" : "Mute", action: #selector(toggleMute))
        toolbarView.addSubview(muteButton)

        volumeSlider = NSSlider(value: Double(savedVolume()), minValue: 0, maxValue: 1, target: self, action: #selector(volumeChanged))
        volumeSlider.controlSize = .small
        toolbarView.addSubview(volumeSlider)
        rowButtons = [fullScreenButton, topButton, rotateButton, androidButton, muteButton]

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
        let toolbarHeight: CGFloat = 86
        toolbarView.frame = NSRect(x: 0, y: bounds.height - toolbarHeight, width: bounds.width, height: toolbarHeight)
        previewView.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height - toolbarHeight)

        let margin: CGFloat = 12
        statusLabel.frame = NSRect(x: margin, y: 52, width: bounds.width - 190, height: 22)
        devicePopup.frame = NSRect(x: bounds.width - 172, y: 50, width: 160, height: 24)

        // Second row: buttons left, volume right.
        var x = margin
        let rowY: CGFloat = 14
        let buttonHeight: CGFloat = 24
        for button in rowButtons {
            let width = max(58, button.fittingSize.width + 10)
            button.frame = NSRect(x: x, y: rowY, width: width, height: buttonHeight)
            x += width + 6
        }
        let sliderWidth: CGFloat = 82
        volumeSlider.frame = NSRect(x: bounds.width - margin - sliderWidth, y: rowY + 2, width: sliderWidth, height: 20)
    }

    func windowDidResize(_ notification: Notification) {
        layoutContent()
    }

    private func buildMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        mainMenu.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit CableMirror", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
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
            CableMirror needs Camera permission

            macOS treats the wired iPhone screen
            like a camera. Turn on CableMirror in:

            System Settings > Privacy & Security
            > Camera, and also > Microphone
            for the phone sound.

            Then quit and open CableMirror again.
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
        alert.informativeText = "macOS treats the wired iPhone screen like a camera, and its sound like a microphone. CableMirror only uses the phone you plug in with a cable."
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
                self.applyRotation()
                self.updateKeepAwake()
                self.statusLabel.stringValue = "● \(deviceName)\(formatText.isEmpty ? "" : "  •  \(formatText)")"
            }
        }
    }

    /// Pick the sharpest format, capped at 60 fps for stable low-latency playback.
    private func configureBestFormat(for device: AVCaptureDevice) -> String {
        var best: AVCaptureDevice.Format?
        var bestScore = -1.0
        var bestWidth: Int32 = 0
        var bestHeight: Int32 = 0
        var bestFPS = 0.0

        for format in device.formats {
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let pixels = Double(dimensions.width) * Double(dimensions.height)
            let fps = format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            let score = pixels + min(fps, 60) * 1000
            if score > bestScore {
                bestScore = score
                best = format
                bestWidth = dimensions.width
                bestHeight = dimensions.height
                bestFPS = fps
            }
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
            let fpsText = bestFPS >= 59 ? "60 fps" : "\(Int(bestFPS.rounded())) fps"
            return "\(bestWidth)×\(bestHeight)  •  \(fpsText)"
        }
        return ""
    }

    private func stopSession() {
        sessionRunning = false
        currentDeviceID = nil
        currentDeviceName = nil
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

    private func updateStatusElapsed() {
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
            CableMirror found no scrcpy on this Mac.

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

        let logURL = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("cablemirror-scrcpy.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        androidLogURL = logURL

        let process = Process()
        process.executableURL = URL(fileURLWithPath: scrcpyPath)
        var arguments = [
            "--stay-awake",
            "--max-fps=60",
            "--video-bit-rate=16M",
            "--audio-bit-rate=128K",
            "--window-title=CableMirror Android"
        ]
        if UserDefaults.standard.bool(forKey: "alwaysOnTop") {
            arguments.append("--always-on-top")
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
                reason: "CableMirror is mirroring a phone"
            )
        }
        if displayAssertionID == 0 {
            var assertionID: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(255),
                "CableMirror phone mirroring" as CFString,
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
                "CableMirror phone mirroring" as CFString,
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
