import MoonlightCore
import SwiftUI

/// The PIN, in a sheet over the window.
///
/// The host holds the connection open until the PIN is entered on its side, so
/// this sheet can be up for a minute or more while the user walks to another
/// machine. It says so rather than looking hung.
struct PairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: AppModel
    let attempt: PairingAttempt

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                switch attempt.phase {
                case .waiting:
                    waiting
                case .failed(let message):
                    failed(message)
                }
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)

            Divider()

            HStack {
                if case .failed = attempt.phase {
                    Button("Try again") {
                        guard let host = model.allHosts.first(where: { $0.id == attempt.hostID }) else { return }
                        model.startPairing(with: host)
                    }
                    .keyboardShortcut(.defaultAction)
                }
                Spacer()
                Button(closeTitle) {
                    model.cancelPairing()
                    // Clearing an item-bound sheet's model value makes it look
                    // gone, but on macOS it can leave the presentation
                    // coordinator holding the old sheet. Dismiss the actual
                    // presentation too, so either Pair entry point can open it
                    // again.
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: 420)
    }

    private var closeTitle: String {
        if case .failed = attempt.phase { "Close" } else { "Cancel" }
    }

    private var waiting: some View {
        Group {
            Text("Pair with \(attempt.hostName)")
                .font(.system(size: 16, weight: .semibold))

            Text(attempt.pin)
                .font(.system(size: 58, weight: .bold, design: .monospaced))
                .tracking(6)
                .textSelection(.enabled)
                .accessibilityLabel("PIN \(attempt.pin.map(String.init).joined(separator: " "))")

            Text("Type this into Caracal on the host. Serval waits here until the host answers.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 330)

            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Waiting for the host")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func failed(_ message: String) -> some View {
        Group {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26))
                .foregroundStyle(.servalWarning)
            Text("Pairing with \(attempt.hostName) did not finish")
                .font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 340)
        }
    }
}

/// Manual entry: a name, an IPv4 address, or an IPv6 address. Caracal uses a
/// fixed API port. The same sheet carries the Jumpstart option: pairing by writing a signed
/// file to a USB drive instead of typing a PIN.
struct AddHostSheet: View {
    @Bindable var model: AppModel
    let dismiss: () -> Void

    @State private var input = ""
    @State private var error: String?
    @State private var jumpstartBusy = false
    /// Adding asks the address for its serverinfo before creating anything, so
    /// the button can be busy for the three-second interactive timeout on a
    /// dead address.
    @State private var addBusy = false

    var body: some View {
        Group {
            if let attempt = model.jumpstartAttempt {
                JumpstartProgressView(model: model, attempt: attempt, dismiss: { dismiss() })
            } else {
                entry
            }
        }
        .onDisappear { model.endJumpstart() }
    }

    private var entry: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Add a host")
                    .font(.system(size: 16, weight: .semibold))

                TextField("gamepc, 192.168.1.43, or fe80::1", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 340)
                    .onSubmit(add)

                if let error {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.servalWarning)
                        .frame(width: 340, alignment: .leading)
                } else {
                    Text("Use this for a host on another subnet, or one Bonjour cannot see.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 340, alignment: .leading)
                }

                Divider()
                    .frame(width: 340)

                Text("Jumpstart pairs over a USB drive instead: Serval writes one signed file, jumpstart.txt, to a drive you pick, and the host pairs itself the moment you plug that drive into it. No PIN, nothing typed on the PC. The drive isn't erased; one file is added and nothing else is touched. Caracal hosts only, on an exFAT or FAT32 drive.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 340, alignment: .leading)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 22)

            Divider()

            HStack {
                Button("Jumpstart", action: jumpstart)
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || jumpstartBusy)
                if jumpstartBusy || addBusy {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add", action: add)
                    .keyboardShortcut(.defaultAction)
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || addBusy)
            }
            .padding(12)
        }
    }

    private func add() {
        guard !addBusy else { return }
        addBusy = true
        Task {
            let outcome = await model.addHost(input: input)
            addBusy = false
            switch outcome {
            case .rejected(let message):
                error = message
            case .readyToPair(let host):
                // Cancel can close the sheet while the address is still being
                // checked. Queueing then would leave a pairing waiting for the
                // next add sheet's dismissal to open it.
                guard model.addHostPresented else { return }
                // Straight into the PIN dialog. Queue the host, dismiss this
                // sheet, and the add sheet's onDismiss opens the PIN sheet
                // once this one is gone.
                model.pendingPairHostID = host.id
                dismiss()
            }
        }
    }

    private func jumpstart() {
        jumpstartBusy = true
        Task {
            let failure = await model.beginJumpstart(input: input)
            jumpstartBusy = false
            if let failure {
                error = failure
            }
        }
    }
}

/// The two stages after jumpstart.txt is written: waiting while the drive is
/// carried to the host, then the delete offer once the host has paired. The
/// sheet stays up the whole walk, like the PIN sheet does; closing it stops
/// the watching, not the pairing.
private struct JumpstartProgressView: View {
    @Bindable var model: AppModel
    let attempt: JumpstartAttempt
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                switch attempt.phase {
                case .waiting:
                    waiting
                case .paired:
                    paired
                case .refused(let text):
                    refused(text)
                }
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)

            Divider()

            HStack {
                switch attempt.phase {
                case .waiting:
                    // Leading, because ejecting comes before carrying the
                    // drive anywhere, and the button reads as the next step.
                    if attempt.driveURL != nil {
                        Button(attempt.driveEjected ? "Ejected" : "Eject") {
                            Task { await model.ejectJumpstartDrive() }
                        }
                        .disabled(attempt.driveEjected)
                    }
                    Spacer()
                    Button("Stop") {
                        model.endJumpstart()
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                case .refused:
                    Spacer()
                    Button("Done") {
                        model.endJumpstart()
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                case .paired:
                    Spacer()
                    Button("Done") {
                        model.endJumpstart()
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(12)
        }
        .frame(width: 420)
    }

    private var waiting: some View {
        Group {
            Text("Carry the drive to \(attempt.hostName)")
                .font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center)

            Text("jumpstart.txt is on the drive. Eject it, then plug it into the host PC; Caracal pairs within seconds of seeing the file, and Serval notices here on its own. The file expires 120 minutes after it was issued and pairs only this Mac.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 340)

            if let failure = attempt.ejectFailure {
                Text(failure)
                    .font(.system(size: 11))
                    .foregroundStyle(.servalWarning)
                    .multilineTextAlignment(.center)
                    .frame(width: 340)
            } else if attempt.driveEjected, let drive = attempt.driveName {
                Text("\(drive) is ejected. Unplug it and take it over.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Waiting for the host to pair")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The host read the file and said no. Shown in place of the spinner, so
    /// the drive being refused ends the wait rather than extending it.
    private func refused(_ text: String) -> some View {
        Group {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 26))
                .foregroundStyle(.servalWarning)
            Text("\(attempt.hostName) refused the file")
                .font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center)

            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 340)
        }
    }

    private var paired: some View {
        Group {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 26))
                .foregroundStyle(.servalReady)
            Text("Paired with \(attempt.hostName)")
                .font(.system(size: 16, weight: .semibold))
                .multilineTextAlignment(.center)

            Text("The host deleted jumpstart.txt from the drive once it had read it, so there's nothing to tidy up. If the drive was write-protected the file may still be there; it's spent either way and can't pair anything again.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(width: 340)
        }
    }
}
