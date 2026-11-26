import AVFoundation
import AudioToolbox
import SwiftUI

enum CaptureMode: String, CaseIterable, Identifiable {
    case sweep = "SWEEP", photo = "PHOTO"
    var id: String { rawValue }
}

/// PHOTO takes one picture from the dual camera with its depth map and person matte embedded.
/// SWEEP records ~1.2 s of 4K60 SDR with a fast shutter while you slide the phone sideways.
final class CameraModel: NSObject, ObservableObject, AVCaptureFileOutputRecordingDelegate, AVCapturePhotoCaptureDelegate {
    let session = AVCaptureSession()
    private let movie = AVCaptureMovieFileOutput()
    private let photo = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "foureyes.camera")
    private var device: AVCaptureDevice?
    private var configuredMode: CaptureMode?
    weak var previewLayer: AVCaptureVideoPreviewLayer?

    @Published var status: Status = .starting
    @Published var mode: CaptureMode = .photo
    @Published var light = false
    @Published var recording = false
    @Published var progress: Double = 0
    @Published var depthAvailable = true
    /// subject in upright full-frame normalized coords (top-left origin)
    @Published var subject = CGPoint(x: 0.5, y: 0.5)
    @Published var subjectInView: CGPoint? = nil
    @Published var zoom: CGFloat = 1          // as shown: 1× or 2×
    @Published var subjectTapped = false

    enum Status { case starting, ready, denied, unavailable }

    var onSweep: ((URL, CGPoint) -> Void)?
    var onPhoto: ((Data, CGPoint) -> Void)?

    static let sweepSeconds = 1.2

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: queue.async { self.configure(self.mode) }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                if ok { self.queue.async { self.configure(self.mode) } } else { self.publish(.denied) }
            }
        default: publish(.denied)
        }
    }

    func stop() { queue.async { if self.session.isRunning && !self.movie.isRecording { self.session.stopRunning() } } }
    func resume() { queue.async { if self.configuredMode != nil && !self.session.isRunning { self.session.startRunning() } } }
    private func publish(_ s: Status) { DispatchQueue.main.async { self.status = s } }

    func setMode(_ m: CaptureMode) {
        guard m != mode, !recording else { return }
        mode = m
        queue.async { self.configure(m) }
    }

    private func configure(_ m: CaptureMode) {
        session.beginConfiguration()
        // we choose the colour space ourselves: SDR for sweeps, so frames decode the same everywhere
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        let dev: AVCaptureDevice?
        switch m {
        case .sweep:
            session.sessionPreset = .inputPriority
            dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .photo:
            session.sessionPreset = .photo
            dev = AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }
        guard let d = dev, let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input) else {
            session.commitConfiguration(); publish(.unavailable); return
        }
        session.addInput(input)
        device = d
        switch m {
        case .sweep:
            guard session.canAddOutput(movie) else { session.commitConfiguration(); publish(.unavailable); return }
            session.addOutput(movie)
            movie.movieFragmentInterval = .invalid
        case .photo:
            guard session.canAddOutput(photo) else { session.commitConfiguration(); publish(.unavailable); return }
            session.addOutput(photo)
            photo.maxPhotoQualityPrioritization = .quality
            let ok = photo.isDepthDataDeliverySupported
            photo.isDepthDataDeliveryEnabled = ok
            photo.isPortraitEffectsMatteDeliveryEnabled = ok && photo.isPortraitEffectsMatteDeliverySupported
            DispatchQueue.main.async { self.depthAvailable = ok }
        }
        session.commitConfiguration()
        if m == .sweep { configureSweepFormat() }
        for c in session.connections where c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        if let c = movie.connection(with: .video), c.isVideoStabilizationSupported {
            // stabilization warps frames to hide exactly the motion we want to measure
            c.preferredVideoStabilizationMode = .off
        }
        configuredMode = m
        applyZoom(zoomShown)
        if !session.isRunning { session.startRunning() }
        publish(.ready)
    }

    /// 4K at 60 fps, 8-bit SDR (not the 10-bit HLG format, which reads back grey without tone
    /// mapping). Shutter capped at 1/400 s so a moving phone still gives sharp frames.
    private func configureSweepFormat() {
        guard let dev = device else { return }
        func dims(_ f: AVCaptureDevice.Format) -> CMVideoDimensions { CMVideoFormatDescriptionGetDimensions(f.formatDescription) }
        func has60(_ f: AVCaptureDevice.Format) -> Bool { f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 60 } }
        func eightBit(_ f: AVCaptureDevice.Format) -> Bool {
            let t = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            return t == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || t == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
        let sixty = dev.formats.filter(has60)
        let pick = sixty.filter { dims($0).width == 3840 && eightBit($0) && $0.supportedColorSpaces.contains(.sRGB) }.last
            ?? sixty.filter { dims($0).width == 3840 && eightBit($0) }.last
            ?? sixty.filter { dims($0).width == 3840 }.first
            ?? sixty.max { dims($0).width < dims($1).width }
            ?? dev.activeFormat
        guard (try? dev.lockForConfiguration()) != nil else { return }
        dev.activeFormat = pick
        if pick.supportedColorSpaces.contains(.sRGB) { dev.activeColorSpace = .sRGB }
        if pick.isVideoHDRSupported { dev.automaticallyAdjustsVideoHDREnabled = false; dev.isVideoHDREnabled = false }
        let rate: Int32 = has60(pick) ? 60 : 30
        dev.activeVideoMinFrameDuration = CMTime(value: 1, timescale: rate)
        dev.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: rate)
        let cap = CMTime(value: 1, timescale: 400)
        if CMTimeCompare(cap, pick.minExposureDuration) >= 0 { dev.activeMaxExposureDuration = cap }
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        dev.unlockForConfiguration()
    }

    /// Tap in the preview: set subject, focus and exposure there.
    func tap(at layerPoint: CGPoint) {
        guard let layer = previewLayer else { return }
        let full = layer.layerRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
        let n = CGPoint(x: (layerPoint.x - full.minX) / full.width, y: (layerPoint.y - full.minY) / full.height)
        subject = CGPoint(x: min(1, max(0, n.x)), y: min(1, max(0, n.y)))
        subjectInView = layerPoint
        subjectTapped = true
        let dp = layer.captureDevicePointConverted(fromLayerPoint: layerPoint)
        queue.async {
            guard let d = self.device, (try? d.lockForConfiguration()) != nil else { return }
            if d.isFocusPointOfInterestSupported { d.focusPointOfInterest = dp; if d.isFocusModeSupported(.autoFocus) { d.focusMode = .autoFocus } }
            if d.isExposurePointOfInterestSupported { d.exposurePointOfInterest = dp; if d.isExposureModeSupported(.autoExpose) { d.exposureMode = .autoExpose } }
            d.unlockForConfiguration()
        }
    }

    func shutter() {
        guard status == .ready, !recording else { return }
        switch mode {
        case .sweep: sweep()
        case .photo: shoot()
        }
    }

    private func sweep() {
        recording = true
        progress = 0
        let subj = subject
        let wantLight = light
        queue.async {
            // Hold focus, exposure and white balance still for the whole sweep so the four views match.
            if let d = self.device, (try? d.lockForConfiguration()) != nil {
                if d.isFocusModeSupported(.locked) { d.focusMode = .locked }
                if d.isExposureModeSupported(.locked) { d.exposureMode = .locked }
                if d.isWhiteBalanceModeSupported(.locked) { d.whiteBalanceMode = .locked }
                if wantLight, d.hasTorch { d.torchMode = .on }
                d.unlockForConfiguration()
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString).mov")
            self.pendingSubject = subj
            self.movie.startRecording(to: url, recordingDelegate: self)
            self.queue.asyncAfter(deadline: .now() + Self.sweepSeconds) { self.movie.stopRecording() }
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        let start = Date()
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { t in
            let p = min(1, Date().timeIntervalSince(start) / Self.sweepSeconds)
            self.progress = p
            if p >= 1 { t.invalidate() }
        }
    }
    private var pendingSubject = CGPoint(x: 0.5, y: 0.5)

    private func unlock() {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        if d.hasTorch { d.torchMode = .off }
        if d.isFocusModeSupported(.continuousAutoFocus) { d.focusMode = .continuousAutoFocus }
        if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
        if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
        d.unlockForConfiguration()
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        queue.async { self.unlock() }
        let subj = pendingSubject
        DispatchQueue.main.async {
            self.recording = false
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if FileManager.default.fileExists(atPath: url.path) { self.onSweep?(url, subj) }
        }
    }

    private var zoomShown: CGFloat = 1

    /// 1× / 2× as on the Camera app. On the dual-wide virtual camera, factor 1 is the ultra wide,
    /// so 1× is its switch-over factor.
    func setZoom(_ z: CGFloat) {
        zoom = z; zoomShown = z
        queue.async { self.applyZoom(z) }
    }

    private func applyZoom(_ z: CGFloat) {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        let base = d.isVirtualDevice ? CGFloat(truncating: d.virtualDeviceSwitchOverVideoZoomFactors.first ?? 1) : 1
        d.videoZoomFactor = min(d.activeFormat.videoMaxZoomFactor, max(d.minAvailableVideoZoomFactor, base * z))
        d.unlockForConfiguration()
    }

    private func shoot() {
        recording = true
        let subj = subject
        let flash = light
        queue.async {
            let s = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
            if self.photo.isDepthDataDeliveryEnabled {
                s.isDepthDataDeliveryEnabled = true
                s.embedsDepthDataInPhoto = true
                s.isDepthDataFiltered = true
                if self.photo.isPortraitEffectsMatteDeliveryEnabled {
                    s.isPortraitEffectsMatteDeliveryEnabled = true
                    s.embedsPortraitEffectsMatteInPhoto = true
                }
            }
            if flash, self.photo.supportedFlashModes.contains(.on) { s.flashMode = .on }
            s.photoQualityPrioritization = .balanced
            self.pendingSubject = subj
            if let c = self.photo.connection(with: .video), c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            self.photo.capturePhoto(with: s, delegate: self)
        }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto p: AVCapturePhoto, error: Error?) {
        let data = p.fileDataRepresentation()
        let subj = pendingSubject
        DispatchQueue.main.async {
            self.recording = false
            if let data { self.onPhoto?(data, subj) }
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let camera: CameraModel

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = camera.session
        v.previewLayer.videoGravity = .resizeAspectFill
        v.backgroundColor = .black
        camera.previewLayer = v.previewLayer
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {
        if let c = uiView.previewLayer.connection, c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
    }
}
