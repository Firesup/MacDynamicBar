import AppKit
import Combine
import ServiceManagement
import SwiftUI

// MARK: - Native Settings Window

enum SettingsPage: String, CaseIterable, Identifiable {
  case general, playback, today, shelf, appearance, events, musicScene
  var id: String { rawValue }
  var title: String {
    switch self {
    case .shelf: "Shelf"
    case .today: "Today"
    case .general: "General"
    case .playback: "Media"
    case .appearance: "Appearance"
    case .events: "Events"
    case .musicScene: "Lock Screen"
    }
  }
  var symbol: String {
    switch self {
    case .shelf: "tray"
    case .today: "calendar"
    case .general: "gearshape"
    case .playback: "play.fill"
    case .appearance: "paintpalette"
    case .events: "bell.badge"
    case .musicScene: "moon.stars"
    }
  }
  var color: Color {
    switch self {
    case .general: .gray
    case .playback: .pink
    case .today: .red
    case .shelf: .blue
    case .appearance: .purple
    case .events: .orange
    case .musicScene: .indigo
    }
  }
  var keywords: String {
    switch self {
    case .shelf: "files drag drop thumbnails bookmark airdrop share tray"
    case .today: "calendar reminders lists connect permissions agenda overdue undated"
    case .musicScene: "lockscreen scene lyrics artwork clock widgets weather preview"
    case .events: "popups airpods headphones connection battery charging power preview alerts timer countdown"
    case .general: "launch login startup display visibility fullscreen menu hover haptic reset"
    case .playback:
      "music spotify source heart shuffle repeat artwork explicit waveform pause hide scrub eq"
    case .appearance:
      "glass blur opacity sizing notch width height motion gradient pill shape layout tint text contrast"
    }
  }
}

@MainActor
final class SettingsNavigation: ObservableObject {
  @Published var selected: SettingsPage? = .general
}

@MainActor
final class MinnowSettingsWindow: NSWindowController {
  init(settings: MinnowSettings, coordinator: IslandCoordinator) {
    let window = NSWindow(
      contentRect: CGRect(x: 0, y: 0, width: 860, height: 730),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    window.title = "Minnow Settings"
    window.minSize = CGSize(width: 740, height: 520)
    window.isReleasedWhenClosed = false
    window.toolbarStyle = .unified
    window.titlebarAppearsTransparent = true
    window.backgroundColor = NSColor.windowBackgroundColor
    window.setFrameAutosaveName("MinnowSettingsWindow")
    window.contentView = NSHostingView(
      rootView: MinnowSettingsView(settings: settings, coordinator: coordinator))
    if !window.setFrameUsingName("MinnowSettingsWindow") { window.center() }
    super.init(window: window)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
  func open() {
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
}

struct MinnowSettingsView: View {
  @ObservedObject var settings: MinnowSettings
  let coordinator: IslandCoordinator
  @StateObject private var navigation = SettingsNavigation()
  @StateObject private var login = LoginItemSettings()
  @StateObject private var displays = DisplaySettings()
  @ObservedObject private var spotify = SpotifyAccount.shared
  @State private var search = ""
  @State private var confirmReset = false

  private var pages: [SettingsPage] {
    SettingsPage.allCases.filter {
      search.isEmpty || ($0.title + " " + $0.keywords).localizedCaseInsensitiveContains(search)
    }
  }
  private var page: SettingsPage { navigation.selected ?? .general }

  var body: some View {
    NavigationSplitView {
      VStack(spacing: 18) {
        HStack(spacing: 10) {
          SettingsIconTile(symbol: "fish.fill", color: .teal, size: 36)
          Text("Minnow").font(.headline)
          Spacer()
        }.padding(.top, 20)
        HStack {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Search settings", text: $search).textFieldStyle(.plain)
            .accessibilityLabel("Search settings")
          if !search.isEmpty {
            Button {
              search = ""
            } label: {
              Image(systemName: "xmark.circle.fill")
            }.buttonStyle(.plain)
          }
        }.padding(10).background(.white.opacity(0.06), in: Capsule())
        List(selection: $navigation.selected) {
          ForEach(pages) { item in
            HStack(spacing: 10) {
              SettingsIconTile(symbol: item.symbol, color: item.color)
              Text(item.title).font(.system(size: 13, weight: .medium))
            }.padding(.vertical, 3).tag(item)
          }
        }.listStyle(.sidebar).scrollContentBackground(.hidden)
        Spacer(minLength: 0)
        Text("Minnow V1").font(.caption).foregroundStyle(.tertiary).padding(.bottom, 16)
      }.padding(.horizontal, 14)
        .background(.ultraThinMaterial)
        .navigationSplitViewColumnWidth(min: 205, ideal: 220, max: 250)
    } detail: {
      VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 12) {
          SettingsIconTile(symbol: page.symbol, color: page.color, size: 34)
          Text(page.title).font(.system(size: 26, weight: .bold))
        }.padding(.horizontal, 30).padding(.vertical, 22)
        ScrollView {
          VStack(alignment: .leading, spacing: 24) {
            if pages.isEmpty {
              ContentUnavailableView.search(text: search)
            } else {
              switch page {
              case .general: general
              case .playback: playback
              case .appearance: appearance
              case .shelf: ShelfSettingsView(settings: settings, shelf: coordinator.shelf)
              case .today: TodaySettingsView(settings: settings, today: coordinator.widgets.today)
              case .events: events
              case .musicScene: musicSceneSettings
              }
            }
          }.padding(.horizontal, 28).padding(.bottom, 28)
            .frame(maxWidth: 700, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
      }.frame(minWidth: 460, maxWidth: .infinity, maxHeight: .infinity)
        .background {
          // A soft wash of the page's colour from the top, fading into the window.
          ZStack(alignment: .top) {
            Color(nsColor: .windowBackgroundColor).opacity(0.9)
            LinearGradient(colors: [page.color.opacity(0.16), .clear], startPoint: .top, endPoint: .bottom)
              .frame(height: 220)
          }.ignoresSafeArea().animation(.easeInOut(duration: 0.3), value: page)
        }
    }
    .preferredColorScheme(.dark)
    .tint(.blue)
    .toggleStyle(.switch)
    .controlSize(.small)
    .onAppear {
      login.refresh()
      displays.refresh()
    }
    .onChange(of: search) { _, _ in
      if !pages.contains(page) { navigation.selected = pages.first }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification))
    { _ in login.refresh() }
    .onReceive(
      NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
    ) { _ in displays.refresh() }
    .confirmationDialog("Reset Minnow preferences?", isPresented: $confirmReset) {
      Button("Reset Settings", role: .destructive) { settings.resetPreferences() }
    } message: {
      Text(
        "Restores appearance and player preferences. Your Spotify connection and macOS login-item registration are kept."
      )
    }
  }

  private var general: some View {
    Group {
      VStack(spacing: 10) {
        Image(systemName: "fish.fill").font(.system(size: 34, weight: .semibold)).foregroundStyle(.white)
          .frame(width: 78, height: 78)
          .background(
            LinearGradient(colors: [.teal, .blue], startPoint: .topLeading, endPoint: .bottomTrailing),
            in: Circle())
          .shadow(color: .teal.opacity(0.4), radius: 12, y: 4)
        Text("A little space for your music.").font(.title3.bold())
      }.frame(maxWidth: .infinity).padding(.vertical, 10)
      SettingsCard {
        Toggle("Launch at Login", isOn: Binding(get: { login.enabled }, set: login.setEnabled))
          .disabled(!login.isBundled)
        Divider()
        Toggle("Open Settings on Launch", isOn: $settings.openSettingsOnLaunch)
        if login.requiresApproval {
          Button("Allow in System Settings…") { SMAppService.openSystemSettingsLoginItems() }
        }
        if let error = login.error { note(error, color: .orange) }
        if !login.isBundled { note("Launch the bundled Minnow.app to enable launch at login.") }
      }
      SettingsGroup("Display") {
        Picker(selection: displaySelection) {
          Text("Automatic · Built-in Preferred").tag("automatic")
          Text("All Displays").tag("all")
          Text("Main Display").tag("main")
          ForEach(displays.displays) { display in Text(display.name).tag(display.id) }
          if settings.display != "automatic", settings.display != "main",
            !displays.displays.contains(where: { $0.id == settings.display })
          {
            Text("Disconnected · Automatic Fallback").tag(settings.display)
          }
        } label: {
          Label("Display", systemImage: "display")
        }
        Divider()
        Button("Reposition Island") { coordinator.reposition() }
      }
      SettingsGroup(
        "Visibility",
        caption: "With the menu bar icon hidden, reopen Minnow from Finder to reach Settings."
      ) {
        Toggle("Enable Island", isOn: $settings.islandEnabled)
        Divider()
        Toggle("Hide in Fullscreen", isOn: $settings.hideFullscreen)
          .help("Hide on displays with a full-screen window. The island always hides in Mission Control and App Exposé.")
        Divider()
        Toggle("Menu Bar Icon", isOn: $settings.showMenuBar)
        Divider()
        ComingSoonToggle("Hide from Screen Capture")
      }
      SettingsGroup("Behaviour") {
        Toggle("Haptic Touch", isOn: $settings.haptics)
        Divider()
        Toggle("Slight Hover Expansion", isOn: $settings.slightHover).disabled(
          settings.expandOnHover)
        Divider()
        Toggle("Expand on Hover", isOn: $settings.expandOnHover)
        note("Expand on Hover overrides Slight Hover Expansion.")
      }
      SettingsCard {
        Button("Reset All Settings", role: .destructive) { confirmReset = true }
          .frame(maxWidth: .infinity)
      }
    }
  }

  private var musicSceneSettings: some View {
    VStack(spacing: 20) {
      SettingsGroup("Lock Screen Player", caption: "Lock your Mac to see it.") {
        Toggle("Lock Screen Player", isOn: $settings.lockScreenPlayer)
        Divider()
        Picker("Card Appearance", selection: $settings.lockScreenCardAppearance) {
          ForEach(LockScreenCardAppearance.allCases, id: \.self) { appearance in
            Text(appearance.title).tag(appearance)
          }
        }
        LockScreenStatusView(controller: coordinator.lockScreen)
      }
      SettingsGroup("Lyrics", comingSoon: true) {
        Toggle("Lock Screen Lyrics", isOn: .constant(false))
        Divider()
        Button("Open Music Scene Preview…") {}
      }
      SettingsGroup("Widgets", comingSoon: true) {
        Toggle("Mac Battery", isOn: .constant(false))
        Divider()
        Toggle("Weather", isOn: .constant(false))
        Divider()
        Toggle("Calendar", isOn: .constant(false))
        Divider()
        Toggle("Reminders", isOn: .constant(false))
        Divider()
        Toggle("Timer", isOn: .constant(false))
      }
    }
  }

  private var events: some View {
    VStack(spacing: 20) {
      SettingsGroup("AirPods") {
        Toggle("AirPods Connections", isOn: $settings.airPodsPopups)
        AirPodsMonitorStatus(monitor: coordinator.airPods)
        AirPodsConnectionsView(outputs: coordinator.session.outputs)
        Divider()
        Button("Preview AirPods Connection") { coordinator.preview(.airPods) }
      }
      SettingsGroup("System Feedback") {
        Toggle("Brightness Key HUD", isOn: $settings.brightnessHUD)
        Button("Preview Volume HUD") { coordinator.preview(.hud) }
      }
      SettingsGroup("Timer") {
        Toggle("Timer in Island", isOn: $settings.timerEnabled)
        Divider()
        Button("Preview Timer Done") { coordinator.preview(.timer) }
      }
      SettingsGroup("Phone Calls", comingSoon: true) {
        Toggle("Incoming Calls", isOn: .constant(false))
      }
      SettingsGroup("Live Activities", comingSoon: true) {
        Toggle("Show Activities", isOn: .constant(false))
      }
      SettingsGroup("Presentation") {
        SettingsSlider(
          title: "Collapse After", value: $settings.popupDuration, range: 1...10, suffix: "s")
        Button("Preview Notification") { coordinator.preview(.notification) }
        Button("Dismiss Current Popup") { coordinator.popups.dismiss() }
      }
    }
  }

  private var playback: some View {
    Group {
      SettingsCard { Toggle("Media Player", isOn: $settings.mediaEnabled) }
      SettingsGroup(
        "Source",
        caption: "Auto follows whichever player started most recently."
      ) {
        HStack(spacing: 10) {
          ForEach(SourcePreference.allCases) { source in
            SourceChoice(source: source, selected: settings.source == source) {
              settings.source = source
            }
          }
        }
      }
      SettingsGroup("Left Button") {
        HStack(spacing: 8) {
          actionChoice("heart.fill", "Like Song", action: .like)
          actionChoice("shuffle", "Shuffle", action: .shuffle)
          actionChoice("repeat", "Repeat Song", action: .replay)
          choice("nosign", title: "None", selected: !settings.showLeftButton) {
            settings.showLeftButton = false
          }
        }
      }
      SettingsGroup("Appearance") {
        Toggle("Show Album Artwork", isOn: $settings.artwork)
        Divider()
        Toggle("Animate Artwork", isOn: $settings.animateArtwork).disabled(!settings.artwork)
        Divider()
        Toggle("Explicit Tag", isOn: $settings.explicitTag)
        Divider()
        Toggle("Explicit Color Match", isOn: $settings.explicitColor).disabled(
          !settings.explicitTag)
        note("Explicit tags need a connected Spotify account.")
        Divider()
        Toggle("Heart Matches Song Color", isOn: $settings.heartSongColor)
      }
      SettingsGroup("Waveform") {
        Toggle("Live Waveform", isOn: $settings.audioReactive)
        Button("Retry Audio Capture") { coordinator.retryCapture() }
        AudioCaptureStatusView(audio: coordinator.session.audio)
        PlayerAccessoryDiagnostics(accessories: coordinator.session.accessories)
      }
      SettingsGroup("Behaviour") {
        Toggle("Collapse on Pause", isOn: $settings.collapseOnPause)
        if settings.collapseOnPause {
          SettingsSlider(
            title: "Collapse After", value: $settings.collapseDelay, range: 0...30, suffix: "s")
        }
        Divider()
        Picker("Hide After Pausing", selection: pauseHideSelection) {
          Text("Never").tag(-1.0)
          Text("Instant").tag(0.0)
          ForEach([3.0, 5, 10, 15, 30, 60, 120], id: \.self) { value in
            Text("\(Int(value)) seconds").tag(value)
          }
          if settings.hideOnPause, ![0.0, 3, 5, 10, 15, 30, 60, 120].contains(settings.hideDelay) {
            Text("\(Int(settings.hideDelay)) seconds").tag(settings.hideDelay)
          }
        }
        Divider()
        Toggle("Collapse After Seeking", isOn: $settings.collapseAfterScrub)
      }
      SettingsGroup("Equalizer", comingSoon: true) {
        Toggle("EQ", isOn: .constant(false))
      }
      SettingsGroup("Spotify Account (Advanced)") {
        LabeledContent("Connection", value: spotify.isConnected ? "Connected" : "Not Connected")
        note(spotify.status)
        HStack {
          Button(spotify.isConnecting ? "Connecting…" : "Connect Spotify…") {
            spotify.showConnectionPrompt()
          }
          .disabled(spotify.isConnecting)
          if spotify.isConnected { Button("Disconnect") { spotify.disconnect() } }
        }
        note("Optional. Only needed for Liked Songs and explicit tags.")
      }
    }
  }

  private var appearancePreviewFill: AnyShapeStyle {
    if settings.appearanceLayout == .softGradient {
      return AnyShapeStyle(
        LinearGradient(
          stops: [
            .init(color: .black, location: 0), .init(color: .black, location: 0.3),
            .init(
              color: .black.opacity(
                SoftGradientAppearance.bottomOpacity(
                  visibility: settings.gradientVisibility, expansion: 1, reduceTransparency: false)),
              location: 1),
          ], startPoint: .top, endPoint: .bottom))
    }
    return AnyShapeStyle(
      settings.appearanceLayout == .glassInset
        ? Color.black
        : (settings.glass || settings.backgroundBlur
          ? Color.white.opacity(0.09) : Color.black.opacity(settings.opacity)))
  }

  private var appearance: some View {
    Group {
      VStack(spacing: 14) {
        IslandPreviewOutline(shape: settings.islandShape)
          .fill(appearancePreviewFill)
          .overlay {
            if settings.appearanceLayout == .glassInset {
              RoundedRectangle(cornerRadius: 17)
                .fill(.ultraThinMaterial)
                .overlay(
                  RoundedRectangle(cornerRadius: 17).stroke(.white.opacity(0.18), lineWidth: 0.75)
                )
                .padding(8)
            }
          }
          .overlay {
            HStack(spacing: 16) {
              Image(systemName: "music.note").font(.title2).foregroundStyle(.pink)
              VStack(alignment: .leading, spacing: 4) {
                Text("Your music, at a glance").font(.headline)
                Text("Minnow").font(.caption).foregroundStyle(.secondary)
              }
              Spacer()
              Image(systemName: "waveform").foregroundStyle(.pink)
            }.padding(22)
          }
          .frame(height: 96)
          .overlay(IslandPreviewOutline(shape: settings.islandShape).stroke(.white.opacity(0.08)))
      }.padding(.vertical, 5)
      SettingsGroup("Layout") {
        Picker("Island Layout", selection: $settings.appearanceLayout) {
          ForEach(IslandAppearanceLayout.allCases) { layout in
            Text(layout.title).tag(layout)
          }
        }.pickerStyle(.segmented)
        Divider()
        Picker("Island Shape", selection: $settings.islandShape) {
          ForEach(IslandShape.allCases) { shape in Text(shape.title).tag(shape) }
        }.pickerStyle(.segmented)
      }
      SettingsGroup(settings.appearanceLayout == .softGradient ? "Gradient" : "Glass") {
        if settings.appearanceLayout == .standard {
          Toggle("Liquid Glass View", isOn: $settings.glass)
          Divider()
        }
        if settings.appearanceLayout == .softGradient {
          SettingsSlider(
            title: "Background Visibility", value: $settings.gradientVisibility,
            range: 0...0.85, suffix: "%", multiplier: 100)
          HStack {
            Text("Solid")
            Spacer()
            Text("More Background")
          }.font(.caption).foregroundStyle(.secondary)
        } else {
          SettingsSlider(
            title: settings.appearanceLayout == .glassInset || settings.glass
              ? "Glass Tint" : "Background Opacity",
            value: $settings.opacity, range: 0.35...1, suffix: "%", multiplier: 100)
          HStack {
            Text("Clear")
            Spacer()
            Text("Dark")
          }.font(.caption).foregroundStyle(.secondary)
        }
        Toggle("Album Colour Glass", isOn: $settings.notchAlbumGlass)
          .toggleStyle(.switch)
        if settings.appearanceLayout == .standard {
          Divider()
          Toggle("Background Blur", isOn: $settings.backgroundBlur).disabled(settings.glass)
        }
      }
      SettingsGroup("Sizing") {
        Toggle("Automatic Sizing", isOn: $settings.automaticSizing)
        if !settings.automaticSizing {
          Divider()
          SettingsSlider(
            title: "Compact Side Width", value: $settings.compactWing, range: 20...60, suffix: "pt")
          SettingsSlider(
            title: "Expanded Width", value: $settings.expandedWidth,
            range: MinnowSettings.expandedWidthRange, suffix: "pt",
            onEditingChanged: previewExpandedSize)
          SettingsSlider(
            title: "Expanded Height", value: $settings.expandedHeight,
            range: MinnowSettings.expandedHeightRange, suffix: "pt",
            onEditingChanged: previewExpandedSize)
          note(
            "Dragging a size slider opens the island so you can see the result. Click anywhere else to close it. Below 100 pt, music and live activities fit on a single row."
          )
        }
      }
    }
  }

  private func previewExpandedSize(_ editing: Bool) {
    if editing { coordinator.previewExpandedSize() }
  }
  private var displaySelection: Binding<String> {
    Binding(
      get: { settings.allDisplays ? "all" : settings.display },
      set: { value in
        settings.allDisplays = value == "all"
        if value != "all" { settings.display = value }
      })
  }
  private var pauseHideSelection: Binding<Double> {
    Binding(
      get: { settings.hideOnPause ? settings.hideDelay : -1 },
      set: { value in
        settings.hideOnPause = value >= 0
        if value >= 0 { settings.hideDelay = value }
      })
  }
  private func note(_ text: String, color: Color = .secondary) -> some View {
    Text(text).font(.system(size: 11)).foregroundStyle(color).fixedSize(
      horizontal: false, vertical: true)
  }
  private func actionChoice(_ symbol: String, _ title: String, action: PlayerAction) -> some View {
    choice(symbol, title: title, selected: settings.showLeftButton && settings.leftAction == action)
    {
      settings.leftAction = action
      settings.showLeftButton = true
    }
  }
  private func choice(_ symbol: String, title: String, selected: Bool, action: @escaping () -> Void)
    -> some View
  {
    Button(action: action) {
      Image(systemName: symbol).font(.system(size: 19, weight: .semibold))
        .frame(maxWidth: .infinity).frame(height: 46)
        .background(.white.opacity(selected ? 0.16 : 0.04), in: RoundedRectangle(cornerRadius: 13))
        .overlay(
          RoundedRectangle(cornerRadius: 13).stroke(
            .white.opacity(selected ? 0.4 : 0.09), lineWidth: selected ? 2 : 1))
    }.buttonStyle(.plain).help(title).accessibilityLabel(title)
      .accessibilityValue(selected ? "Selected" : "Not Selected")
  }
}

struct SettingsSlider: View {
  let title: String
  @Binding var value: Double
  let range: ClosedRange<Double>
  let suffix: String
  var multiplier = 1.0
  var onEditingChanged: (Bool) -> Void = { _ in }
  var body: some View {
    VStack(alignment: .leading, spacing: 7) {
      HStack {
        Text(title)
        Spacer()
        Text("\(Int((value * multiplier).rounded())) \(suffix)")
          .monospacedDigit().foregroundStyle(.secondary)
      }
      Slider(value: $value, in: range, onEditingChanged: onEditingChanged)
        .accessibilityLabel(title)
    }.padding(.vertical, 3)
  }
}

private struct AirPodsMonitorStatus: View {
  @ObservedObject var monitor: AirPodsMonitor
  var body: some View {
    Text(monitor.status).font(.caption).foregroundStyle(.secondary)
      .frame(maxWidth: .infinity, alignment: .leading)
  }
}
