import AVFoundation
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        window = UIWindow(frame: UIScreen.main.bounds)
        window?.rootViewController = CameraViewController()
        window?.makeKeyAndVisible()
        application.isIdleTimerDisabled = true // keep streaming with the screen on (use Dim screen to save battery)
        return true
    }
}

/// Camera -> hardware H.264 (VideoToolbox) -> loopback socket -> usbmuxd -> USB -> receiver.py.
/// The iOS twin of the Android MainActivity: same controls, same wire format, same port.
final class CameraViewController: UIViewController, AVCaptureVideoDataOutputSampleBufferDelegate {
    private struct Config {
        let device: AVCaptureDevice
        let maxWidth: Int32
        let fps: Int
        let bpp: Double
    }

    // Capture pipeline. Everything below is touched only on `q`, which is also the frame callback queue.
    private let q = DispatchQueue(label: "camera")
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var encoder: Encoder?
    private var fps = 30
    private var bpp = 0.25
    private let server = Server()

    // UI, main thread only.
    private var devices: [AVCaptureDevice] = []
    private var cameraIndex = 0
    private var streamInfo: String?
    private let preview = PreviewView()
    private let statusLabel = PaddedLabel()
    private let cameraButton = UIButton(type: .system)
    private let resolution = UISegmentedControl(items: ["720p", "1080p", "4K"])
    private let frameRate = UISegmentedControl(items: ["30 fps", "60 fps"])
    private let quality = UISegmentedControl(items: ["Low", "Medium", "High"])
    private let zoom = UISlider()
    private let exposure = UISlider()
    private let focus = UISlider()
    private let torch = UISwitch()
    private let wifiSwitch = UISwitch()
    private let overlay = UILabel()
    private var savedBrightness: CGFloat = 0.5

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .landscapeRight }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .black
        buildUI()

        let types: [AVCaptureDevice.DeviceType] = [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .unspecified).devices
            .sorted { ($0.position == .back ? 0 : 1, $0.deviceType.rawValue) < ($1.position == .back ? 0 : 1, $1.deviceType.rawValue) }
        cameraIndex = devices.firstIndex { $0.position == .back && $0.deviceType == .builtInWideAngleCamera } ?? 0
        updateCameraMenu()

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: q)
        preview.previewLayer.session = session

        server.onConnect = { [weak self] in self?.q.async { self?.encoder?.requestKeyFrame() } }
        server.onChange = { [weak self] in DispatchQueue.main.async { self?.status() } }
        server.start(wifi: wifiSwitch.isOn)

        AVCaptureDevice.requestAccess(for: .video) { _ in DispatchQueue.main.async { self.restart() } }
        status()
    }

    // MARK: Pipeline

    /// Rebuilds the stream; called whenever camera / resolution / fps / quality change.
    private func restart() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            streamInfo = "Camera permission needed: allow it in Settings → Phone Webcam"
            return status()
        }
        guard devices.indices.contains(cameraIndex) else {
            streamInfo = "No camera found"
            return status()
        }
        let config = Config(device: devices[cameraIndex],
                            maxWidth: [1280, 1920, 3840][resolution.selectedSegmentIndex],
                            fps: [30, 60][frameRate.selectedSegmentIndex],
                            bpp: [0.08, 0.15, 0.25][quality.selectedSegmentIndex]) // bits per pixel per frame
        streamInfo = nil
        status()
        q.async { self.configure(config) }
        applyControls()
    }

    private func configure(_ c: Config) {
        encoder = nil // the next frame builds a new one with the new settings
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            if !session.isRunning { session.startRunning() }
            DispatchQueue.main.async { self.preview.setOrientation() }
        }

        if let old = input, old.device != c.device {
            session.removeInput(old)
            input = nil
        }
        if input == nil {
            guard let i = try? AVCaptureDeviceInput(device: c.device), session.canAddInput(i) else {
                return fail("Couldn't open this camera")
            }
            session.addInput(i)
            input = i
        }
        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { return fail("Couldn't start the video output") }
            session.addOutput(output)
        }

        // Fall back to 30 fps if this camera can't do 60 at any size.
        guard let picked = Self.pickFormat(c.device, maxWidth: c.maxWidth, fps: c.fps)
            ?? Self.pickFormat(c.device, maxWidth: c.maxWidth, fps: 30) else {
            return fail("This camera can't do that: try a lower resolution or FPS")
        }
        let (format, fps) = picked
        do {
            try c.device.lockForConfiguration()
            c.device.activeFormat = format
            let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
            c.device.activeVideoMinFrameDuration = duration
            c.device.activeVideoMaxFrameDuration = duration
            c.device.unlockForConfiguration()
        } catch {
            return fail("Camera busy: \(error.localizedDescription)")
        }
        self.fps = fps
        bpp = c.bpp

        if let conn = output.connection(with: .video) {
            if conn.isVideoOrientationSupported { conn.videoOrientation = .landscapeRight }
            if conn.isVideoStabilizationSupported { conn.preferredVideoStabilizationMode = .off } // stabilization adds latency
        }
    }

    private func fail(_ msg: String) {
        DispatchQueue.main.async {
            self.streamInfo = msg
            self.status()
        }
    }

    /// Largest 16:9 format no wider than `maxWidth` that reaches `fps`; else the largest that fits at all.
    private static func pickFormat(_ d: AVCaptureDevice, maxWidth: Int32, fps: Int) -> (AVCaptureDevice.Format, Int)? {
        let ok = d.formats.filter { f in
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                && dims.width <= maxWidth
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) && $0.minFrameRate <= Double(fps) }
        }
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        let wide = ok.filter { dims($0).width * 9 == dims($0).height * 16 }
        let best = wide.max { dims($0).width < dims($1).width }
            ?? ok.max { Int(dims($0).width) * Int(dims($0).height) < Int(dims($1).width) * Int(dims($1).height) }
        return best.map { ($0, fps) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let w = Int32(CVPixelBufferGetWidth(image)), h = Int32(CVPixelBufferGetHeight(image))
        if encoder == nil || encoder?.width != w || encoder?.height != h {
            // USB has bandwidth to spare; the cap keeps 4K60 within what the H.264 encoder accepts.
            let bitrate = min(Int(Double(w) * Double(h) * Double(fps) * bpp), 80_000_000)
            encoder = Encoder(width: w, height: h, fps: fps, bitrate: bitrate) { [server = self.server] data, key in
                server.send(data, key: key)
            }
            let info = encoder == nil ? "Couldn't start the H.264 encoder" : "\(w)×\(h) · \(fps) fps · \(bitrate / 1_000_000) Mbps"
            DispatchQueue.main.async {
                self.streamInfo = info
                self.status()
            }
        }
        encoder?.encode(sample)
    }

    /// Live controls: no restart.
    @objc private func applyControls() {
        let z = CGFloat(zoom.value), e = exposure.value, f = focus.value, t = torch.isOn
        q.async { [self] in
            guard let d = input?.device, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }

            let minZ = d.minAvailableVideoZoomFactor
            let maxZ = max(minZ, min(d.maxAvailableVideoZoomFactor, 10)) // past 10× is mush anyway
            d.videoZoomFactor = minZ + (maxZ - minZ) * z

            // ±2 EV like most Android phones; iOS allows ±8, which is unusable on a slider.
            let bias = max(d.minExposureTargetBias, min(d.maxExposureTargetBias, -2 + 4 * e))
            d.setExposureTargetBias(bias, completionHandler: nil)

            if f > 0, d.isLockingFocusWithCustomLensPositionSupported {
                d.setFocusModeLocked(lensPosition: f, completionHandler: nil) // 0 = nearest, 1 = farthest
            } else if d.isFocusModeSupported(.continuousAutoFocus) {
                d.focusMode = .continuousAutoFocus
            }

            let mode: AVCaptureDevice.TorchMode = t ? .on : .off
            if d.hasTorch, d.isTorchModeSupported(mode) { d.torchMode = mode }
        }
    }

    // MARK: UI

    private func status() {
        let link = server.connection.map { "● PC connected by \($0)" }
            ?? (server.wifi ? "Run receiver.py on the PC (USB or Wi-Fi)" : "Plug in USB and run receiver.py on the PC")
        let net = server.wifi ? "\nWi-Fi: \(Server.wifiAddress() ?? "not connected") · code \(server.code)" : ""
        statusLabel.text = (streamInfo ?? "Starting camera…") + "\n" + link + net
    }

    private func updateCameraMenu() {
        guard devices.indices.contains(cameraIndex) else { return cameraButton.setTitle("No camera", for: .normal) }
        cameraButton.setTitle(devices[cameraIndex].localizedName, for: .normal)
        cameraButton.menu = UIMenu(children: devices.enumerated().map { i, d in
            UIAction(title: d.localizedName, state: i == cameraIndex ? .on : .off) { [weak self] _ in
                guard let self, i != self.cameraIndex else { return }
                self.cameraIndex = i
                self.torch.isOn = false
                self.updateCameraMenu()
                self.restart()
            }
        })
    }

    @objc private func settingChanged() { restart() }

    @objc private func wifiChanged() {
        UserDefaults.standard.set(wifiSwitch.isOn, forKey: "wifi")
        server.setWifi(wifiSwitch.isOn)
        status()
    }

    @objc private func dim() {
        savedBrightness = UIScreen.main.brightness
        UIScreen.main.brightness = 0.01
        overlay.isHidden = false
    }

    @objc private func wake() {
        UIScreen.main.brightness = savedBrightness
        overlay.isHidden = true
    }

    private func buildUI() {
        statusLabel.numberOfLines = 0
        statusLabel.textColor = .white
        statusLabel.font = .systemFont(ofSize: 14)
        statusLabel.backgroundColor = UIColor(white: 0, alpha: 0.6)
        statusLabel.layer.cornerRadius = 6
        statusLabel.clipsToBounds = true

        cameraButton.showsMenuAsPrimaryAction = true
        cameraButton.contentHorizontalAlignment = .leading
        resolution.selectedSegmentIndex = 1
        frameRate.selectedSegmentIndex = 0
        quality.selectedSegmentIndex = 2
        for control in [resolution, frameRate, quality] {
            control.addTarget(self, action: #selector(settingChanged), for: .valueChanged)
        }
        exposure.value = 0.5
        for slider in [zoom, exposure, focus] {
            slider.addTarget(self, action: #selector(applyControls), for: .valueChanged)
        }
        torch.addTarget(self, action: #selector(applyControls), for: .valueChanged)
        wifiSwitch.isOn = UserDefaults.standard.bool(forKey: "wifi")
        wifiSwitch.addTarget(self, action: #selector(wifiChanged), for: .valueChanged)
        let wifiRow = UIStackView(arrangedSubviews: [caption("Wi-Fi (no cable needed)"), wifiSwitch])
        wifiRow.distribution = .equalSpacing

        let dimButton = UIButton(type: .system)
        dimButton.setTitle("Dim screen (saves battery)", for: .normal)
        dimButton.addTarget(self, action: #selector(dim), for: .touchUpInside)

        let torchRow = UIStackView(arrangedSubviews: [caption("Flashlight"), torch])
        torchRow.distribution = .equalSpacing

        let panel = UIStackView(arrangedSubviews: [
            caption("Camera"), cameraButton,
            caption("Resolution"), resolution,
            caption("Frame rate"), frameRate,
            caption("Quality"), quality,
            caption("Zoom"), zoom,
            caption("Exposure"), exposure,
            caption("Focus (far left = auto, then near → far)"), focus,
            wifiRow, torchRow, dimButton,
        ])
        panel.axis = .vertical
        panel.spacing = 6
        let scroll = UIScrollView()
        scroll.addSubview(panel)

        overlay.text = "Streaming — tap to wake"
        overlay.textColor = UIColor(white: 0.2, alpha: 1)
        overlay.textAlignment = .center
        overlay.backgroundColor = .black
        overlay.isHidden = true
        overlay.isUserInteractionEnabled = true
        overlay.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(wake)))

        for v in [preview, statusLabel, scroll, panel, overlay] { v.translatesAutoresizingMaskIntoConstraints = false }
        for v in [preview, statusLabel, scroll, overlay] { view.addSubview(v) }
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: g.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: g.bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: g.trailingAnchor),
            scroll.widthAnchor.constraint(equalToConstant: 260),
            panel.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 12),
            panel.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
            panel.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 12),
            panel.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -12),
            preview.topAnchor.constraint(equalTo: g.topAnchor),
            preview.bottomAnchor.constraint(equalTo: g.bottomAnchor),
            preview.leadingAnchor.constraint(equalTo: g.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: scroll.leadingAnchor),
            statusLabel.topAnchor.constraint(equalTo: preview.topAnchor, constant: 8),
            statusLabel.leadingAnchor.constraint(equalTo: preview.leadingAnchor, constant: 8),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: preview.trailingAnchor, constant: -8),
            overlay.topAnchor.constraint(equalTo: view.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    private func caption(_ text: String) -> UILabel {
        let l = UILabel()
        l.text = text
        l.font = .systemFont(ofSize: 13)
        l.textColor = .secondaryLabel
        l.numberOfLines = 0
        return l
    }
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        previewLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError() }

    func setOrientation() {
        if let c = previewLayer.connection, c.isVideoOrientationSupported { c.videoOrientation = .landscapeRight }
    }
}

final class PaddedLabel: UILabel {
    private let inset = UIEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: inset)) }

    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + inset.left + inset.right, height: s.height + inset.top + inset.bottom)
    }
}
