import SwiftUI

private let providers = [
    ("sftp", "SFTP"), ("ftps", "FTPS · explicit"), ("ftpsi", "FTPS · implicit"),
    ("ftp", "FTP"), ("https", "WebDAV · HTTPS"), ("http", "WebDAV · HTTP"),
    ("s3", "Amazon S3"), ("b2", "Backblaze B2"), ("dreamobjects", "DreamObjects"),
    ("r2", "Cloudflare R2"), ("spaces", "DigitalOcean Spaces"), ("wasabi", "Wasabi"),
    ("minio", "MinIO"), ("rustfs", "RustFS"), ("azure", "Azure Blob"),
    ("swift", "OpenStack Swift"), ("rackspace", "Rackspace Cloud Files"),
    ("dropbox", "Dropbox"), ("gdrive", "Google Drive"), ("onedrive", "OneDrive"),
    ("business", "OneDrive for Business"), ("box", "Box")
]

struct ConnectionSheet: View {
    @ObservedObject var desk: Desk
    let pane: PaneModel
    @Environment(\.dismiss) var dismiss
    @State private var kind = "sftp"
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
        Saved(scheme: classic ? kind : "", host: host.trimmingCharacters(in: .whitespaces),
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
            let place = try item.place()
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
            dismiss()
        } catch { self.error = error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New connection").font(.title2.bold())
            Form {
                Picker("Provider", selection: $kind) {
                    ForEach(providers, id: \.0) { key, label in Text(label).tag(key) }
                }.onChange(of: kind) { error = ""; host = "" }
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
            }
            if !error.isEmpty { Text(error).foregroundStyle(red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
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
