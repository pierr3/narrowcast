import SwiftUI
import CoreImage.CIFilterBuiltins

// The QR half of server sharing. Renders one server as a code the other
// device's camera can read, and says plainly what is inside it.
//
// The code is generated in memory every time the sheet opens and is never
// written to disk, added to the photo library, or offered as copyable text.
// That is the point: when the password rides along, the code IS the
// credential, and the difference between a code on a screen and a link in a
// message thread is whether it outlives the moment it was shown.
struct ShareServerView: View {
    let server: Server
    let password: String?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    code
                    VStack(spacing: 4) {
                        Text(server.name).font(.headline)
                        Text(server.hostPort)
                            .font(.subheadline.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    disclosure
                }
                .frame(maxWidth: .infinity)
                .padding()
            }
            .navigationTitle("Share Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var code: some View {
        if let image = qrImage {
            Image(uiImage: image)
                // Nearest-neighbour: a QR is squares, and smoothing them
                // costs a scanner the sharp edges it looks for.
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 260)
                .padding(16)
                // Always light, whatever the app's appearance. A code
                // rendered dark-on-dark reads as a black square.
                .background(.white, in: .rect(cornerRadius: 16))
        } else {
            Label("Could not build a code for this server", systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var disclosure: some View {
        if sharedPassword != nil {
            Label {
                Text("This code contains the password. Anyone who photographs it can connect to your radio.")
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .font(.footnote)
            .foregroundStyle(.orange)
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground), in: .rect(cornerRadius: 12))
        } else if server.requiresPassword {
            Text("No password is stored for this server, so the code carries none. The other device will ask for one.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var sharedPassword: String? {
        guard let password, !password.isEmpty else { return nil }
        return password
    }

    private var qrImage: UIImage? {
        let link = ServerLink.url(for: ServerLink.Payload(server: server, password: sharedPassword))
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(link.absoluteString.utf8)
        // Medium correction: a phone screen held still is a clean target, and
        // the lower overhead keeps the modules large enough to read across a
        // table.
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cgImage = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
