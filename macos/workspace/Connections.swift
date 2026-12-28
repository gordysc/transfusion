import SwiftUI

private let quickProviders = [
    ("sftp", "SFTP", "server.rack"), ("s3", "S3", "cylinder"), ("https", "WebDAV", "network")
]

private let moreProviders = [
    ("File servers", [
        ("ftp", "FTP"), ("ftps", "FTPS · explicit"), ("ftpsi", "FTPS · implicit"),
        ("http", "WebDAV · HTTP")
    ]),
    ("Cloud drives", [
        ("box", "Box"), ("dropbox", "Dropbox"), ("gdrive", "Google Drive"),
        ("onedrive", "OneDrive"), ("business", "OneDrive for Business")
    ]),
    ("Object storage", [
        ("azure", "Azure Blob"), ("b2", "Backblaze B2"), ("r2", "Cloudflare R2"),
        ("spaces", "DigitalOcean Spaces"), ("dreamobjects", "DreamObjects"), ("minio", "MinIO"),
        ("swift", "OpenStack Swift"), ("rackspace", "Rackspace Cloud Files"),
        ("rustfs", "RustFS"), ("wasabi", "Wasabi")
    ])
]

private struct ProviderPicker: View {
    @Binding var kind: String

    var body: some View {
        let selected = moreProviders.flatMap { $0.1 }.first { $0.0 == kind }
        HStack(spacing: 8) {
            ForEach(quickProviders, id: \.0) { key, label, icon in
                Button { kind = key } label: {
                    Label(label, systemImage: icon).fixedSize().frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(kind == key ? red : .gray.opacity(0.25))
                .accessibilityAddTraits(kind == key ? .isSelected : [])
                .help(key == "s3" ? "Amazon S3" : key == "https" ? "WebDAV over HTTPS" : label)
            }
            Menu(selected?.1 ?? "More") {
                ForEach(moreProviders, id: \.0) { group, providers in
                    Section(group) {
                        ForEach(providers, id: \.0) { key, label in
                            Button { kind = key } label: {
                                if kind == key { Label(label, systemImage: "checkmark") }
                                else { Text(label) }
                            }
                        }
                    }
                }
            }
            .fixedSize()
            .tint(selected == nil ? .primary : red)
        }
        .controlSize(.large)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Provider")
    }
}

struct ConnectionDraft {
    var kind = "sftp"
    var name = ""
    var host = ""
    var user = ""
    var password = false
    var identity = ""
    var known = ""
    var profile = ""
    var region = ""
    var endpoint = ""
    var account = ""
    var project = ""

    init(_ item: Saved? = nil) {
        guard let item else { return }
        kind = item.kind
        name = item.name ?? ""
        host = item.host
        user = item.username
        password = item.password_mode
        identity = item.identity
        known = item.known_hosts
        profile = item.profile ?? ""
        region = item.aws_region ?? ""
        endpoint = item.endpoint_url ?? ""
        account = item.account ?? ""
        project = item.project ?? ""
    }

    var drive: Bool { ["dropbox", "gdrive", "onedrive", "business", "box"].contains(kind) }
    var classic: Bool { classicSchemes.contains(kind) }
    var storage: Bool { !classic && kind != "sftp" }
    var custom: Bool { ["s3", "minio", "rustfs"].contains(kind) }
    var openStack: Bool { ["swift", "rackspace"].contains(kind) }
    var server: Saved {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Saved(name: title.isEmpty ? nil : title, scheme: classic ? kind : "", host: host.trimmingCharacters(in: .whitespaces),
              username: storage ? "" : user, identity: kind == "sftp" && !password ? identity : "",
              known_hosts: kind == "sftp" ? known : "", password_mode: classic ? !user.isEmpty : !storage && password,
              s3: storage, provider: storage && kind != "s3" ? kind : "", account: kind == "r2" ? account : "",
              project: openStack ? project : "", profile: storage && !drive ? profile : "",
              aws_region: storage && !drive ? region : "", endpoint_url: custom ? endpoint : "")
    }

    func updating(_ original: Saved, in servers: [Saved]) throws -> [Saved] {
        guard let index = servers.firstIndex(of: original) else { throw Problem("Saved server changed.") }
        let item = server
        guard !servers.indices.contains(where: { $0 != index && servers[$0] == item })
        else { throw Problem("That server is already saved.") }
        var updated = servers
        updated[index] = item
        return updated
    }
}

struct ConnectionForm: View {
    @ObservedObject var desk: Desk
    let pane: PaneModel
    let close: (() -> Void)?
    let original: Saved?
    @State private var draft: ConnectionDraft
    @State private var error = ""

    init(desk: Desk, pane: PaneModel, original: Saved? = nil, close: (() -> Void)? = nil) {
        self.desk = desk
        self.pane = pane
        self.original = original
        self.close = close
        _draft = State(initialValue: ConnectionDraft(original))
    }

    func submit(_ action: String) {
        do {
            let item = draft.server
            guard !item.host.isEmpty, !item.host.contains("://"), !item.host.contains("@"),
                  !item.username.contains("/"), !item.username.contains(":"),
                  !(item.endpoint_url ?? "").contains(where: { "@?#".contains($0) })
            else { throw Problem("Enter a host or location without a scheme or credentials.") }
            let place = try item.place(saved: desk.servers.contains(item))
            if action == "Save" {
                if let original { try desk.save(draft.updating(original, in: desk.servers)) }
                else if !desk.servers.contains(item) { try desk.save(desk.servers + [item]) }
            } else if action == "Connect" {
                pane.load(place)
            } else {
                desk.perform(action + "…", { try place.run([action == "Sign in" ? "signin" : "signout", place.root]) }) { _ in
                    if action == "Sign in" { pane.load(place) }
                    else if pane.place.root == place.root { pane.home() }
                }
            }
            close?()
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(original == nil ? "New connection" : "Edit saved server").font(.title2.bold())
            ProviderPicker(kind: $draft.kind)
                .onChange(of: draft.kind) { error = ""; draft.host = ""; if original == nil { draft.name = "" } }
            Form {
                TextField(draft.drive ? "Account label" : draft.storage ? "Bucket or container" : "Host", text: $draft.host,
                          prompt: Text(draft.drive ? "work" : draft.storage ? "photos/folder" : "server:port/folder"))
                if !draft.storage {
                    TextField("Username", text: $draft.user)
                    if draft.classic {
                        if draft.kind == "http" || draft.kind == "ftp" {
                            Text("Credentials and files travel unencrypted.").foregroundStyle(red)
                        }
                        Text("Leave the username blank for anonymous access.").foregroundStyle(.secondary)
                    } else {
                        Toggle("Ask for password", isOn: $draft.password)
                        if !draft.password { file("SSH key", $draft.identity) }
                        file("Known hosts", $draft.known)
                    }
                } else if !draft.drive {
                    TextField("Profile", text: $draft.profile)
                    TextField("Region", text: $draft.region)
                    if draft.custom { TextField("Endpoint URL", text: $draft.endpoint) }
                    if draft.kind == "r2" { TextField("Account ID", text: $draft.account) }
                    if draft.openStack { TextField("Project", text: $draft.project) }
                }
                TextField("Server name", text: $draft.name, prompt: Text("Optional"))
            }
            if let original, let account = try? original.place().passwordAccount,
               account != (try? draft.server.place().passwordAccount) {
                Text("Saving these changes clears the remembered password.").foregroundStyle(.secondary)
            }
            if !error.isEmpty { Text(error).foregroundStyle(red) }
            HStack {
                if let close { Button("Cancel", role: .cancel, action: close) }
                Spacer()
                Group {
                    if original != nil {
                        Button("Save changes") { submit("Save") }.keyboardShortcut(.defaultAction)
                    } else {
                        if draft.drive {
                            Button("Sign out") { submit("Sign out") }
                            Button("Sign in") { submit("Sign in") }
                        }
                        Button("Save server") { submit("Save") }
                        Button("Connect") { submit("Connect") }.keyboardShortcut(.defaultAction)
                    }
                }.disabled(draft.host.isEmpty || !desk.busy.isEmpty)
            }
        }.padding(24).frame(width: 500)
    }

    func file(_ label: String, _ path: Binding<String>) -> some View {
        HStack {
            TextField(label, text: path, prompt: Text("Default"))
            Button("Choose…") {
                let picker = NSOpenPanel()
                picker.showsHiddenFiles = true
                if picker.runModal() == .OK, let url = picker.url { path.wrappedValue = url.path }
            }
        }
    }
}

struct ConnectionStart: View {
    @ObservedObject var desk: Desk
    @ObservedObject var pane: PaneModel
    private struct EditServer: Identifiable {
        let id = UUID()
        let server: Saved
    }
    @State private var editing: EditServer?

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 0) {
                if !desk.servers.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Saved servers").font(.headline)
                        ForEach(Array(desk.servers.enumerated()), id: \.offset) { index, server in
                            HStack {
                                Button {
                                    do { try pane.load(server.place()) }
                                    catch { pane.error = error.localizedDescription }
                                } label: {
                                    Label(server.label, systemImage: "server.rack")
                                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                }.hand()
                                Button { editing = EditServer(server: server) } label: {
                                    Image(systemName: "pencil")
                                }.help("Edit saved server").accessibilityLabel("Edit " + server.label)
                            }.contextMenu {
                                Button("Edit saved server…") { editing = EditServer(server: server) }
                                Button("Remove saved server", role: .destructive) {
                                    var next = desk.servers
                                    next.remove(at: index)
                                    do { try desk.save(next) }
                                    catch { pane.error = error.localizedDescription }
                                }
                            }
                        }
                    }.padding(24).frame(width: 300)
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    ConnectionForm(desk: desk, pane: pane)
                    HStack {
                        TextField("Remote URL", text: $pane.address).onSubmit { pane.go() }
                        Button("Go") { pane.go() }.disabled(pane.address.isEmpty)
                        Menu {
                            Button("Local Docker SFTP") { pane.dev() }
                            Button("Local RustFS") { pane.load(Place(root: "s3://transfusion", flags: ["--rustfs"])) }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .fixedSize().help("Development servers")
                    }.padding(.horizontal, 24).padding(.bottom, 16)
                    if pane.loading {
                        HStack { ProgressView().controlSize(.small); Text("Connecting…") }
                            .padding(.horizontal, 24)
                    } else if !pane.error.isEmpty {
                        Text(pane.error).foregroundStyle(red).textSelection(.enabled)
                            .padding(.horizontal, 24)
                    }
                }.frame(width: 500)
            }.disabled(pane.loading || !desk.busy.isEmpty)
                .padding(.vertical, 48).frame(maxWidth: .infinity)
        }.background(Color.black)
        .sheet(item: $editing) { edit in
            ConnectionForm(desk: desk, pane: pane, original: edit.server) { editing = nil }
        }
    }
}
