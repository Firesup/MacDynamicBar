import Foundation
import SwiftUI

/// Minnow's own countdown. macOS offers no public API to read or drive the Clock app's timers.
@MainActor final class IslandTimer: ObservableObject {
  enum Phase: Equatable {
    case idle
    case running(end: Date)
    case paused(remaining: TimeInterval)
  }

  static let activityID = "minnow.timer"
  @Published private(set) var phase = Phase.idle
  var onFinish: (@MainActor () -> Void)?
  private var alarm: Task<Void, Never>?
  private let now: () -> Date

  init(now: @escaping () -> Date = { .now }) { self.now = now }

  func start(_ duration: TimeInterval) {
    guard duration.isFinite, duration > 0 else { return }
    run(until: now().addingTimeInterval(duration))
  }

  func pause() {
    guard case .running(let end) = phase else { return }
    alarm?.cancel()
    phase = .paused(remaining: max(1, end.timeIntervalSince(now())))
  }

  func resume() {
    guard case .paused(let remaining) = phase else { return }
    run(until: now().addingTimeInterval(remaining))
  }

  func cancel() {
    alarm?.cancel()
    phase = .idle
  }

  func finish() {
    guard case .running = phase else { return }
    alarm?.cancel()
    phase = .idle
    onFinish?()
  }

  private func run(until end: Date) {
    alarm?.cancel()
    phase = .running(end: end)
    alarm = Task { @MainActor [weak self] in
      // Task.sleep uses the continuous clock, so time asleep still counts toward the deadline.
      do { try await Task.sleep(for: .seconds(max(0, end.timeIntervalSince(self?.now() ?? end)))) }
      catch { return }
      self?.finish()
    }
  }

  func activity(for phase: Phase) -> IslandActivity? {
    switch phase {
    case .idle: nil
    case .running(let end):
      IslandActivity(
        id: Self.activityID, title: "Timer", detail: "Running",
        compact: Self.format(end.timeIntervalSince(now())), symbol: "timer", countdownEnd: end)
    case .paused(let remaining):
      IslandActivity(
        id: Self.activityID, title: "Timer", detail: "Paused",
        compact: Self.format(remaining), symbol: "pause.circle")
    }
  }

  nonisolated static func format(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.up)))
    let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
  }
}

/// Live countdown when there is a deadline, so the view needs no per-second updates.
struct CountdownText: View {
  let end: Date?
  let fallback: String
  init(_ activity: IslandActivity) { (end, fallback) = (activity.countdownEnd, activity.compact) }
  init(end: Date) { (self.end, fallback) = (end, "0:00") }
  var body: some View {
    let now = Date.now
    if let end, end > now {
      Text(timerInterval: now...end, countsDown: true)
    } else {
      Text(fallback)
    }
  }
}

struct TimerView: View {
  @ObservedObject var timer: IslandTimer
  @State private var minutes = 5
  private let presets = [1, 3, 5, 10, 15, 30]

  var body: some View {
    VStack(spacing: 12) {
      switch timer.phase {
      case .idle:
        HStack(spacing: 6) {
          ForEach(presets, id: \.self) { preset in
            Button("\(preset) min") { timer.start(TimeInterval(preset * 60)) }
              .buttonStyle(.plain).font(.system(size: 12, weight: .semibold))
              .padding(.horizontal, 9).padding(.vertical, 5)
              .background(.white.opacity(0.13), in: Capsule())
              .accessibilityLabel("Start \(preset) minute timer")
          }
        }
        HStack(spacing: 12) {
          Stepper("\(minutes) min", value: $minutes, in: 1...600)
            .font(.system(size: 13, weight: .semibold)).monospacedDigit()
          Button("Start") { timer.start(TimeInterval(minutes * 60)) }
        }
      case .running(let end):
        countdown(CountdownText(end: end))
        controls(primary: ("Pause", "pause.fill", timer.pause))
      case .paused(let remaining):
        countdown(Text(IslandTimer.format(remaining)))
        controls(primary: ("Resume", "play.fill", timer.resume))
      }
    }
    .foregroundStyle(.white)
    .padding(.horizontal, 26).padding(.vertical, 12)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private func countdown(_ text: some View) -> some View {
    text.font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
      .accessibilityLabel("Time remaining")
  }

  private func controls(primary: (String, String, @MainActor () -> Void)) -> some View {
    HStack(spacing: 14) {
      Button(action: primary.2) { Label(primary.0, systemImage: primary.1) }
      Button(role: .cancel, action: timer.cancel) { Label("Cancel", systemImage: "xmark") }
    }.font(.system(size: 12, weight: .semibold))
  }
}
