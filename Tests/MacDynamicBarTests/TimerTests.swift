import Foundation
import Testing

@testable import MacDynamicBar

@Test @MainActor func timerStartsPausesResumesAndCancels() {
  var clock = Date(timeIntervalSince1970: 1000)
  let timer = IslandTimer(now: { clock })
  timer.start(0)
  #expect(timer.phase == .idle)
  timer.start(300)
  #expect(timer.phase == .running(end: clock.addingTimeInterval(300)))
  clock += 100
  timer.pause()
  #expect(timer.phase == .paused(remaining: 200))
  clock += 1000  // paused time does not count down
  timer.resume()
  #expect(timer.phase == .running(end: clock.addingTimeInterval(200)))
  timer.cancel()
  #expect(timer.phase == .idle)
}

@Test @MainActor func timerAlertsOnceAndOnlyWhileRunning() {
  let timer = IslandTimer()
  var alerts = 0
  timer.onFinish = { alerts += 1 }
  timer.finish()
  timer.start(60)
  timer.pause()
  timer.finish()
  #expect(alerts == 0)
  timer.resume()
  timer.finish()
  timer.finish()
  #expect(alerts == 1)
  #expect(timer.phase == .idle)
}

@Test @MainActor func timerAppearsAsIslandActivityUntilCancelled() {
  let store = ActivityStore()
  store.timer.start(90)
  #expect(store.primary?.id == IslandTimer.activityID)
  #expect(store.primary?.countdownEnd != nil)
  store.timer.pause()
  #expect(store.primary?.detail == "Paused")
  #expect(store.primary?.countdownEnd == nil)
  store.timer.cancel()
  #expect(store.entries.isEmpty)
}

@Test func timerFormatRoundsUpAndShowsHours() {
  #expect(IslandTimer.format(0) == "0:00")
  #expect(IslandTimer.format(59.2) == "1:00")
  #expect(IslandTimer.format(300) == "5:00")
  #expect(IslandTimer.format(3661) == "1:01:01")
}

@Test @MainActor func timerSettingPersistsAndControlsTheTimerPage() throws {
  let suite = "MinnowTimerSetting.\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  let settings = MinnowSettings(defaults: defaults)
  #expect(settings.timerEnabled)
  let state = IslandState()
  state.page = .timer
  #expect(state.effectivePage(settings) == .timer)
  #expect(settings.contentHeight(for: .music) == settings.configuration.expandedContentHeight + 28)
  settings.timerEnabled = false
  #expect(!MinnowSettings(defaults: defaults).timerEnabled)
  #expect(state.effectivePage(settings) != .timer)
  #expect(settings.contentHeight(for: .music) == settings.configuration.expandedContentHeight)
  settings.mediaEnabled = false
  settings.timerEnabled = true
  state.page = .music
  #expect(state.effectivePage(settings) == .timer)  // only page left with content
}
