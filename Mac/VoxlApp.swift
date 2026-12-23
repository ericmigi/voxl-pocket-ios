import SwiftUI

@main
struct VoxlApp: App {
    init() { Hosts.seedFromEnvironment(); _ = KeyCapture.shared }

    var body: some Scene {
        Window("Voxl", id: "hosts") {
            HostList()
        }
        .defaultSize(width: 420, height: 360)

        WindowGroup("Remote", id: "remote", for: String.self) { $url in
            if let url, let host = Hosts.all.first(where: { $0.url == url }) {
                RemoteScene(host: host)
            } else {
                Text("This computer is no longer in Voxl's list.").padding()
            }
        }
        .defaultSize(width: 1440, height: 900)
        .commands { RemoteCommands() }

        Settings { SettingsView() }
    }
}

// MARK: hosts

struct HostList: View {
    @Environment(\.openWindow) private var openWindow
    @State private var hosts = Hosts.all
    @State private var editing: HostEdit?
    @State private var selection: String?

    var body: some View {
        List(selection: $selection) {
            ForEach(hosts, id: \.url) { h in
                HStack(spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(h.name).font(.headline)
                        Text(h.url).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Connect") { connect(h) }
                }
                .padding(.vertical, 4)
                .tag(h.url)
            }
        }
        .overlay {
            if hosts.isEmpty {
                ContentUnavailableView {
                    Label("No computers yet", systemImage: "desktopcomputer")
                } description: {
                    Text("Add a computer running the voxl server.")
                } actions: {
                    Button("Add Computer…") { editing = HostEdit(old: nil) }
                }
            }
        }
        .contextMenu(forSelectionType: String.self) { urls in
            if let h = urls.first.flatMap({ u in hosts.first { $0.url == u } }) {
                Button("Connect") { connect(h) }
                Button("Edit…") { editing = HostEdit(old: h) }
                Divider()
                Button("Delete", role: .destructive) { delete(h) }
            }
        } primaryAction: { urls in
            urls.compactMap { u in hosts.first { $0.url == u } }.forEach(connect)
        }
        .onDeleteCommand { hosts.filter { $0.url == selection }.forEach(delete) }
        .toolbar {
            Button { editing = hosts.first { $0.url == selection }.map { HostEdit(old: $0) } } label: {
                Label("Edit", systemImage: "pencil")
            }
            .disabled(selection == nil)
            Button { editing = HostEdit(old: nil) } label: { Label("Add", systemImage: "plus") }
        }
        .sheet(item: $editing) { e in
            HostEditor(edit: e) {
                hosts = Hosts.all
                if !hosts.contains(where: { $0.url == selection }) { selection = nil }
            }
        }
        .onAppear { hosts = Hosts.all }
    }

    private func connect(_ h: Host) { openWindow(id: "remote", value: h.url) }

    private func delete(_ h: Host) {
        if selection == h.url { selection = nil }
        Hosts.setPassword(nil, for: h.url)
        hosts.removeAll { $0.url == h.url }
        Hosts.all = hosts
    }
}

struct HostEdit: Identifiable {
    let old: Host?
    var id: String { old?.url ?? "new" }
}

struct HostEditor: View {
    let edit: HostEdit
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var password = ""
    @State private var error: String?

    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text("Studio"))
            TextField("Address", text: $url, prompt: Text("mac-studio.example.ts.net:6901"))
            SecureField("Password", text: $password, prompt: Text(edit.old == nil ? "" : "unchanged"))
            if let error { Text(error).foregroundStyle(.red).font(.caption) }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save", action: save) }
        }
        .onAppear { name = edit.old?.name ?? ""; url = edit.old?.url ?? "" }
    }

    private func save() {
        guard let u = Hosts.normalize(url) else {
            error = "That isn't a host or wss:// URL (without a password in it). Unencrypted ws:// works only on the local network."
            return
        }
        var all = Hosts.all
        if all.contains(where: { $0.url == u && $0.url != edit.old?.url }) { error = "That address is already in the list."; return }
        let n = name.trimmingCharacters(in: .whitespaces)
        let host = Host(name: n.isEmpty ? (URL(string: u)?.host ?? u) : n, url: u)
        if let old = edit.old, old.url != u {
            if password.isEmpty { Hosts.setPassword(Hosts.password(for: old.url), for: u) }
            Hosts.setPassword(nil, for: old.url)
        }
        if !password.isEmpty { Hosts.setPassword(password, for: u) }
        if let old = edit.old, let i = all.firstIndex(of: old) { all[i] = host } else { all.append(host) }
        Hosts.all = all
        saved()
        dismiss()
    }
}

// MARK: remote window

struct RemoteScene: View {
    @StateObject private var c: RemoteController
    @State private var soundPanel = false
    @State private var password = ""

    init(host: Host) { _c = StateObject(wrappedValue: RemoteController(host: host)) }

    var body: some View {
        RemoteViewBox(view: c.view)
            .overlay {
                if let s = c.status {
                    VStack(spacing: 12) {
                        if !c.needsPassword && !s.hasPrefix("Closed") { ProgressView().controlSize(.large) }
                        Text(s).font(.title3)
                        if c.needsPassword {
                            SecureField("Password", text: $password).frame(width: 260).onSubmit(connect)
                            Button("Connect", action: connect).keyboardShortcut(.defaultAction)
                        } else if s.hasPrefix("Closed") {
                            Button("Reconnect") { c.retry(password: nil) }
                        }
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .navigationTitle(c.host.name)
            .navigationSubtitle(subtitle)
            .toolbar { toolbar }
            .sheet(isPresented: $c.picking) { WindowPicker(c: c) }
            .focusedSceneObject(c)
            .onDisappear { c.close() }
    }

    private var subtitle: String {
        if c.window != 0 { return c.windows?.first { $0.id == c.window }.map { "\($0.app) — \($0.title)" } ?? "One window" }
        return c.displays.first { $0.id == c.display }?.name ?? ""
    }

    private func connect() { c.retry(password: password); password = "" }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if c.hasOverview {
                Button { c.missionControl() } label: { Label("Mission Control", systemImage: "rectangle.3.group") }
                    .help("Show every window on the host (⌃⌘M)")
            }
            if c.canPickWindow {
                Button { c.picking = true } label: {
                    Label("Windows", systemImage: c.window != 0 ? "macwindow.badge.plus" : "macwindow.on.rectangle")
                }
                .help("Show one window, sized to this one (⌃⌘W)")
                if c.window != 0 {
                    Button { c.pick(window: 0) } label: { Label("Whole Desktop", systemImage: "display") }
                        .help("Back to the whole desktop")
                }
            }
            if c.displays.count > 1 {
                Menu {
                    ForEach(c.displays, id: \.id) { d in
                        Button { c.pick(display: d.id) } label: {
                            if d.id == c.display { Label(d.name, systemImage: "checkmark") } else { Text(d.name) }
                        }
                    }
                } label: { Label("Display", systemImage: "display.2") }
            }
            if c.canResize && c.window == 0 {
                Toggle(isOn: $c.fitDisplay) { Label("Fit Display", systemImage: "arrow.up.left.and.arrow.down.right") }
                    .help("Resize the host's display to this window, pixel for pixel (⌃⌘R)")
            }
            Button { soundPanel.toggle() } label: {
                Label("Sound", systemImage: c.audioOn ? "speaker.wave.2" : "speaker.slash")
            }
            .popover(isPresented: $soundPanel, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Play the host's sound here", isOn: $c.audioOn)
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $c.volume, in: 0...1).frame(width: 180)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                    .disabled(!c.audioOn)
                }
                .padding()
            }
        }
    }
}

/// The AppKit view inside SwiftUI; it takes keyboard focus when shown.
struct RemoteViewBox: NSViewRepresentable {
    let view: RemoteView
    func makeNSView(context: Context) -> RemoteView {
        DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        return view
    }
    func updateNSView(_ v: RemoteView, context: Context) {}
}

struct WindowPicker: View {
    @ObservedObject var c: RemoteController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Show a Window").font(.title2.bold())
                Spacer()
                Button("Whole Desktop") { c.pick(window: 0); dismiss() }
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            if let list = c.windows {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 16)], spacing: 16) {
                        ForEach(list, id: \.id) { w in
                            Button { c.pick(window: w.id); dismiss() } label: { tile(w) }.buttonStyle(.plain)
                        }
                    }
                    .padding()
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        .onAppear { c.listWindows() }
    }

    private func tile(_ w: RemoteWindow) -> some View {
        VStack(spacing: 6) {
            Group {
                if let t = w.thumb { Image(nsImage: t).resizable().aspectRatio(contentMode: .fit) }
                else { Image(systemName: "macwindow").font(.largeTitle).foregroundStyle(.secondary) }
            }
            .frame(height: 140)
            .frame(maxWidth: .infinity)
            .background(Color.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(w.id == c.window ? Color.accentColor : .clear, lineWidth: 3))
            Text(w.app).font(.headline).lineLimit(1)
            Text(w.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(Rectangle())
    }
}

// MARK: menus and settings

struct RemoteCommands: Commands {
    @FocusedObject private var c: RemoteController?

    var body: some Commands {
        CommandMenu("Remote") {
            Button("Mission Control") { c?.missionControl() }
                .keyboardShortcut("m", modifiers: [.control, .command]).disabled(c?.hasOverview != true)
            Button("Show a Window…") { c?.picking = true }
                .keyboardShortcut("w", modifiers: [.control, .command]).disabled(c?.canPickWindow != true)
            Button("Whole Desktop") { c?.pick(window: 0) }
                .keyboardShortcut("d", modifiers: [.control, .command]).disabled(c == nil || c?.window == 0)
            Divider()
            Button("Fit Display to Window") { c?.fitDisplay.toggle() }
                .keyboardShortcut("r", modifiers: [.control, .command]).disabled(c?.canResize != true)
            Button("Actual Size") { c?.actualSize() }
                .keyboardShortcut("0", modifiers: [.control, .command]).disabled(c == nil)
            Divider()
            Button(c?.audioOn == true ? "Mute the Host's Sound" : "Play the Host's Sound") { c?.audioOn.toggle() }
                .keyboardShortcut("a", modifiers: [.control, .command]).disabled(c == nil)
        }
    }
}

struct SettingsView: View {
    @State private var systemKeys = KeyCapture.systemKeysWanted
    @State private var running = KeyCapture.shared.tapRunning

    var body: some View {
        Form {
            Toggle("Send system shortcuts to the host (⌘Space, ⌃←/→, ⌃⌥ and the rest)", isOn: $systemKeys)
                .onChange(of: systemKeys) { KeyCapture.systemKeysWanted = systemKeys; running = KeyCapture.shared.tapRunning }
            if systemKeys && !running {
                Text("Needs Accessibility: allow Voxl in System Settings › Privacy & Security › Accessibility.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Open Accessibility Settings") {
                    KeyCapture.shared.updateTap(prompt: true)
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
                }
            }
            Text("Every other key, ⌘Q and ⌘W included, always goes to the host while its window is focused. ⌘Tab stays this Mac's: ⌃⌘Tab is the host's ⌘Tab (keep ⌃⌘ held and Tab again to move on; with Accessibility, ⌘ alone is enough). Voxl's own shortcuts use ⌃⌘.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 460)
        .onAppear { running = KeyCapture.shared.tapRunning }
    }
}
