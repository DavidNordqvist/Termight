// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 David Nordqvist
//
// This file is part of Termight. Termight is free software: you can
// redistribute it and/or modify it under the terms of the GNU General Public
// License, version 3, as published by the Free Software Foundation. It comes
// with no warranty. See the LICENSE file for the full text.

import AppKit
import Darwin
import SwiftTerm
import SwiftUI

/// A command that needs a real terminal (vim, ssh, top), running in the bar
/// in a terminal view (SwiftTerm), one per tab. When it ends, its last
/// screen becomes an ordinary finished job.
@MainActor
final class LiveSession: ObservableObject, Identifiable, LocalProcessTerminalViewDelegate {
    let id = UUID()
    /// What was typed (history, the header).
    let typed: String
    let cwd: String
    let startedAt = Date()
    let view: LocalProcessTerminalView
    /// The program in the foreground ("vim", "less"), for the key bar.
    @Published private(set) var program: String?
    /// Ended with the Stop button.
    private(set) var stopped = false
    var onEnd: ((LiveSession, Int32?, String) -> Void)?

    /// nil: an interactive shell (a new tab, ⌘T).
    private let script: String?
    private let environment: [String: String]
    private var poll: Timer?
    private var ended = false
    /// Stands between the terminal and the view; refuses clipboard access.
    private let guardian: ClipboardGuard

    /// Lines kept above the screen: the saved transcript is these plus the
    /// screen (the job log is capped at 1 MB anyway).
    static let scrollback = 20_000

    /// A tab with just a shell (⌘T), not a typed command.
    var isShell: Bool { script == nil }

    /// The user's shell, if Termight can run it the way it runs commands.
    nonisolated static var shell: String {
        ProcessInfo.processInfo.environment["SHELL"].flatMap {
            $0.hasSuffix("/zsh") || $0.hasSuffix("/bash") ? $0 : nil
        } ?? "/bin/zsh"
    }

    init(script: String?, typed: String, cwd: String, environment: [String: String]) {
        self.script = script
        self.typed = typed
        self.cwd = cwd
        self.environment = environment
        view = LocalProcessTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        view.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        view.optionAsMetaKey = true
        view.changeScrollback(Self.scrollback)
        guardian = ClipboardGuard(view)
        view.terminalDelegate = guardian
        view.processDelegate = self
    }

    /// Runs the script the way Terminal would: the login shell, interactive,
    /// so aliases and functions from the shell's startup files work. With
    /// no script, the shell itself, at its prompt.
    func start() {
        let shell = Self.shell
        var env = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "Termight"
        // Not while the core is starting: see Spawning.
        Spawning.exclusive {
            Self.closeOnExec()
            view.startProcess(executable: shell, args: ["-l", "-i"] + (script.map { ["-c", $0] } ?? []),
                              environment: env.map { "\($0.key)=\($0.value)" },
                              execName: "-" + (shell as NSString).lastPathComponent,
                              currentDirectory: cwd)
        }
        poll = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateProgram() }
        }
        updateProgram()
    }

    /// The terminal's child process starts with a copy of every file the app
    /// has open (pipes to other commands, logs); only its terminal should
    /// reach the program. Marking them close-on-exec drops them at its start.
    /// The app's own processes are unaffected: they're started with only
    /// the files they're given.
    private static func closeOnExec() {
        let open = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
        for fd in open.compactMap(Int32.init) where fd > 2 {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 && flags & FD_CLOEXEC == 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        }
    }

    /// Types `keys` into the program, then gives it the keyboard back.
    func send(_ keys: String) {
        view.send(data: ArraySlice(Array(keys.utf8)))
        focus()
    }

    /// The Stop button, closing the tab: ends the program (SIGHUP, as when
    /// Terminal closes a window; an interactive shell ignores SIGTERM. Then
    /// SIGTERM, then SIGKILL if it stays). The program in front gets the
    /// same, so one that ignores SIGHUP can't outlive its tab. Background
    /// jobs started with nohup or disowned keep running, as in Terminal.
    func stop() {
        guard !ended else { return }
        stopped = true
        let pid = view.process.shellPid
        // Named now: once the shell is gone the terminal has no foreground.
        let front = Self.foregroundGroup(fd: view.process.childfd)
            .filter { $0 != pid }
            .map { ($0, Self.name($0)) }
        for (p, _) in front { kill(p, SIGHUP) }
        if pid > 0 { kill(pid, SIGHUP) }
        view.terminate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            // Only a process still running under the same name: not a new one with its pid.
            for (p, n) in front where n != nil && Self.name(p) == n { kill(p, SIGKILL) }
            guard let self, !self.ended, pid > 0 else { return }
            kill(pid, SIGKILL)
        }
    }

    /// Whether closing the tab could lose something. Besides the program in
    /// front (KeyBar.mayLoseWork), a shell counts only when it is the tab's
    /// own shell, at its prompt, with no jobs: not a script's `sh -c`, and
    /// not with a program suspended (⌃Z) or running in the background.
    var mayLoseWork: Bool {
        if KeyBar.mayLoseWork(program) { return true }
        guard KeyBar.isShell(program) else { return false }  // a viewer: less, top
        let pid = view.process.shellPid
        guard pid > 0, !ended else { return false }
        let group = view.process.childfd >= 0 ? tcgetpgrp(view.process.childfd) : -1
        if group > 0 && group != pid { return true }
        return !Self.children(of: pid).isEmpty
    }

    nonisolated private static func foregroundGroup(fd: Int32) -> [pid_t] {
        guard fd >= 0 else { return [] }
        let group = tcgetpgrp(fd)
        guard group > 0 else { return [] }
        return pids(UInt32(PROC_PGRP_ONLY), UInt32(group))
    }

    nonisolated private static func children(of pid: pid_t) -> [pid_t] {
        pids(UInt32(PROC_PPID_ONLY), UInt32(pid))
    }

    nonisolated private static func pids(_ type: UInt32, _ info: UInt32) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(type, info, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return pids.prefix(max(Int(bytes) / MemoryLayout<pid_t>.size, 0)).filter { $0 > 0 }
    }

    func focus() {
        DispatchQueue.main.async { [view] in view.window?.makeFirstResponder(view) }
    }

    /// The terminal's text when the program ended: what a shell, REPL or ssh
    /// session printed. A full-screen program (vim, top) leaves little or
    /// nothing, since it draws on a screen of its own.
    private func transcript() -> String {
        view.selectAll()
        let text = view.getSelection() ?? ""
        view.selectNone()
        var lines = text.components(separatedBy: "\n").map { line in
            var l = line
            while l.last == " " { l.removeLast() }
            return l
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        while lines.first?.isEmpty == true { lines.removeFirst() }
        return Self.masking(lines.joined(separator: "\n"), environment: environment)
    }

    /// A snippet's secrets replaced by ••••, as the core does for jobs: the
    /// transcript is saved to a log and shown again later.
    nonisolated static func masking(_ text: String, environment: [String: String]) -> String {
        let values = environment.filter { $0.key.hasPrefix("TERMIGHT_SECRET_") && $0.value.count >= 4 }
            .map(\.value).sorted { $0.count > $1.count }
        return values.reduce(text) { $0.replacingOccurrences(of: $1, with: "••••") }
    }

    // MARK: Foreground program

    private func updateProgram() {
        guard !ended else { return }
        // A program macOS won't name (top runs as root): the typed command's.
        let p = Self.foreground(fd: view.process.childfd) ?? Self.firstWord(typed)
        if p != program { program = p }
    }

    /// The name of the program the terminal's keys go to. With a pipeline or
    /// a pager (`git log` runs `less`), the one the key bar knows wins.
    nonisolated static func foreground(fd: Int32) -> String? {
        guard fd >= 0 else { return nil }
        let group = tcgetpgrp(fd)
        guard group > 0 else { return nil }
        let names = pids(UInt32(PROC_PGRP_ONLY), UInt32(group)).compactMap(name)
        return names.first(where: { KeyBar.knows($0) }) ?? name(group)
    }

    /// The command's name in a typed line: "top" in "sudo top -o cpu".
    nonisolated static func firstWord(_ line: String) -> String? {
        let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        let skip: Set<String> = ["sudo", "env", "command", "exec", "nice", "time", "caffeinate"]
        guard let w = words.first(where: { !skip.contains($0) && !$0.hasPrefix("-") && !$0.contains("=") }) else { return nil }
        return (w as NSString).lastPathComponent
    }

    nonisolated private static func name(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        let s = String(cString: buf)
        return s.isEmpty ? nil : s
    }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        guard !ended else { return }
        ended = true
        poll?.invalidate()
        poll = nil
        onEnd?(self, exitCode, transcript())
    }
}

/// The terminal view's delegate in place of the view itself. Everything goes
/// to the view as before, except OSC 52: SwiftTerm lets any program output
/// (an ssh host, a file shown with cat) read the clipboard or replace it,
/// with no prompt. Terminal doesn't support it, and here it is refused.
/// (Kitty's clipboard protocol is already denied by the session's defaults.)
@MainActor
final class ClipboardGuard: TerminalViewDelegate {
    private weak var view: LocalProcessTerminalView?

    init(_ view: LocalProcessTerminalView) { self.view = view }

    func clipboardCopy(source: TerminalView, content: Data) {}
    func clipboardRead(source: TerminalView) -> Data? { nil }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        view?.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) { view?.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        view?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { view?.send(source: source, data: data) }
    func scrolled(source: TerminalView, position: Double) { view?.scrolled(source: source, position: position) }
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        view?.requestOpenLink(source: source, request: request)
    }
    /// Still required by the protocol; links arrive through the method above.
    @available(*, deprecated, message: "Use requestOpenLink(source:request:)")
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        view?.requestOpenLink(source: source, link: link, params: params)
    }
    func bell(source: TerminalView) { view?.bell(source: source) }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) { view?.iTermContent(source: source, content: content) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { view?.rangeChanged(source: source, startY: startY, endY: endY) }
    func programStatusChanged(source: TerminalView, records: [TerminalProgramStatus]) {
        view?.programStatusChanged(source: source, records: records)
    }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation,
                             content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView,
                                         request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
}

/// The terminal view inside the bar, styled like the rest of it: the theme's
/// text color and 16 colors, and the bar's own background color at its
/// opacity, so programs that paint backgrounds (vim color schemes, htop)
/// stay as see-through as the bar.
struct LiveTerminalView: NSViewRepresentable {
    @ObservedObject var session: LiveSession

    @AppStorage(Prefs.windowStyle) private var style = "system"
    @AppStorage(Prefs.windowColor) private var color = WindowLook.defaultColor
    @AppStorage(Prefs.windowOpacity) private var opacity = 1.0
    @AppStorage(Prefs.windowBlur) private var blur = true
    @AppStorage(Prefs.windowText) private var textMode = "auto"
    @AppStorage(Prefs.windowTextColor) private var textColor = WindowLook.defaultTextColor
    @AppStorage(Prefs.windowTheme) private var themeID = "system"
    @Environment(\.colorScheme) private var colorScheme

    func makeNSView(context: Context) -> NSView {
        // A plain container: SwiftUI may rebuild this view, the session's
        // terminal (and its program) must survive that.
        let box = NSView()
        attach(session.view, to: box)
        session.focus()
        return box
    }

    func updateNSView(_ box: NSView, context: Context) {
        if session.view.superview !== box { attach(session.view, to: box) }
        restyle(session.view)
    }

    private func attach(_ v: NSView, to box: NSView) {
        v.removeFromSuperview()
        v.frame = box.bounds
        v.autoresizingMask = [.width, .height]
        box.addSubview(v)
    }

    private func restyle(_ v: LocalProcessTerminalView) {
        let fg: NSColor
        if textMode == "custom" {
            fg = NSColor(WindowLook.color(textColor))
        } else if style == "custom" {
            fg = WindowLook.isLight(color) ? .black : .white
        } else {
            fg = colorScheme == .dark ? .white : .black
        }
        if v.nativeForegroundColor != fg { v.nativeForegroundColor = fg }
        let bg = LauncherBackground.tint(style: style, color: color, opacity: opacity, blur: blur)
            .map { NSColor($0) } ?? .clear
        if v.nativeBackgroundColor != bg { v.nativeBackgroundColor = bg }
        // Cell backgrounds share the bar's opacity, so a color scheme's
        // background doesn't sit as a solid block over the desktop.
        v.translucentCellBackgrounds = bg.alphaComponent > 0 && bg.alphaComponent < 1
        let theme = WindowTheme.find(themeID)
        v.caretColor = NSColor(theme?.accent.map(WindowLook.color) ?? .accentColor)
        v.selectedTextBackgroundColor = fg.withAlphaComponent(0.25)
        let palette = theme?.palette ?? Self.systemPalette(dark: fg.brightness > 0.5)
        let key = palette.joined(separator: ",")
        if v.identifier?.rawValue != key {
            v.identifier = NSUserInterfaceItemIdentifier(key)
            v.installColors(palette.map { s in
                let (r, g, b) = WindowLook.components(s)
                return SwiftTerm.Color(red: UInt16(r * 65535), green: UInt16(g * 65535), blue: UInt16(b * 65535))
            })
        }
    }

    /// Terminal.app's basic colors, for themes without a palette of their own.
    static func systemPalette(dark: Bool) -> [String] {
        [
            "0.000 0.000 0.000", "0.600 0.000 0.000", "0.000 0.651 0.000", "0.600 0.600 0.000",
            "0.000 0.000 0.698", "0.698 0.000 0.698", "0.000 0.651 0.698", "0.749 0.749 0.749",
            dark ? "0.502 0.502 0.502" : "0.400 0.400 0.400", "0.898 0.000 0.000", "0.000 0.851 0.000", "0.898 0.898 0.000",
            "0.000 0.000 1.000", "0.898 0.000 0.898", "0.000 0.898 0.898", "0.898 0.898 0.898",
        ]
    }
}

private extension NSColor {
    var brightness: CGFloat { (usingColorSpace(.sRGB) ?? self).brightnessComponent }
}

/// Where the terminal sits in the bar, so the bar's color can leave it out
/// (the terminal paints that color itself, under the program's own colors).
struct LiveTerminalFrame: PreferenceKey {
    static let defaultValue: CGRect? = nil
    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = nextValue() ?? value }
}

/// The bar while a live session runs: a header with Stop, the terminal, and
/// a row of buttons for the running program's common keys.
struct LiveSessionView: View {
    @ObservedObject var session: LiveSession
    @ObservedObject var model: LauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text("$ \(session.typed)").lineLimit(1).truncationMode(.tail)
                Spacer()
                if let f = model.flash {
                    Text(f).foregroundStyle(.orange)
                } else {
                    TimelineView(.periodic(from: session.startedAt, by: 1)) { ctx in
                        Text(Self.elapsed(since: session.startedAt, now: ctx.date))
                    }
                }
                Button {
                    session.stop()
                } label: {
                    Image(systemName: "stop.circle").frame(width: 22, height: 20)
                }
                .buttonStyle(.borderless)
                .help("Stop the program (unsaved work in it is lost)")
            }
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 6)

            LiveTerminalView(session: session)
                .background(GeometryReader { g in
                    Color.clear.preference(key: LiveTerminalFrame.self, value: g.frame(in: .named(LauncherView.space)))
                })
                .padding(.leading, 14)
                .padding(.trailing, 8)

            KeyBarView(session: session)
        }
    }

    static func elapsed(since start: Date, now: Date) -> String {
        let s = max(Int(now.timeIntervalSince(start)), 0)
        return s < 60 ? "\(s)s" : s < 3600 ? "\(s / 60)m \(s % 60)s" : "\(s / 3600)h \(s / 60 % 60)m"
    }
}

/// The tabs, always shown: the bar's own first (what's typed runs there,
/// or in a new tab if it needs a terminal), then one per program, named
/// after what's in front in it, then + for a new tab with a shell.
struct TabStripView: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        // In a narrow bar the tabs scroll sideways, with an arrow at each
        // end that has more, and the shown tab is kept in view.
        SideScroller(focus: model.currentTab?.uuidString ?? (model.newTab ? "new" : "commands"), what: "tabs") {
            HStack(spacing: 4) {
                tab(selected: model.currentTab == nil, help: "The bar: type a command (⌘1)") {
                    model.selectTab(nil)
                } label: {
                    Image(systemName: "chevron.forward").font(.system(size: 10, weight: .semibold))
                    Text("Commands")
                }
                .id("commands")
                ForEach(Array(model.sessions.enumerated()), id: \.element.id) { i, s in
                    SessionTab(session: s, number: i + 2, model: model).id(s.id.uuidString)
                }
                if model.sessions.count < LauncherModel.maxTabs {
                    tab(selected: model.newTab && model.currentTab == nil,
                        help: "New tab: type its command, or Return alone for \(LauncherModel.shellName) (⌘T)") {
                        model.beginNewTab()
                    } label: {
                        Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                    }
                    .id("new")
                }
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// A row that scrolls sideways when it doesn't fit the bar, so it never
/// makes the bar wider than its window. An arrow at each end that has more
/// scrolls by most of the row's width. `focus`: the id of an item to keep
/// in view (the shown tab).
struct SideScroller<Content: View>: View {
    var focus: String? = nil
    let what: String
    @ViewBuilder var content: Content

    @State private var position = ScrollPosition(edge: .leading)
    @State private var edges = Edges()

    private struct Edges: Equatable {
        var offset: CGFloat = 0, visible: CGFloat = 0, total: CGFloat = 0
        var left: Bool { offset > 1 }
        var right: Bool { offset + visible < total - 1 }
    }

    var body: some View {
        HStack(spacing: 2) {
            if edges.left { arrow(-1) }
            ScrollViewReader { proxy in
                ScrollView(.horizontal) { content }
                    .scrollIndicators(.never)
                    .scrollPosition($position)
                    .onScrollGeometryChange(for: Edges.self) { g in
                        Edges(offset: g.contentOffset.x, visible: g.containerSize.width, total: g.contentSize.width)
                    } action: { _, e in
                        edges = e
                    }
                    // The shown tab stays in view: when it changes, and when the bar's width does.
                    .onChange(of: focus, initial: true) { reveal(proxy) }
                    .onChange(of: edges.visible) { reveal(proxy) }
            }
            if edges.right { arrow(1) }
        }
    }

    private func reveal(_ proxy: ScrollViewProxy) {
        guard let focus else { return }
        // After the layout that adds a new tab.
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(focus) } }
    }

    private func arrow(_ step: CGFloat) -> some View {
        Button {
            let x = min(max(edges.offset + step * edges.visible * 0.75, 0), max(edges.total - edges.visible, 0))
            withAnimation(.easeOut(duration: 0.2)) { position.scrollTo(x: x) }
        } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 16, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(step < 0 ? "More \(what) to the left" : "More \(what) to the right")
    }
}

/// One program's tab: its name, ⌘n, and × to close it.
private struct SessionTab: View {
    @ObservedObject var session: LiveSession
    let number: Int
    @ObservedObject var model: LauncherModel
    @State private var hovering = false

    var body: some View {
        let selected = model.currentTab == session.id
        let name = session.program ?? LiveSession.firstWord(session.typed) ?? "program"
        tab(selected: selected, help: "$ \(session.typed) (⌘\(number))") {
            model.selectTab(session.id)
        } label: {
            Text(name).lineLimit(1)
            Button {
                model.closeTab(session)
            } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .opacity(selected || hovering ? 0.8 : 0)
            .help("Close the tab (⌘W): stops \(name)")
        }
        .onHover { hovering = $0 }
    }
}

/// A tab's look: a rounded chip, filled when it's the one shown.
@MainActor
private func tab<Label: View>(selected: Bool, help: String, action: @escaping () -> Void,
                              @ViewBuilder label: () -> Label) -> some View {
    HStack(spacing: 6) { label() }
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(.primary.opacity(selected ? 0.14 : 0)))
        .foregroundStyle(selected ? .primary : .secondary)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
}

/// The row of buttons under the terminal: the running program's common keys,
/// each showing what it types, so the buttons also teach the keys.
struct KeyBarView: View {
    @ObservedObject var session: LiveSession

    var body: some View {
        let bar = KeyBar.for(session.program)
        SideScroller(what: "keys") { keys(bar) }
            .font(.system(size: 11.5, design: .monospaced))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.top, 6)
            .padding(.bottom, 9)
    }

    private func keys(_ bar: KeyBar.Bar) -> some View {
        HStack(spacing: 4) {
            Text(bar.title)
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
            ForEach(bar.keys) { key in
                Button {
                    session.send(key.input)
                } label: {
                    HStack(spacing: 5) {
                        Text(key.label)
                        Text(key.shown).opacity(0.6)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.primary.opacity(0.12)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(key.careful ? AnyShapeStyle(.orange) : AnyShapeStyle(.primary))
                .help(key.help)
            }
        }
    }
}

/// Common keys for programs that take typed input, by program.
enum KeyBar {
    struct Key: Identifiable {
        var id: String { label }
        let label: String
        /// The keys as a person would press them.
        let shown: String
        /// The bytes sent to the program.
        let input: String
        /// Loses work (quit without saving): drawn in orange.
        var careful = false
        var help: String { "Types \(shown)" }
    }

    struct Bar {
        let title: String
        let keys: [Key]
    }

    private static let esc = "\u{1B}"
    private static func ctrl(_ c: Character) -> String {
        String(UnicodeScalar(UInt8(c.asciiValue! & 0x1F)))
    }

    private static let interrupt = Key(label: "Interrupt", shown: "⌃C", input: ctrl("c"))

    /// The program family a process name belongs to.
    private static func family(_ name: String) -> String? {
        let n = name.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if ["vim", "vi", "nvim", "view", "vimdiff", "gvim", "mvim"].contains(n) { return "vim" }
        if ["nano", "pico", "rnano"].contains(n) { return "nano" }
        if n.hasPrefix("emacs") { return "emacs" }
        if ["less", "more", "most"].contains(n) { return "less" }
        if n == "top" { return "top" }
        if n == "htop" { return "htop" }
        if n == "btop" || n == "btm" || n == "glances" { return "monitor" }
        if n.hasPrefix("python") || ["ipython", "node", "irb", "ruby", "lua", "ghci", "bc", "r", "julia",
                                      "swift", "scala", "deno", "bun", "php", "perl", "clojure", "ocaml"].contains(n) { return "repl" }
        if ["psql", "mysql", "mariadb", "pgcli", "mycli"].contains(n) { return "sql" }
        if ["sqlite3", "sqlite", "litecli"].contains(n) { return "sqlite" }
        if ["ssh", "mosh", "mosh-client", "et"].contains(n) { return "ssh" }
        if ["zsh", "bash", "sh", "fish", "dash", "ksh", "tcsh", "csh"].contains(n) { return "shell" }
        return nil
    }

    /// Whether ending `program` could lose something: an editor's unsaved
    /// changes, a REPL's or ssh session's state. Viewers (less, man, top)
    /// can be closed without asking; anything unrecognized asks. A shell
    /// depends on what it is running: LiveSession.mayLoseWork decides.
    static func mayLoseWork(_ program: String?) -> Bool {
        switch program.flatMap(family) {
        case "less", "top", "htop", "monitor", "shell": false
        default: true
        }
    }

    static func isShell(_ program: String?) -> Bool { program.flatMap(family) == "shell" }

    static func knows(_ name: String) -> Bool {
        guard let f = family(name) else { return false }
        return f != "shell"
    }

    static func `for`(_ program: String?) -> Bar {
        let title = program.map { $0.lowercased() } ?? ""
        switch program.flatMap(family) {
        case "vim":
            return Bar(title: title, keys: [
                Key(label: "Save", shown: ":w", input: esc + ":w\r"),
                Key(label: "Save and quit", shown: ":wq", input: esc + ":wq\r"),
                Key(label: "Quit without saving", shown: ":q!", input: esc + ":q!\r", careful: true),
                Key(label: "Undo", shown: "u", input: esc + "u"),
            ])
        case "nano":
            return Bar(title: title, keys: [
                Key(label: "Save", shown: "⌃O ⏎", input: ctrl("o") + "\r"),
                Key(label: "Exit", shown: "⌃X", input: ctrl("x")),
                Key(label: "Find", shown: "⌃W", input: ctrl("w")),
            ])
        case "emacs":
            return Bar(title: title, keys: [
                Key(label: "Save", shown: "⌃X ⌃S", input: ctrl("x") + ctrl("s")),
                Key(label: "Quit", shown: "⌃X ⌃C", input: ctrl("x") + ctrl("c")),
                Key(label: "Cancel", shown: "⌃G", input: ctrl("g")),
            ])
        case "less":
            return Bar(title: title, keys: [
                Key(label: "Quit", shown: "q", input: "q"),
                Key(label: "Search", shown: "/", input: "/"),
                Key(label: "Top", shown: "g", input: "g"),
                Key(label: "End", shown: "G", input: "G"),
            ])
        case "top":
            return Bar(title: title, keys: [
                Key(label: "Quit", shown: "q", input: "q"),
                Key(label: "Sort by CPU", shown: "o cpu", input: "ocpu\r"),
                Key(label: "Sort by memory", shown: "o mem", input: "omem\r"),
            ])
        case "htop":
            return Bar(title: title, keys: [
                Key(label: "Quit", shown: "q", input: "q"),
                Key(label: "Search", shown: "/", input: "/"),
                Key(label: "Sort by CPU", shown: "P", input: "P"),
                Key(label: "Sort by memory", shown: "M", input: "M"),
            ])
        case "monitor":
            return Bar(title: title, keys: [Key(label: "Quit", shown: "q", input: "q")])
        case "repl":
            return Bar(title: title, keys: [
                Key(label: "Exit", shown: "⌃D", input: ctrl("d")),
                interrupt,
                Key(label: "Clear", shown: "⌃L", input: ctrl("l")),
            ])
        case "sql":
            return Bar(title: title, keys: [Key(label: "Quit", shown: "\\q", input: "\\q\r"), interrupt])
        case "sqlite":
            return Bar(title: title, keys: [Key(label: "Quit", shown: ".quit", input: ".quit\r"), interrupt])
        case "ssh":
            return Bar(title: title, keys: [
                Key(label: "Disconnect", shown: "⏎ ~.", input: "\r~."),
                interrupt,
            ])
        case "shell":
            return Bar(title: title, keys: [Key(label: "Exit", shown: "⌃D", input: ctrl("d")), interrupt])
        default:
            return Bar(title: title, keys: [interrupt, Key(label: "End input", shown: "⌃D", input: ctrl("d"))])
        }
    }
}
