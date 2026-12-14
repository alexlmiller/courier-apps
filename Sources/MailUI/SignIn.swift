import AuthenticationServices
import MailCore
import SwiftUI

/// Adds an account (design.md "Accounts"): an address, then the server's own sign-in page in a system web
/// session, which hands this device its own grant. A pasted app token is the fallback.
public struct SignInView: View {
    @Environment(AppState.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuth
    @State private var address = ""
    @State private var token = ""
    @State private var useToken = false
    @State private var showAccess = false
    @State private var accessClientId = ""
    @State private var accessClientSecret = ""
    private enum Step { case signingIn, connecting }
    @State private var step: Step?
    @State private var error: String?
    /// After an account is added, or an existing one signed in again in place (the account count stays the same).
    private let added: () -> Void
    /// Closes the form unchanged; nil where there is nothing to go back to (no account yet).
    private let cancel: (() -> Void)?

    public init(added: @escaping () -> Void = {}, cancel: (() -> Void)? = nil) {
        self.added = added
        self.cancel = cancel
    }

    public var body: some View {
        ViewThatFits(in: .vertical) {
            form
            ScrollView { form }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Add Account").font(.title2.weight(.semibold))
                Spacer()
                if let cancel {
                    Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                }
            }
            Group {
                if step == .connecting {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Connecting this device. This can take a few seconds.")
                    }
                } else if useToken {
                    Text("Use the client hostname and a JMAP app password from My account → App permissions. App passwords sync mail only.")
                } else {
                    Text("Get the server address from My account → Apps. Sign in with your own login and passkey. Shared inboxes appear automatically.")
                }
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("Server address", text: $address, prompt: Text("mail.example.com"))
                .accessibilityLabel("Server address")
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            #if os(iOS)
            if !useToken {
                ServerQRButton { origin in
                    address = origin
                    token = ""
                    accessClientId = ""
                    accessClientSecret = ""
                    error = nil
                }
            }
            #endif
            if useToken {
                SecureField("App password or token", text: $token).textFieldStyle(.roundedBorder)
            }
            if let error { Text(error).foregroundStyle(Theme.danger).font(.callout) }
            if let e = app.loadError { Text(e).foregroundStyle(Theme.danger).font(.callout) }
            HStack {
                Button(useToken ? "Use the Browser" : "Use an App Password") { useToken.toggle(); error = nil; token = "" }
                    .buttonStyle(.borderless)
                    .font(.callout)
                Spacer()
                Button(step != nil ? "Signing In…" : (useToken ? "Add" : "Sign In")) { useToken ? addWithToken() : signIn() }
                    .buttonStyle(PrimaryButtonStyle())
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              (useToken && token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
            DisclosureGroup("Advanced", isExpanded: $showAccess) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Only enter a Cloudflare Access token if your server admin gave you one.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    TextField("CF-Access-Client-Id", text: $accessClientId)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                    SecureField("CF-Access-Client-Secret", text: $accessClientSecret)
                        .textFieldStyle(.roundedBorder)
                }
                .padding(.top, 6)
            }
            .font(.callout)
            if !app.models.contains(where: { $0.id == AppState.sampleAccountId }) {
                Button {
                    error = nil
                    Task {
                        do {
                            try await app.openSampleMail()
                            added()
                        } catch {
                            self.error = "Couldn’t open sample mail. \(error.localizedDescription)"
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "tray.full.fill").font(.title2).foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Try sample mail and calendar").font(.headline)
                            Text(app.composer == nil
                                 ? "Explore offline. Edits stay on this device. Sending is off."
                                 : "Close your draft before opening sample mail.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        if app.openingSample {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "chevron.right").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    .background(Theme.focus, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .disabled(app.composer != nil || app.removing.contains(AppState.sampleAccountId))
            }
        }
        .disabled(step != nil || app.openingSample)
        .padding(30)
        .frame(maxWidth: 460)
    }

    private var enteredAccess: AccessCredential? {
        let cand = AccessCredential(clientId: accessClientId, clientSecret: accessClientSecret)
        return cand.isConfigured ? cand : nil
    }

    private func signIn() {
        step = .signingIn
        error = nil
        Task {
            defer { step = nil }
            do {
                try await app.signIn(address, access: enteredAccess) { url in
                    let callback = try await webAuth.authenticate(using: url, callbackURLScheme: OAuth.callbackScheme, preferredBrowserSession: .ephemeral)
                    step = .connecting
                    return callback
                }
                added()
            } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
                // Closed by the user: nothing to say.
            } catch {
                self.error = Self.describe(error)
            }
        }
    }

    private func addWithToken() {
        step = .signingIn
        error = nil
        Task {
            defer { step = nil }
            do {
                try await app.add(
                    sessionURL: try SessionAddress.resolve(address),
                    token: token.trimmingCharacters(in: .whitespacesAndNewlines),
                    access: enteredAccess
                )
                added()
            } catch {
                self.error = Self.describe(error)
            }
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case OAuth.Failure.unsupported(let why): "Browser sign-in is unavailable (\(why)). Check the address or use a JMAP app password on the client hostname."
        case OAuth.Failure.denied(let why): "Sign-in was refused: \(why)."
        case OAuth.Failure.badCallback: "The sign-in page sent back something courier didn't ask for. Try again."
        case JMAPError.unauthorized: "The server didn't accept that sign-in."
        case OAuth.Failure.otherAccount(let who): "That signed in as \(who), whose mail on the server is not this account's."
        default: "Could not sign in: \(error.localizedDescription)"
        }
    }
}

/// Signs an expired account in again in place, keeping its local mail and unsent work.
public struct SignInAgainButton: View {
    @Environment(AppState.self) private var app
    @Environment(\.webAuthenticationSession) private var webAuth
    let model: AccountModel
    @State private var busy = false
    @State private var enteringPassword = false
    @State private var password = ""

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Button(busy ? "Signing In…" : "Sign In Again") {
            if model.record.usesAppPassword {
                enteringPassword = true
                return
            }
            busy = true
            Task {
                defer { busy = false }
                do {
                    try await app.signInAgain(model) { url in
                        try await webAuth.authenticate(using: url, callbackURLScheme: OAuth.callbackScheme, preferredBrowserSession: .ephemeral)
                    }
                } catch let e as ASWebAuthenticationSessionError where e.code == .canceledLogin {
                } catch OAuth.Failure.otherAccount(let who) {
                    model.lastError = who.lowercased() == model.record.username.lowercased()
                        ? "That sign-in reaches another account on the server than this one's mail."
                        : "That sign-in is for \(who), not \(model.record.username)."
                } catch {
                    model.lastError = SignInView.describe(error)
                }
            }
        }
        .buttonStyle(.borderless)
        .disabled(busy)
        .alert("Sign in as \(model.record.username)", isPresented: $enteringPassword) {
            SecureField("App password", text: $password)
            Button("Cancel", role: .cancel) { password = "" }
            Button("Sign In") {
                let value = password
                password = ""
                busy = true
                Task {
                    defer { busy = false }
                    do { try await app.replacePassword(value, for: model) }
                    catch { model.lastError = SignInView.describe(error) }
                }
            }
            .disabled(password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Enter a JMAP app password for \(model.record.sessionURL.host() ?? "your server").")
        }
    }
}

/// An account's signed-in devices (cf-mail-server's grants), with Sign Out for each.
public struct DevicesView: View {
    let model: AccountModel
    @State private var devices: [DeviceGrant] = []
    @State private var mine: String?
    @State private var error: String?
    @State private var loaded = false
    @State private var signingOut: DeviceGrant?

    public init(model: AccountModel) { self.model = model }

    public var body: some View {
        Group {
            if let error {
                SettingsProblem(error) { Task { await load() } }
            } else if !loaded {
                ProgressView().frame(maxWidth: .infinity)
            } else if devices.isEmpty {
                Text("No devices signed in with the browser").foregroundStyle(Theme.secondary)
            } else {
                ForEach(devices) { d in
                    HStack {
                        VStack(alignment: .leading) {
                            HStack(spacing: 6) {
                                Text(d.clientName ?? d.clientId)
                                if d.clientId == mine { Text("This device").foregroundStyle(.secondary) }
                            }
                            Text("Signed in \(Self.date(d.createdAt))").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if d.clientId != mine {
                            Button("Sign Out…") { signingOut = d }
                        }
                    }
                }
            }
        }
        .task { await load() }
        .confirmationDialog("Sign out \(signingOut?.clientName ?? "this device")?", isPresented: Binding(
            get: { signingOut != nil }, set: { if !$0 { signingOut = nil } }), titleVisibility: .visible, presenting: signingOut) { d in
            Button("Sign Out", role: .destructive) { signOut(d) }
        } message: { _ in
            Text("It has to sign in again to get mail.")
        }
    }

    private func load() async {
        do {
            devices = try await model.context.devices()
            mine = await model.context.thisDeviceClientId()
            error = nil
        } catch {
            self.error = "Couldn’t read the signed-in devices. \(AccountModel.describe(error))"
        }
        loaded = true
    }

    private func signOut(_ d: DeviceGrant) {
        Task {
            do {
                try await model.context.signOut(device: d.grantId)
                await load()
            } catch {
                // The list reload would clear the error, so it shows the failure instead.
                self.error = "Couldn’t sign that device out. \(AccountModel.describe(error))"
            }
        }
    }

    static func date(_ iso: String) -> String {
        (try? Date(iso, strategy: .iso8601))?.formatted(date: .abbreviated, time: .omitted) ?? iso
    }
}

/// The Mac's Settings window and the iPhone's accounts sheet share this list: add, remove, and each account's
/// devices.
public struct AccountsList: View {
    @Environment(AppState.self) private var app
    @State private var adding = false
    @State private var removing: AccountModel?

    public init() {}

    public var body: some View {
        Form {
            if let e = app.loadError {
                Section { Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger) }
            }
            ForEach(app.unopened, id: \.record.id) { u in
                Section(u.record.name) {
                    SettingsProblem("Couldn’t open this account. \(u.reason)") { Task { await app.retryOpen(u.record.id) } }
                }
            }
            ForEach(app.loginModels) { m in
                Section(m.record.name) {
                    // Sample mail and a `--profile` run have no server; the profile's folder is the bench's to delete.
                    if !AppState.isSample(m.id) {
                        LabeledContent("Server", value: m.record.sessionURL.host() ?? "")
                        ForEach(app.stackTargets(for: m)) { share in
                            LabeledContent("Shared inbox", value: share.record.name)
                        }
                        if m.record.usesAppPassword {
                            Text("Mail only. Manage app passwords in My account → App permissions.").foregroundStyle(.secondary)
                        } else {
                            DevicesView(model: m)
                        }
                    }
                    if m.id != AppState.profileAccountId {
                        Button("Remove Account…", role: .destructive) { removing = m }
                    }
                }
            }
            Button { adding = true } label: { Label("Add Account", systemImage: "plus") }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $adding) { SignInView(added: { adding = false }, cancel: { adding = false }) }
        .confirmationDialog("Remove \(removing?.record.name ?? "")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { m in
            // `presenting`: the dialog clears `removing` before the button runs.
            Button("Remove Account", role: .destructive) { Task { await app.remove(m.id) } }
        } message: { account in
            if account.id == AppState.sampleAccountId {
                Text("This deletes the sample mail, calendars and drafts on this device.")
            } else {
                Text("This \(Device.name) is signed out and its local mail and drafts, including shared mailboxes, are deleted. The mail stays on the server.")
            }
        }
    }
}
