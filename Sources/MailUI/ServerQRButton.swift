#if os(iOS)
import AVFoundation
import MailCore
import SwiftUI
import VisionKit

/// Scanning only fills the address field. The sign-in button stays a separate action.
public struct ServerQRButton: View {
    private let select: (String) -> Void
    @State private var scanning = false
    @State private var problem: String?

    public init(select: @escaping (String) -> Void) { self.select = select }

    public var body: some View {
        if DataScannerViewController.isSupported {
            Button {
                Task {
                    guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable else {
                        problem = "Allow camera access in Settings or enter the address manually."
                        return
                    }
                    scanning = true
                }
            } label: {
                Label("Scan server QR code", systemImage: "qrcode.viewfinder")
            }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    ServerScanner { value in
                        scanning = false
                        if let value, let origin = SessionAddress.scannedOrigin(value) {
                            problem = nil
                            select(origin)
                        } else {
                            problem = "Scan the code under My account → Apps or enter the server address manually."
                        }
                    }
                    .navigationTitle("Scan server address")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { scanning = false } }
                    }
                }
            }
            if let problem { Text(problem).font(.callout).foregroundStyle(.secondary) }
        }
    }
}

private struct ServerScanner: UIViewControllerRepresentable {
    let finish: (String?) -> Void

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var finish: ((String?) -> Void)?

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let code) in addedItems {
                scanner.stopScanning()
                finish?(code.payloadStringValue)
                finish = nil
                break
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish?(nil)
            finish = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], recognizesMultipleItems: false)
        let delegate = context.coordinator
        delegate.finish = finish
        scanner.delegate = delegate
        Task { @MainActor [weak scanner] in
            guard let scanner, delegate.finish != nil else { return }
            do { try scanner.startScanning() }
            catch { delegate.finish?(nil); delegate.finish = nil }
        }
        return scanner
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.finish = nil
        controller.stopScanning()
    }
}
#endif
