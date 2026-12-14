import AuthenticationServices
import Foundation
import MailCore
import SwiftUI

/// Manages this device's Cloudflare Access Service Token (`CF-Access-Client-Id` / `CF-Access-Client-Secret`)
/// stored alongside the account's OAuth grant in the shared device Keychain (`$TEAM.net.alexmiller.courier`),
/// allowing Mac, iPhone, and `CourierNotifications.appex` to pass Cloudflare Access without WARP.
public struct AccessSettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuth
    let model: AccountModel
    @State private var clientId = ""
    @State private var clientSecret = ""
    @State private var configured = false
    @State private var showManual = false
    @State private var busy = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var confirmingClear = false

    public init(model: AccountModel) {
        self.model = model
    }

    public var body: some View {
        Form {
            Section {
                LabeledContent("Service token") {
                    HStack(spacing: 6) {
                        Image(systemName: configured ? "lock.shield.fill" : "lock.open")
                        Text(configured ? "On this device" : "None")
                    }
                    .foregroundStyle(configured ? Theme.good : Theme.secondary)
                }
                Button(busy ? "Getting a Token…" : (configured ? "Get a New Token" : "Get a Token")) { autoProvision() }
                    .disabled(busy)
                Button("Test Connection") { testConnection() }
                    .disabled(busy)
            }

            if configured {
                Section {
                    Button("Remove Token…", role: .destructive) { confirmingClear = true }
                        .disabled(busy)
                }
            }

            Section {
                Button {
                    withAnimation(.snappy(duration: 0.2)) { showManual.toggle() }
                } label: {
                    HStack {
                        Text("Enter a Token")
                            .foregroundStyle(Theme.ink)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.secondary)
                            .rotationEffect(.degrees(showManual ? 90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showManual {
                    SettingsTextField("Client ID", example: "CF-Access-Client-Id", text: $clientId, monospaced: true)
                    SettingsField("Client Secret") {
                        SecureField("Client Secret", text: $clientSecret, prompt: Text("CF-Access-Client-Secret"))
                            .font(.system(.callout, design: .monospaced))
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    Button("Save Manual Token") { saveManual() }
                        .disabled(busy || !AccessCredential(clientId: clientId, clientSecret: clientSecret).isConfigured)
                }
            }

            if let statusMessage {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.good)
                        Text(statusMessage)
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout)
                }
            }
            if let errorMessage {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Theme.danger)
                        Text(errorMessage)
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.callout)
                }
            }
        }
        .formStyle(.grouped)
        .task(id: model.id) { await load() }
        .confirmationDialog("Remove this device’s Access token?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("Remove Token", role: .destructive) { clear() }
        } message: {
            Text("This device can’t reach the server through Cloudflare Access until it gets a new one.")
        }
    }

    private func load() async {
        let current = await model.context.accessCredential()
        clientId = current?.clientId ?? ""
        clientSecret = current?.clientSecret ?? ""
        configured = current?.isConfigured == true
    }

    private func autoProvision() {
        busy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                let cred = try await model.context.provisionAccessToken()
                clientId = cred.clientId
                clientSecret = cred.clientSecret
                configured = true
                statusMessage = "Token saved"
            } catch JMAPError.unauthorized {
                // Behind Cloudflare Access without a valid Service Token yet: fall back to browser /enroll.
                do {
                    try await app.signInAgain(model) { url in
                        try await webAuth.authenticate(using: url, callbackURLScheme: OAuth.callbackScheme, preferredBrowserSession: .ephemeral)
                    }
                    await load()
                    statusMessage = "Token saved"
                } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
                    statusMessage = nil
                } catch {
                    errorMessage = "Couldn’t sign in to get a token. \(AccountModel.describe(error))"
                }
            } catch {
                errorMessage = "Couldn’t get a token. \(AccountModel.describe(error))"
            }
        }
    }

    private func saveManual() {
        let cred = AccessCredential(clientId: clientId, clientSecret: clientSecret)
        guard cred.isConfigured else { return }
        busy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                try await model.context.setAccessCredential(cred)
                configured = true
                statusMessage = "Token saved"
            } catch {
                errorMessage = "Couldn’t save the token. \(AccountModel.describe(error))"
            }
        }
    }

    private func clear() {
        busy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                try await model.context.setAccessCredential(nil)
                clientId = ""
                clientSecret = ""
                configured = false
                statusMessage = "Token removed"
            } catch {
                errorMessage = "Couldn’t remove the token. \(AccountModel.describe(error))"
            }
        }
    }

    private func testConnection() {
        busy = true
        statusMessage = nil
        errorMessage = nil
        Task {
            defer { busy = false }
            do {
                let user = try await model.context.verifySessionReachable()
                statusMessage = "Connected as \(user)."
            } catch {
                errorMessage = "Couldn’t connect. \(AccountModel.describe(error))"
            }
        }
    }
}
