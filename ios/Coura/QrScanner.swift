import SwiftUI
import AVFoundation
import PhotosUI

// The QR scanner, as Android's QrScannerScreen: black screen, the camera in a rounded square with
// blue corners, "Place the QR code inside the frame", the torch top right, back top left, and
// "Scan from your photos" at the bottom.
struct QrScannerView: View {
    let onResult: (String) -> Void
    let onDismiss: () -> Void
    @State private var allowed: Bool? = nil
    @State private var torch = false
    @State private var pick: PhotosPickerItem?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { geo in
                let side = geo.size.width * 0.8
                ZStack {
                    if allowed == true {
                        CameraScanner(torch: torch, onCode: onResult)
                            .frame(width: side, height: side)
                            .clipShape(RoundedRectangle(cornerRadius: 16))
                        ScanCorners().frame(width: side, height: side)
                        Text("Place the QR code inside the frame").font(roboto(14, .medium)).foregroundStyle(.white)
                            .offset(y: 130)
                    } else if allowed == false {
                        Text("Camera permission required").font(roboto(15)).foregroundStyle(.white)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            VStack {
                HStack {
                    Button(action: onDismiss) {
                        Image(systemName: "arrow.left").font(.system(size: 20, weight: .medium)).foregroundStyle(.white)
                            .frame(width: 48, height: 48)
                    }
                    .accessibilityIdentifier("scannerBack")
                    Spacer()
                    if AVCaptureDevice.default(for: .video)?.hasTorch == true {
                        Button { torch.toggle() } label: {
                            Image(torch ? "coura_flash" : "coura_flash_off").renderingMode(.template).resizable()
                                .frame(width: 24, height: 24).foregroundStyle(torch ? Palette.accentBlue : .white)
                                .frame(width: 48, height: 48)
                        }
                    }
                }
                .padding(8)
                Spacer()
                PhotosPicker(selection: $pick, matching: .images) {
                    HStack(spacing: 8) {
                        Image("coura_image").renderingMode(.template).resizable().frame(width: 18, height: 18)
                        Text("Scan from your photos").font(roboto(15, .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22).padding(.vertical, 13)
                    .background(Capsule().fill(Color(hex: 0x1a73c8)))
                }
                .padding(.bottom, 40)
            }
        }
        .task {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: allowed = true
            case .notDetermined: allowed = await AVCaptureDevice.requestAccess(for: .video)
            default: allowed = false
            }
        }
        .onChange(of: pick) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self), let image = CIImage(data: data) else {
                    Toast.shared.show("No QR code found in this image"); return
                }
                let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
                let found = (detector?.features(in: image) as? [CIQRCodeFeature])?.compactMap { $0.messageString?.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
                if let found { torch = false; onResult(found) } else { Toast.shared.show("No QR code found in this image") }
            }
        }
    }
}

private struct ScanCorners: View {
    var body: some View {
        Canvas { ctx, size in
            let s: CGFloat = 28, w = size.width, h = size.height
            var p = Path()
            p.move(to: CGPoint(x: 0, y: s)); p.addLine(to: .zero); p.addLine(to: CGPoint(x: s, y: 0))
            p.move(to: CGPoint(x: w - s, y: 0)); p.addLine(to: CGPoint(x: w, y: 0)); p.addLine(to: CGPoint(x: w, y: s))
            p.move(to: CGPoint(x: 0, y: h - s)); p.addLine(to: CGPoint(x: 0, y: h)); p.addLine(to: CGPoint(x: s, y: h))
            p.move(to: CGPoint(x: w, y: h - s)); p.addLine(to: CGPoint(x: w, y: h)); p.addLine(to: CGPoint(x: w - s, y: h))
            ctx.stroke(p, with: .color(Palette.accentBlue), lineWidth: 4)
        }
    }
}

// The camera, reading QR codes; the first one read ends it.
private struct CameraScanner: UIViewRepresentable {
    let torch: Bool
    let onCode: (String) -> Void

    final class Preview: UIView, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        var onCode: (String) -> Void = { _ in }
        private var done = false
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        func start() {
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            (layer as? AVCaptureVideoPreviewLayer)?.session = session
            (layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let raw = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue?.trimmingCharacters(in: .whitespaces),
                  !raw.isEmpty else { return }
            done = true
            session.stopRunning()
            onCode(raw)
        }
    }

    func makeUIView(context: Context) -> Preview {
        let v = Preview()
        v.onCode = onCode
        v.start()
        return v
    }

    func updateUIView(_ v: Preview, context: Context) {
        guard let device = AVCaptureDevice.default(for: .video), device.hasTorch, (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = torch ? .on : .off
        device.unlockForConfiguration()
    }

    static func dismantleUIView(_ v: Preview, coordinator: ()) { v.session.stopRunning() }
}

// The white card holding a QR code, with "Scan" under it (Android ScanQrCard).
struct ScanQrCard<Content: View>: View {
    let qrSize: CGFloat
    var enabled = true
    let onScan: () -> Void
    @ViewBuilder let qr: Content
    var body: some View {
        VStack(spacing: 0) {
            qr.frame(width: qrSize, height: qrSize).contentShape(Rectangle()).onTapGesture { if enabled { onScan() } }
            HStack(spacing: 6) {
                Image(systemName: "qrcode.viewfinder").font(.system(size: 15))
                Text("Scan").font(roboto(13, .medium))
            }
            .foregroundStyle(Color(hex: 0x6B7280))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { if enabled { onScan() } }
            .padding(.top, 2)
        }
        .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 2)
        .background(RoundedRectangle(cornerRadius: 16).fill(.white))
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 24).fill(.white).shadow(color: Color(hex: 0x000000, alpha: 0.2), radius: 10))
    }
}

// A QR code with COURA's logo in its middle (Android QRCodeView).
struct LogoQr: View {
    let text: String
    var logo: CGFloat = 32
    var body: some View {
        ZStack {
            QrCodeImage(text: text)
            ZStack {
                Circle().fill(.white)
                if let img = UIImage(named: "coura_logo.webp") { Image(uiImage: img).resizable().scaledToFill().scaleEffect(1.3) }
            }
            .frame(width: logo, height: logo).clipShape(Circle())
        }
    }
}
