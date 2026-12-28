import SwiftUI

// OpenSSH and the classic clients launch this in a separate process, before
// workspace startup. Only a confirmed answer may go to stdout.
@MainActor
func requestPassword(_ prompt: String) -> Never {
    let env = ProcessInfo.processInfo.environment
    let account = env["TF_SAVED_SERVER"]
    let credential = account.flatMap { key -> ServerPassword? in
        guard !key.isEmpty, env["SSH_ASKPASS_PROMPT"] == nil,
              prompt.trimmingCharacters(in: .whitespaces).hasSuffix("'s password:") ||
              prompt.hasPrefix("Password for ") || prompt.hasPrefix("Unencrypted connection. Password for ")
        else { return nil }
        return ServerPassword(account: key)
    }
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.finishLaunching()
    let content = NSHostingView(rootView: PasswordPrompt(prompt: prompt, credential: credential))
    let window = PasswordPanel(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                               styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
    // Keep the measured height when the transparent title bar adds a safe area.
    content.sizingOptions = []
    window.contentView = content
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.title = "Transfusion"
    window.appearance = NSAppearance(named: .darkAqua)
    window.center()
    window.makeKeyAndOrderFront(nil)
    app.activate(ignoringOtherApps: true)
    app.runModal(for: window)
    exit(1)
}

// The standalone helper has no application menu to route editing shortcuts.
private final class PasswordPanel: NSPanel {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let editor = firstResponder as? NSTextView {
            switch event.charactersIgnoringModifiers {
            case "v": editor.paste(nil)
            case "a": editor.selectAll(nil)
            default: return super.performKeyEquivalent(with: event)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct PasswordPrompt: View {
    let prompt: String
    let credential: ServerPassword?
    let original: String?
    @State private var remember: Bool
    @State private var password = ""
    @State private var visible = false
    @FocusState private var focused: Bool?
    @State private var selection: NSRange?

    init(prompt: String, credential: ServerPassword?) {
        self.prompt = prompt
        self.credential = credential
        // Always require Connect before handing a Keychain value to the caller.
        let saved = credential?.read().flatMap { String(data: $0, encoding: .utf8) }
        original = saved
        _remember = State(initialValue: saved != nil)
        _password = State(initialValue: saved ?? "")
    }

    private var destination: String {
        if let account = credential?.account { return account.components(separatedBy: "\n")[0] }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = "'s password:"
        if text.hasSuffix(suffix) { return String(text.dropLast(suffix.count)) }
        for prefix in ["Unencrypted connection. Password for ", "Password for "] where text.hasPrefix(prefix) {
            return String(text.dropFirst(prefix.count))
        }
        return text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Enter password").font(.title2.bold())
                Text(destination).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if prompt.hasPrefix("Unencrypted connection. ") {
                    Label("Unencrypted connection", systemImage: "exclamationmark.triangle").foregroundStyle(red)
                }
            }
            HStack {
                Group {
                    if visible {
                        TextField("Password", text: $password)
                    } else {
                        SecureField("Password", text: $password)
                    }
                }
                .textFieldStyle(.plain)
                .focused($focused, equals: visible)
                .onSubmit(connect)
                Button {
                    selection = (NSApp.modalWindow?.firstResponder as? NSTextView)?.selectedRange()
                    visible.toggle()
                } label: {
                    Image(systemName: visible ? "eye.slash" : "eye")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).hand()
                .accessibilityLabel(visible ? "Hide password" : "Show password")
                .help(visible ? "Hide password" : "Show password")
            }
            .task(id: visible) {
                focused = visible
                // New field editors select all text by default.
                if let selection {
                    DispatchQueue.main.async {
                        if let editor = NSApp.modalWindow?.firstResponder as? NSTextView,
                           NSMaxRange(selection) <= editor.string.utf16.count {
                            editor.setSelectedRange(selection)
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused != nil ? red : .secondary))
            if credential != nil {
                Toggle("Save password in Keychain", isOn: $remember)
            }
            HStack {
                Button("Cancel", role: .cancel) { exit(1) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(action: connect) {
                    Text("Connect").fontWeight(.medium).foregroundStyle(.black)
                        .padding(.horizontal, 14).frame(height: 26)
                        .background(red, in: RoundedRectangle(cornerRadius: 7))
                }.buttonStyle(.plain).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440).ignoresSafeArea()
        .background(panel).tint(red).font(.system(size: 13, design: .monospaced))
    }

    private func connect() {
        do {
            if remember && original != password { try credential?.store(Data(password.utf8)) }
            if !remember && original != nil { try credential?.remove() }
        } catch {
            NSAlert(error: error).runModal()
            return
        }
        FileHandle.standardOutput.write(Data((password + "\n").utf8))
        exit(0)
    }
}
