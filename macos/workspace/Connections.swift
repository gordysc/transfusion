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

struct ConnectionForm: View {
    @ObservedObject var desk: Desk
    let pane: PaneModel
    var close: (() -> Void)? = nil
    @State private var kind = "sftp"
    @State private var name = ""
    @State private var host = ""
    @State private var user = ""
    @State private var password = false
    @State private var identity = ""
    @State private var known = ""
    @State private var profile = ""
    @State private var region = ""
    @State private var endpoint = ""
    @State private var account = ""
    @State private var project = ""
    @State private var error = ""
    private var drive: Bool { ["dropbox", "gdrive", "onedrive", "business", "box"].contains(kind) }
    private var classic: Bool { classicSchemes.contains(kind) }
    private var storage: Bool { !classic && kind != "sftp" }
    private var custom: Bool { ["s3", "minio", "rustfs"].contains(kind) }
    private var openStack: Bool { ["swift", "rackspace"].contains(kind) }
    private var server: Saved {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Saved(name: title.isEmpty ? nil : title, scheme: classic ? kind : "", host: host.trimmingCharacters(in: .whitespaces),
              username: storage ? "" : user, identity: kind == "sftp" && !password ? identity : "",
              known_hosts: kind == "sftp" ? known : "", password_mode: classic ? !user.isEmpty : !storage && password,
              s3: storage, provider: storage && kind != "s3" ? kind : "", account: kind == "r2" ? account : "",
              project: openStack ? project : "", profile: storage && !drive ? profile : "",
              aws_region: storage && !drive ? region : "", endpoint_url: custom ? endpoint : "")
    }

    func submit(_ action: String) {
        do {
            let item = server
            guard !item.host.contains("://"), !item.host.contains("@"),
                  !item.username.contains("/"), !item.username.contains(":"),
                  !(item.endpoint_url ?? "").contains(where: { "@?#".contains($0) })
            else { throw Problem("Enter a host or location without a scheme or credentials.") }
            let place = try item.place(saved: desk.servers.contains(item))
            if action == "Save" {
                if !desk.servers.contains(item) { try desk.save(desk.servers + [item]) }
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
            Text("New connection").font(.title2.bold())
            ProviderPicker(kind: $kind)
                .onChange(of: kind) { error = ""; host = ""; name = "" }
            Form {
                TextField(drive ? "Account label" : storage ? "Bucket or container" : "Host", text: $host,
                          prompt: Text(drive ? "work" : storage ? "photos/folder" : "server:port/folder"))
                if !storage {
                    TextField("Username", text: $user)
                    if classic {
                        if kind == "http" || kind == "ftp" {
                            Text("Credentials and files travel unencrypted.").foregroundStyle(red)
                        }
                        Text("Leave the username blank for anonymous access.").foregroundStyle(.secondary)
                    } else {
                        Toggle("Ask for password", isOn: $password)
                        if !password { file("SSH key", $identity) }
                        file("Known hosts", $known)
                    }
                } else if !drive {
                    TextField("Profile", text: $profile)
                    TextField("Region", text: $region)
                    if custom { TextField("Endpoint URL", text: $endpoint) }
                    if kind == "r2" { TextField("Account ID", text: $account) }
                    if openStack { TextField("Project", text: $project) }
                }
                TextField("Server name", text: $name, prompt: Text("Optional"))
            }
            if !error.isEmpty { Text(error).foregroundStyle(red) }
            HStack {
                if let close { Button("Cancel", role: .cancel, action: close) }
                Spacer()
                Group {
                    if drive {
                        Button("Sign out") { submit("Sign out") }
                        Button("Sign in") { submit("Sign in") }
                    }
                    Button("Save server") { submit("Save") }
                    Button("Connect") { submit("Connect") }.keyboardShortcut(.defaultAction)
                }.disabled(host.isEmpty || !desk.busy.isEmpty)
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

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 0) {
                if !desk.servers.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Saved servers").font(.headline)
                        ForEach(Array(desk.servers.enumerated()), id: \.offset) { index, server in
                            Button {
                                do { try pane.load(server.place()) }
                                catch { pane.error = error.localizedDescription }
                            } label: {
                                Label(server.label, systemImage: "server.rack")
                                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            }.hand().contextMenu {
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
    }
}
