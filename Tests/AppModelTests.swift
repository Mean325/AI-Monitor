import AppKit
import SwiftUI
import XCTest

@testable import CodexLinxDisplay

final class AppModelTests: XCTestCase {
  @MainActor
  func testGlassPopupsSupportLightAndDarkAppearance() throws {
    let suite = "GlassAppearanceTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(defaults: defaults)
    for dark in [false, true] {
        let view = MenuBarContentView(model: model)
          .environment(\.colorScheme, dark ? .dark : .light)
        let image = try XCTUnwrap(ImageRenderer(content: view).nsImage)
        XCTAssertEqual(image.size.width, 320)
        XCTAssertGreaterThan(image.size.height, 200)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
        let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
          uniformTypeIdentifier: "public.png")
        attachment.name = "Glass-popup-\(dark ? "dark" : "light")"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
  }

  @MainActor
  func testLinxSwitchOnlyControlsPushWhileUsageAndActivityKeepUpdating() async throws {
    let suite = "LinxMasterSwitchTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let codexClient = FakeCodexClient()
    let imageClient = FakeImageClient()
    let monitor = FakeCodexActivityMonitor()
    let model = AppModel(
      defaults: defaults,
      codexClient: codexClient,
      imageAPIClient: imageClient,
      activityMonitor: monitor
    )

    XCTAssertTrue(model.isLinxEnabled)
    model.setLinxEnabled(false)
    XCTAssertFalse(AppModel(defaults: defaults).isLinxEnabled)

    model.setRefreshInterval(1)
    model.start()
    let startupRefreshed = await waitUntil { model.snapshot != nil && !model.isSyncing }
    XCTAssertTrue(startupRefreshed)
    XCTAssertEqual(model.usageQueryState, .succeeded)
    XCTAssertNotNil(model.lastRefreshDate)
    XCTAssertEqual(model.statusText, "用量已刷新")
    let automaticRefreshCompleted = await waitUntil { await codexClient.fetchCount >= 2 }
    XCTAssertTrue(automaticRefreshCompleted)
    let disabledFetchCount = await codexClient.fetchCount
    let disabledUploadCount = await imageClient.uploadCount
    XCTAssertGreaterThanOrEqual(disabledFetchCount, 2)
    XCTAssertEqual(disabledUploadCount, 0)
    XCTAssertNil(model.lastPushRequest)

    monitor.send(.running)
    XCTAssertEqual(model.selectedActivityState, .running)
    model.refreshOnly()
    let manualRefreshCompleted = await waitUntil {
      await codexClient.fetchCount > disabledFetchCount && !model.isSyncing
    }
    XCTAssertTrue(manualRefreshCompleted)

    model.setLinxEnabled(true)
    let syncCompleted = await waitUntil {
      let fetchCount = await codexClient.fetchCount
      let uploadCount = await imageClient.uploadCount
      return fetchCount > disabledFetchCount && uploadCount == 1
    }
    XCTAssertTrue(syncCompleted)
    XCTAssertTrue(AppModel(defaults: defaults).isLinxEnabled)

    model.setLinxEnabled(false)
    let fetchCountBeforeNextRefresh = await codexClient.fetchCount
    let refreshAfterDisablingCompleted = await waitUntil {
      await codexClient.fetchCount > fetchCountBeforeNextRefresh && !model.isSyncing
    }
    XCTAssertTrue(refreshAfterDisablingCompleted)
    let finalUploadCount = await imageClient.uploadCount
    XCTAssertEqual(finalUploadCount, 1)
  }

  @MainActor
  func testScheduledPushResendsUnchangedUsageCard() async throws {
    let suite = "LinxScheduledPushTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let imageClient = FakeImageClient()
    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: imageClient,
      activityMonitor: FakeCodexActivityMonitor()
    )
    defer { model.setDisplayMode(.customImage) }

    model.start()
    let initialUploadCompleted = await waitUntil { model.lastUploadDate != nil }
    XCTAssertTrue(initialUploadCompleted)
    let initialUploadDate = try XCTUnwrap(model.lastUploadDate)
    let initialImage = await imageClient.lastUploadedImage

    model.setRefreshInterval(1)
    let scheduledUploadCompleted = await waitUntil {
      (model.lastUploadDate ?? .distantPast) > initialUploadDate
    }
    XCTAssertTrue(scheduledUploadCompleted)
    let uploadCount = await imageClient.uploadCount
    XCTAssertEqual(uploadCount, 2)
    let scheduledImage = await imageClient.lastUploadedImage
    XCTAssertEqual(scheduledImage, initialImage)
  }

  @MainActor
  func testChangingAIRefreshesPopupUsageWhenPushStartsDisabled() async throws {
    let suite = "LinxDisabledAISelectionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "linxEnabled")
    let imageClient = FakeImageClient()
    let gemini = FakeCodexActivityMonitor()
    let model = AppModel(defaults: defaults, codexClient: FakeCodexClient(),
      imageAPIClient: imageClient, activityMonitor: FakeCodexActivityMonitor(),
      geminiUsageClient: FakeGeminiClient(), geminiActivityMonitor: gemini)

    model.start()
    let initialRefreshed = await waitUntil { model.snapshot != nil && !model.isSyncing }
    XCTAssertTrue(initialRefreshed)
    model.setSelectedAI(.gemini)
    let geminiRefreshed = await waitUntil { model.geminiSnapshot != nil && !model.isSyncing }
    XCTAssertTrue(geminiRefreshed)
    gemini.send(.awaitingUserInput)
    XCTAssertEqual(model.presentedAIMode, .gemini)
    XCTAssertEqual(model.selectedActivityState, .awaitingUserInput)
    XCTAssertEqual(model.usageQueryState, .succeeded)
    let uploadCount = await imageClient.uploadCount
    XCTAssertEqual(uploadCount, 0)
    XCTAssertNil(model.lastPushRequest)
  }

  @MainActor
  func testFailedUsageQueryReportsErrorWhenPushIsDisabled() async throws {
    let suite = "LinxDisabledQueryFailureTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "linxEnabled")
    let imageClient = FakeImageClient()
    let model = AppModel(defaults: defaults, codexClient: FailingCodexClient(),
      imageAPIClient: imageClient)

    await model.synchronize(upload: true, forceUpload: true)

    XCTAssertEqual(model.usageQueryState, .failed)
    XCTAssertEqual(model.lastError, "测试查询失败")
    XCTAssertEqual(model.statusText, "同步失败")
    let uploadCount = await imageClient.uploadCount
    XCTAssertEqual(uploadCount, 0)
  }

  @MainActor
  func testDisablingPushStopsPendingNetworkRetry() async throws {
    let suite = "LinxDisabledRetryTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let imageClient = FlakyLocalNetworkImageClient(failuresBeforeSuccess: 1)
    let model = AppModel(defaults: defaults, codexClient: FakeCodexClient(),
      imageAPIClient: imageClient, localNetworkRetryDelayNanoseconds: 300_000_000)

    let sync = Task { await model.synchronize(upload: true, forceUpload: true) }
    let firstUploadAttempted = await waitUntil { await imageClient.uploadCount == 1 }
    XCTAssertTrue(firstUploadAttempted)
    model.setLinxEnabled(false)
    await sync.value

    let uploadCount = await imageClient.uploadCount
    XCTAssertEqual(uploadCount, 1)
    XCTAssertEqual(model.usageQueryState, .succeeded)
    XCTAssertEqual(model.keyboardConnectionState, .disconnected)
  }

  @MainActor
  func testOnlySelectedAIMonitorRuns() throws {
    let suite = "SelectedMonitorTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let codex = FakeCodexActivityMonitor()
    let claude = FakeCodexActivityMonitor()
    let qoder = FakeCodexActivityMonitor()
    let grok = FakeCodexActivityMonitor()
    let gemini = FakeCodexActivityMonitor()
    let model = AppModel(defaults: defaults, codexClient: FakeCodexClient(),
      imageAPIClient: FakeImageClient(), activityMonitor: codex,
      claudeActivityMonitor: claude, qoderActivityMonitor: qoder, grokActivityMonitor: grok,
      geminiActivityMonitor: gemini)
    model.start()
    XCTAssertTrue(codex.isStarted)
    XCTAssertFalse(claude.isStarted)
    XCTAssertFalse(qoder.isStarted)
    XCTAssertFalse(grok.isStarted)
    XCTAssertFalse(gemini.isStarted)
    model.setSelectedAI(.gemini)
    XCTAssertFalse(codex.isStarted)
    XCTAssertTrue(gemini.isStarted)
    model.setSelectedAI(.grok)
    XCTAssertFalse(gemini.isStarted)
    XCTAssertTrue(grok.isStarted)
    model.setDisplayMode(.customImage)
    model.setSelectedAI(.qoder)
    XCTAssertFalse(grok.isStarted)
    XCTAssertTrue(qoder.isStarted)
    XCTAssertFalse(claude.isStarted)
    XCTAssertFalse(gemini.isStarted)
  }

  @MainActor
  func testSmartSwitchMonitorsAllProvidersAndRestoresPreferredDisplay() throws {
    let suite = "SmartSwitchTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "linxEnabled")
    let codex = FakeCodexActivityMonitor()
    let claude = FakeCodexActivityMonitor()
    let qoder = FakeCodexActivityMonitor()
    let grok = FakeCodexActivityMonitor()
    let gemini = FakeCodexActivityMonitor()
    let model = AppModel(
      defaults: defaults,
      activityMonitor: codex,
      claudeActivityMonitor: claude,
      qoderActivityMonitor: qoder,
      grokActivityMonitor: grok,
      geminiActivityMonitor: gemini
    )

    model.start()
    model.setSmartSwitchEnabled(true)

    XCTAssertTrue(codex.isStarted)
    XCTAssertTrue(claude.isStarted)
    XCTAssertTrue(qoder.isStarted)
    XCTAssertTrue(grok.isStarted)
    XCTAssertTrue(gemini.isStarted)
    XCTAssertTrue(defaults.bool(forKey: "smartSwitchEnabled"))

    claude.send(.running)
    XCTAssertEqual(model.displayMode, .claudeCode)
    XCTAssertTrue(model.isSmartSwitchActive)

    codex.send(.awaitingUserInput)
    XCTAssertEqual(model.displayMode, .codex)
    XCTAssertEqual(model.selectedActivityState, .awaitingUserInput)
    codex.send(.idle)
    XCTAssertEqual(model.displayMode, .claudeCode)

    gemini.send(.awaitingUserInput)
    XCTAssertEqual(model.displayMode, .gemini)
    XCTAssertEqual(model.presentedAIMode, .gemini)
    gemini.send(.idle)
    XCTAssertEqual(model.displayMode, .claudeCode)

    grok.send(.awaitingAuthorization)
    XCTAssertEqual(model.displayMode, .grok)
    XCTAssertEqual(model.presentedAIMode, .grok)

    qoder.send(.toolFailed)
    XCTAssertEqual(model.displayMode, .qoder)

    qoder.send(.idle)
    XCTAssertEqual(model.displayMode, .grok)
    grok.send(.idle)
    XCTAssertEqual(model.displayMode, .claudeCode)
    claude.send(.finished)
    XCTAssertEqual(model.displayMode, .codex)
    XCTAssertFalse(model.isSmartSwitchActive)
  }

  @MainActor
  func testExhaustedCodexSnapshotDoesNotBlockGrokSmartSwitch() async throws {
    let suite = "SmartQuotaSnapshotTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "linxEnabled")
    let codex = FakeCodexActivityMonitor()
    let grok = FakeCodexActivityMonitor()
    let model = AppModel(defaults: defaults, codexClient: ExhaustedCodexClient(),
      activityMonitor: codex, claudeActivityMonitor: FakeCodexActivityMonitor(),
      qoderActivityMonitor: FakeCodexActivityMonitor(), grokActivityMonitor: grok,
      geminiActivityMonitor: FakeCodexActivityMonitor())
    await model.synchronize(upload: false, forceUpload: false)
    model.setLinxEnabled(false)
    model.start()
    model.setSmartSwitchEnabled(true)
    XCTAssertEqual(model.codexActivityState, .quotaExhausted)
    XCTAssertFalse(model.isSmartSwitchActive)
    codex.send(.running)
    grok.send(.running)
    XCTAssertEqual(model.displayMode, .grok)
    codex.send(.quotaExhausted)
    XCTAssertEqual(model.displayMode, .grok)
    XCTAssertEqual(model.codexActivityState.title, "用量不足")
    codex.send(.toolFailed)
    XCTAssertEqual(model.codexActivityState.title, "工具执行失败")
    XCTAssertEqual(model.displayMode, .codex)
    codex.send(.idle)
    XCTAssertEqual(model.displayMode, .grok)
    grok.send(.finished)
    XCTAssertEqual(model.displayMode, .codex)
    XCTAssertFalse(model.isSmartSwitchActive)
    XCTAssertEqual(model.codexActivityState, .quotaExhausted)
  }

  @MainActor
  func testSessionQuotaDoesNotPreemptGrokAndRecoveryRestoresFailurePriority() throws {
    let suite = "SmartQuotaSessionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "linxEnabled")
    let codex = FakeCodexActivityMonitor()
    let grok = FakeCodexActivityMonitor()
    let model = AppModel(defaults: defaults, activityMonitor: codex,
      claudeActivityMonitor: FakeCodexActivityMonitor(),
      qoderActivityMonitor: FakeCodexActivityMonitor(), grokActivityMonitor: grok,
      geminiActivityMonitor: FakeCodexActivityMonitor())
    model.start()
    model.setSmartSwitchEnabled(true)
    codex.send(.running)
    codex.send(.quotaExhausted)
    XCTAssertFalse(model.isSmartSwitchActive)
    grok.send(.running)
    XCTAssertEqual(model.displayMode, .grok)
    codex.send(.quotaExhausted)
    XCTAssertEqual(model.displayMode, .grok)
    grok.send(.awaitingAuthorization)
    XCTAssertEqual(model.displayMode, .grok)
    // A genuine tool failure after quota recovery is still actionable.
    codex.send(.toolFailed)
    XCTAssertEqual(model.displayMode, .codex)
    codex.send(.finished)
    XCTAssertEqual(model.displayMode, .grok)
    grok.send(.finished)
    XCTAssertEqual(model.displayMode, .codex)
    XCTAssertFalse(model.isSmartSwitchActive)
  }

  @MainActor
  func testDisablingSmartSwitchRestoresDisplayAndSelectedOnlyMonitoring() throws {
    let suite = "SmartSwitchDisableTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "linxEnabled")
    let codex = FakeCodexActivityMonitor()
    let claude = FakeCodexActivityMonitor()
    let qoder = FakeCodexActivityMonitor()
    let grok = FakeCodexActivityMonitor()
    let gemini = FakeCodexActivityMonitor()
    let model = AppModel(
      defaults: defaults,
      activityMonitor: codex,
      claudeActivityMonitor: claude,
      qoderActivityMonitor: qoder,
      grokActivityMonitor: grok,
      geminiActivityMonitor: gemini
    )

    model.start()
    model.setSmartSwitchEnabled(true)
    claude.send(.running)
    XCTAssertEqual(model.displayMode, .claudeCode)

    model.setSmartSwitchEnabled(false)
    XCTAssertEqual(model.displayMode, .codex)
    XCTAssertFalse(model.isSmartSwitchActive)
    XCTAssertTrue(codex.isStarted)
    XCTAssertFalse(claude.isStarted)
    XCTAssertFalse(gemini.isStarted)
    XCTAssertFalse(defaults.bool(forKey: "smartSwitchEnabled"))
  }

  @MainActor
  func testAISelectionSurvivesCustomImageModeAndRelaunch() throws {
    let suite = "AISelectionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("grok", forKey: "displayMode")
    let model = AppModel(defaults: defaults)
    XCTAssertEqual(model.selectedAIMode, .grok)
    model.setDisplayMode(.customImage)
    model.setSelectedAI(.qoder)
    XCTAssertEqual(model.displayMode, .customImage)
    let restored = AppModel(defaults: defaults)
    XCTAssertEqual(restored.selectedAIMode, .qoder)
    restored.setDisplayMode(restored.selectedAIMode)
    XCTAssertEqual(restored.displayMode, .qoder)
    restored.setSelectedAI(.claudeCode)
    XCTAssertEqual(restored.displayMode, .claudeCode)
    restored.setSelectedAI(.customImage)
    XCTAssertEqual(restored.selectedAIMode, .claudeCode)
  }

  func testUsageModesHaveBrandLogoAssets() throws {
    for mode in DisplayMode.allCases where mode.isUsageMode {
      let name = try XCTUnwrap(mode.logoAssetName)
      XCTAssertNotNil(NSImage(named: name), "\(mode.title) 缺少品牌 logo 资源 \(name)")
    }
    XCTAssertNil(DisplayMode.customImage.logoAssetName)
  }

  @MainActor
  func testReorganizedSettingsPanesRender() throws {
    XCTAssertEqual(SettingsPane.allCases.map(\.title), ["状态监控", "Linx68推送", "通用"])
    let suite = "SettingsLayoutTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(defaults: defaults)
    for pane in SettingsPane.allCases {
      let renderer = ImageRenderer(content: SettingsView(model: model, initialPane: pane))
      let image = try XCTUnwrap(renderer.nsImage)
      XCTAssertGreaterThanOrEqual(image.size.width, 760)
      XCTAssertGreaterThanOrEqual(image.size.height, 600)
      let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
      let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
      attachment.name = "Settings-\(pane.rawValue)"
      attachment.lifetime = .keepAlways
      add(attachment)
    }
  }

  @MainActor
  func testOriginalIconPositionPersistsAndDefaultsToLeft() throws {
    let suite = "IconPositionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(defaults: defaults)
    XCTAssertEqual(model.menuBarOriginalIconPosition, .left)
    for position in MenuBarOriginalIconPosition.allCases {
      model.menuBarOriginalIconPosition = position
      XCTAssertEqual(AppModel(defaults: defaults).menuBarOriginalIconPosition, position)
    }
    defaults.set("invalid", forKey: "menuBarOriginalIconPosition")
    XCTAssertEqual(AppModel(defaults: defaults).menuBarOriginalIconPosition, .left)
  }

  func testOriginalIconLayoutsKeepLightsVisible() throws {
    for position in MenuBarOriginalIconPosition.allCases {
      let image = MenuBarStatusIcon.makeCombinedImage(connectionState: .connected,
        displayMode: .codex, showTaskStatus: true, activityState: .idle,
        iconPosition: position)
      let width: CGFloat = position == .hidden ? 60 : 94
      XCTAssertEqual(image.size.width, width)
      XCTAssertFalse(image.isTemplate)
      let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
      let center: CGFloat = position == .left ? 86 : 52
      let x = Int(center * CGFloat(bitmap.pixelsWide) / width)
      let color = try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
      XCTAssertGreaterThan(color.greenComponent, color.redComponent)
      let disabled = MenuBarStatusIcon.makeCombinedImage(connectionState: .connected,
        displayMode: .codex, showTaskStatus: false, activityState: .idle,
        iconPosition: position)
      XCTAssertEqual(disabled.size.width, 22)
      XCTAssertFalse(disabled.isTemplate)
    }
  }

  func testMenuBarImageIncludesColoredLightsWhenEnabled() throws {
    let disabled = MenuBarStatusIcon.makeCombinedImage(connectionState: .connected,
      displayMode: .codex, showTaskStatus: false, activityState: .idle)
    XCTAssertEqual(disabled.size.width, 22)
    XCTAssertFalse(disabled.isTemplate)
    for state in [CodexActivityState.idle, .running, .toolFailed] {
      let image = MenuBarStatusIcon.makeCombinedImage(connectionState: .disconnected,
        displayMode: .codex, showTaskStatus: true, activityState: state)
      XCTAssertEqual(image.size.width, 94)
      XCTAssertFalse(image.isTemplate)
      let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)))
      let index = try XCTUnwrap(TaskTrafficLight.activeIndex(state: state, mode: .codex))
      let x = Int(CGFloat(42 + index * 22) * CGFloat(bitmap.pixelsWide) / 94)
      let color = try XCTUnwrap(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
      XCTAssertGreaterThan(color.alphaComponent, 0.9)
      if state == .idle { XCTAssertGreaterThan(color.greenComponent, color.redComponent) }
      if state == .running { XCTAssertGreaterThan(color.greenComponent, color.blueComponent) }
      if state == .toolFailed { XCTAssertGreaterThan(color.redComponent, color.greenComponent) }
    }
  }

  @MainActor
  func testEnablingTaskLightsReadsCurrentStateWithoutWaitingForEvent() throws {
    let suite = "TaskMonitoringTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let monitor = FakeCodexActivityMonitor()
    let grokMonitor = FakeCodexActivityMonitor()
    let geminiMonitor = FakeCodexActivityMonitor()
    let model = AppModel(defaults: defaults, activityMonitor: monitor,
                         grokActivityMonitor: grokMonitor,
                         geminiActivityMonitor: geminiMonitor)
    monitor.stateOnRefresh = .running
    model.showTaskStatusInMenuBar = true
    XCTAssertEqual(model.selectedActivityState, .running)
    monitor.stateOnRefresh = .awaitingAuthorization
    model.showTaskStatusInMenuBar = false
    model.showTaskStatusInMenuBar = true
    XCTAssertEqual(model.selectedActivityState, .awaitingAuthorization)
    model.showTaskStatusInMenuBar = false
    monitor.stateOnRefresh = .finished
    model.showTaskStatusInMenuBar = true
    XCTAssertEqual(model.selectedActivityState, .finished)
    grokMonitor.stateOnRefresh = .running
    model.setDisplayMode(.grok)
    XCTAssertEqual(model.selectedActivityState, .running)
    geminiMonitor.stateOnRefresh = .awaitingUserInput
    model.setDisplayMode(.gemini)
    XCTAssertEqual(model.selectedActivityState, .awaitingUserInput)
  }

  @MainActor
  func testTaskMonitoringPreferencePersists() throws {
    let suite = "TaskMonitoringTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(defaults: defaults)
    XCTAssertFalse(model.showTaskStatusInMenuBar)
    model.showTaskStatusInMenuBar = true
    let restored = AppModel(defaults: defaults)
    XCTAssertTrue(restored.showTaskStatusInMenuBar)
  }

  @MainActor
  func testUsageIndicatorPreferencePersistsAndDefaultsToVisible() throws {
    let suite = "UsageIndicatorTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = AppModel(defaults: defaults)
    XCTAssertTrue(model.showUsageInMenuBar)
    model.showUsageInMenuBar = false
    XCTAssertFalse(AppModel(defaults: defaults).showUsageInMenuBar)
  }

  func testTaskTrafficLightStateMapping() {
    for mode in DisplayMode.allCases where mode.isUsageMode {
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .idle, mode: mode), 2)
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .running, mode: mode), 1)
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .finished, mode: mode), 2)
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .awaitingAuthorization, mode: mode), 0)
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .awaitingUserInput, mode: mode), 0)
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .toolFailed, mode: mode), 0)
      XCTAssertEqual(TaskTrafficLight.activeIndex(state: .quotaExhausted, mode: mode), 0)
      XCTAssertNil(TaskTrafficLight.activeIndex(state: nil, mode: mode))
    }
    XCTAssertEqual(TaskTrafficLight.activeIndex(state: .idle, mode: .grok), 2)
    XCTAssertEqual(TaskTrafficLight.activeIndex(state: .idle, mode: .codex), 2)
    XCTAssertNil(TaskTrafficLight.activeIndex(state: .running, mode: .customImage))
    XCTAssertFalse(TaskTrafficLight.makeImage(state: .running, mode: .codex).isTemplate)
    XCTAssertEqual(TaskTrafficLight.makeImage(state: .running, mode: .codex).size,
                   NSSize(width: 60, height: 18))
  }

  @MainActor
  func testSelectedTaskStatusFollowsSelectedAI() throws {
    let suite = "TaskMonitoringTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    for mode in DisplayMode.allCases {
      defaults.set(mode.rawValue, forKey: "displayMode")
      let model = AppModel(defaults: defaults)
      switch mode {
      case .codex: XCTAssertEqual(model.selectedActivityState, model.codexActivityState)
      case .claudeCode: XCTAssertEqual(model.selectedActivityState, model.claudeActivityState)
      case .gemini: XCTAssertEqual(model.selectedActivityState, model.geminiActivityState)
      case .qoder: XCTAssertEqual(model.selectedActivityState, model.qoderActivityState)
      case .grok: XCTAssertEqual(model.selectedActivityState, model.grokActivityState)
      case .customImage: XCTAssertEqual(model.selectedActivityState, model.codexActivityState)
      }
    }
  }

  func testSettingsPreviewSitsOutsideRightEdge() {
    let owner = NSRect(x: 200, y: 100, width: 760, height: 660)
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let frame = SettingsPreviewPlacement.frame(
      owner: owner, size: NSSize(width: 188, height: 520), screen: screen)
    XCTAssertEqual(frame.minX, owner.maxX + 12)
    XCTAssertEqual(frame.minY, owner.minY)
    XCTAssertFalse(frame.intersects(owner))
  }

  func testSettingsPreviewRemainsVisibleNearScreenEdge() {
    let owner = NSRect(x: 660, y: 100, width: 760, height: 660)
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let frame = SettingsPreviewPlacement.frame(
      owner: owner, size: NSSize(width: 188, height: 520), screen: screen)
    XCTAssertEqual(frame.maxX, owner.minX - 12)
    XCTAssertTrue(screen.contains(frame))
    XCTAssertFalse(frame.intersects(owner))
  }

  func testSettingsPreviewSupportsDisplaysWithNegativeCoordinates() {
    let screen = NSRect(x: -1440, y: -200, width: 1440, height: 900)
    let owner = NSRect(x: -1300, y: -190, width: 760, height: 600)
    let frame = SettingsPreviewPlacement.frame(
      owner: owner, size: NSSize(width: 188, height: 580), screen: screen)
    XCTAssertEqual(frame.minX, owner.maxX + 12)
    XCTAssertEqual(frame.minY, owner.minY)
    XCTAssertTrue(screen.contains(frame))
  }

  func testSettingsPreviewClampsToScreenWhenOwnerBottomIsOffscreen() {
    let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
    let owner = NSRect(x: 200, y: -50, width: 760, height: 660)
    let frame = SettingsPreviewPlacement.frame(
      owner: owner, size: NSSize(width: 188, height: 480), screen: screen)
    XCTAssertEqual(frame.minY, screen.minY)
    XCTAssertTrue(screen.contains(frame))
  }

  @MainActor
  func testSettingsWindowPresenterRecognizesChineseAndEnglishTitles() {
    let chineseWindow = NSWindow()
    chineseWindow.title = "“AI 监视器”设置"

    let englishWindow = NSWindow()
    englishWindow.title = "AI Monitor Settings"

    let unrelatedWindow = NSWindow()
    unrelatedWindow.title = "软件更新"

    XCTAssertTrue(SettingsWindowPresenter.isSettingsWindow(chineseWindow))
    XCTAssertTrue(SettingsWindowPresenter.isSettingsWindow(englishWindow))
    XCTAssertFalse(SettingsWindowPresenter.isSettingsWindow(unrelatedWindow))
    let paneWindow = NSWindow()
    paneWindow.title = "连接与同步"
    paneWindow.identifier = NSUserInterfaceItemIdentifier("ai-monitor-settings")
    XCTAssertTrue(SettingsWindowPresenter.isSettingsWindow(paneWindow))
  }

  @MainActor
  func testUsageCardAppearancePersistsAndUpdatesPreview() throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(defaults: defaults)
    let originalPreview = try XCTUnwrap(model.previewImage?.tiffRepresentation)

    model.setUsageCardColorScheme(.cloudDancer)

    XCTAssertEqual(model.usageCardColorScheme, .cloudDancer)
    XCTAssertEqual(
      defaults.string(forKey: "usageCardColorScheme"),
      UsageCardColorScheme.cloudDancer.rawValue
    )
    XCTAssertNotEqual(model.previewImage?.tiffRepresentation, originalPreview)

    let colorPreview = try XCTUnwrap(model.previewImage?.tiffRepresentation)
    model.setUsageCardDesign(.orbitalRings)

    XCTAssertEqual(model.usageCardDesign, .orbitalRings)
    XCTAssertEqual(
      defaults.string(forKey: "usageCardDesign"),
      UsageCardDesign.orbitalRings.rawValue
    )
    XCTAssertNotEqual(model.previewImage?.tiffRepresentation, colorPreview)

    let restoredModel = AppModel(defaults: defaults)
    XCTAssertEqual(restoredModel.usageCardColorScheme, .cloudDancer)
    XCTAssertEqual(restoredModel.usageCardDesign, .orbitalRings)
  }

  @MainActor
  func testFixedColorDesignsLockPaletteAndRestoreEditing() throws {
    for design in UsageCardDesign.allCases where !design.supportsColorScheme {
      let suiteName = "AppModelTests.\(UUID().uuidString)"
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
      defer { defaults.removePersistentDomain(forName: suiteName) }
      let model = AppModel(defaults: defaults)
      model.setUsageCardColorScheme(.cloudDancer)
      model.setUsageCardDesign(design)

      XCTAssertFalse(model.canEditUsageCardColorScheme)
      let fixedPreview = try XCTUnwrap(model.previewImage?.tiffRepresentation)
      model.setUsageCardColorScheme(.signalYellow)
      XCTAssertEqual(model.usageCardColorScheme, .cloudDancer)
      XCTAssertEqual(defaults.string(forKey: "usageCardColorScheme"), "cloudDancer")
      XCTAssertEqual(model.previewImage?.tiffRepresentation, fixedPreview)

      let restoredModel = AppModel(defaults: defaults)
      XCTAssertEqual(restoredModel.usageCardDesign, design)
      XCTAssertFalse(restoredModel.canEditUsageCardColorScheme)

      model.setUsageCardDesign(.minimalColumn)
      XCTAssertTrue(model.canEditUsageCardColorScheme)
      XCTAssertEqual(model.usageCardColorScheme, .cloudDancer)
      model.setUsageCardColorScheme(.signalYellow)
      XCTAssertEqual(model.usageCardColorScheme, .signalYellow)
    }
  }

  @MainActor
  func testLegacyStylePreferenceMigratesToColorScheme() throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    defaults.set(UsageCardColorScheme.signalYellow.rawValue, forKey: "usageCardStyle")
    let model = AppModel(defaults: defaults)

    XCTAssertEqual(model.usageCardColorScheme, .signalYellow)
    XCTAssertEqual(model.usageCardDesign, .minimalColumn)
  }

  @MainActor
  func testClassicDesignPreferenceMigratesToMinimalColumn() throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    defaults.set(UsageCardDesign.classic.rawValue, forKey: "usageCardDesign")
    let model = AppModel(defaults: defaults)

    XCTAssertEqual(model.usageCardDesign, .minimalColumn)
    XCTAssertEqual(
      defaults.string(forKey: "usageCardDesign"),
      UsageCardDesign.minimalColumn.rawValue
    )
    XCTAssertFalse(UsageCardDesign.selectableCases.contains(.classic))
  }

  @MainActor
  func testQuotaRingsCanOnlyBeSelectedForCodex() throws {
    XCTAssertTrue(UsageCardDesign.selectableCases(for: .codex).contains(.quotaRings))
    XCTAssertFalse(UsageCardDesign.selectableCases(for: .claudeCode).contains(.quotaRings))
    XCTAssertFalse(UsageCardDesign.selectableCases(for: .qoder).contains(.quotaRings))
    XCTAssertFalse(UsageCardDesign.selectableCases(for: .grok).contains(.quotaRings))
    XCTAssertEqual(UsageCardDesign.quotaRings.resolved(for: .qoder), .minimalColumn)

    let suiteName = "QuotaRingsSelectionTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let model = AppModel(defaults: defaults)
    model.setUsageCardDesign(.quotaRings)
    XCTAssertEqual(model.usageCardDesign, .quotaRings)

    model.setDisplayMode(.qoder)
    model.setUsageCardDesign(.quotaRings)
    XCTAssertEqual(model.usageCardDesign.resolved(for: .qoder), .minimalColumn)
  }

  @MainActor
  func testCustomImageModePausesCodexAndSwitchingBackRefreshesImmediately() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let codexClient = FakeCodexClient()
    let imageClient = FakeImageClient()
    let activityMonitor = FakeCodexActivityMonitor()
    let imageDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent("codex-linx-storage-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: imageDirectory) }
    let model = AppModel(
      defaults: defaults,
      codexClient: codexClient,
      imageAPIClient: imageClient,
      activityMonitor: activityMonitor,
      customImageDirectory: imageDirectory
    )

    model.start()
    let initialSyncCompleted = await waitUntil {
      let fetchCount = await codexClient.fetchCount
      let uploadCount = await imageClient.uploadCount
      return fetchCount == 1 && uploadCount == 1
    }
    XCTAssertTrue(
      initialSyncCompleted,
      "AI 用量模式下启动应立即读取状态并推送到键盘"
    )
    XCTAssertEqual(model.keyboardConnectionState, .connected)
    XCTAssertEqual(model.usageQueryState, .succeeded)

    let imageURL = try makeTemporaryImage()
    defer { try? FileManager.default.removeItem(at: imageURL) }
    model.selectCustomImage(at: imageURL)

    let customUploadCompleted = await waitUntil {
      await imageClient.uploadCount == 2
    }
    XCTAssertTrue(customUploadCompleted)
    XCTAssertEqual(model.displayMode, .customImage)
    XCTAssertEqual(model.usageQueryState, .idle)
    XCTAssertTrue(
      FileManager.default.fileExists(
        atPath: imageDirectory.appendingPathComponent("custom-image.png").path))

    model.refreshOnly()
    try await Task.sleep(nanoseconds: 100_000_000)
    let pausedFetchCount = await codexClient.fetchCount
    XCTAssertEqual(pausedFetchCount, 1)

    model.setDisplayMode(.codex)
    let codexResumeCompleted = await waitUntil {
      let fetchCount = await codexClient.fetchCount
      let uploadCount = await imageClient.uploadCount
      return fetchCount == 2 && uploadCount == 3
    }
    XCTAssertTrue(codexResumeCompleted)
    XCTAssertEqual(model.displayMode, .codex)
    XCTAssertEqual(model.keyboardConnectionState, .connected)
    XCTAssertEqual(model.usageQueryState, .succeeded)

    model.endpoint = "http://192.168.31.72/image/upload"
    XCTAssertEqual(model.keyboardConnectionState, .disconnected)
  }

  @MainActor
  func testInitialPushRetriesLocalNetworkDenialThenSucceeds() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let imageClient = FlakyLocalNetworkImageClient(failuresBeforeSuccess: 5)
    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: imageClient,
      localNetworkRetryDelayNanoseconds: 10_000_000,
      localNetworkRetryWindowNanoseconds: 1_000_000_000
    )

    model.start()
    let completed = await waitUntil {
      await imageClient.uploadCount >= 6 && model.lastUploadDate != nil
    }
    XCTAssertTrue(completed)
    XCTAssertNil(model.lastError)
    XCTAssertEqual(model.keyboardConnectionState, .connected)
    XCTAssertNotNil(model.lastUploadDate)
  }

  @MainActor
  func testInitialPushGivesUpAfterLocalNetworkRetryWindow() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let imageClient = FlakyLocalNetworkImageClient(failuresBeforeSuccess: 100)
    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: imageClient,
      localNetworkRetryDelayNanoseconds: 10_000_000,
      localNetworkRetryWindowNanoseconds: 40_000_000
    )

    await model.synchronize(upload: true, forceUpload: true)
    let uploadCount = await imageClient.uploadCount
    XCTAssertGreaterThanOrEqual(uploadCount, 2)
    XCTAssertNotNil(model.lastError)
    XCTAssertEqual(model.statusText, "推送失败")
    XCTAssertNil(model.lastUploadDate)
    XCTAssertEqual(model.usageQueryState, .succeeded)
  }

  @MainActor
  func testFailedUsageQueryUpdatesMenuBarState() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
      defaults: defaults,
      codexClient: FailingCodexClient(),
      imageAPIClient: FakeImageClient()
    )

    await model.synchronize(upload: false, forceUpload: false)

    XCTAssertEqual(model.usageQueryState, .failed)
    XCTAssertNotNil(model.lastError)
    XCTAssertEqual(model.keyboardConnectionState, .disconnected)
  }

  @MainActor
  func testActivityChangeImmediatelyRendersAndPushesTrafficLight() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(UsageCardDesign.minimalColumn.rawValue, forKey: "usageCardDesign")

    let activityMonitor = FakeCodexActivityMonitor()
    let imageClient = FakeImageClient()
    let hookRoot = FileManager.default.temporaryDirectory
      .appendingPathComponent("app-model-hook-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: hookRoot) }
    let hookInstaller = CodexHookInstaller(
      configURL: hookRoot.appendingPathComponent(".codex/hooks.json"),
      handlerURL: hookRoot.appendingPathComponent("hooks/codex-linx-activity-hook.py")
    )
    try hookInstaller.install()
    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: imageClient,
      activityMonitor: activityMonitor,
      hookInstaller: hookInstaller
    )

    model.start()
    let initialUploadCompleted = await waitUntil {
      await imageClient.uploadCount == 1
    }
    XCTAssertTrue(initialUploadCompleted)

    activityMonitor.send(.running)

    let activityUploadCompleted = await waitUntil {
      await imageClient.uploadCount == 2
    }
    XCTAssertTrue(activityUploadCompleted)
    XCTAssertEqual(model.codexActivityState, .running)
    XCTAssertEqual(model.codexActivityState.title, "任务进行中")
    guard case .active = model.codexHookInstallationState else {
      return XCTFail("收到真实事件后 Hook 应标记为已生效")
    }
    XCTAssertTrue(model.codexHookStatusText.hasPrefix("已生效"))
  }

  @MainActor
  func testExhaustedCodexUsageForcesRedLightWhileTaskIsRunning() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let activityMonitor = FakeCodexActivityMonitor()
    let model = AppModel(
      defaults: defaults,
      codexClient: ExhaustedCodexClient(),
      imageAPIClient: FakeImageClient(),
      activityMonitor: activityMonitor
    )

    await model.synchronize(upload: false, forceUpload: false)
    XCTAssertEqual(model.codexActivityState, .quotaExhausted)
    XCTAssertEqual(TaskTrafficLight.activeIndex(state: model.codexActivityState, mode: .codex), 0)

    activityMonitor.send(.running)
    XCTAssertEqual(model.codexActivityState, .quotaExhausted)
    XCTAssertEqual(TaskTrafficLight.activeIndex(state: model.codexActivityState, mode: .codex), 0)
  }

  @MainActor
  func testReachableKeyboardWithRejectedPushShowsDimmedLogo() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: RejectingImageClient()
    )

    await model.synchronize(upload: true, forceUpload: true)

    XCTAssertEqual(model.keyboardConnectionState, .pushFailed)
    XCTAssertEqual(MenuBarIconAppearance.activePushDotCount(for: .pushFailed), 1)
    let request = try XCTUnwrap(model.lastPushRequest)
    XCTAssertEqual(request.endpoint, model.endpoint)
    XCTAssertNotNil(request.completedAt)
    XCTAssertEqual(
      request.outcome,
      .failed(statusCode: 500, responseText: "测试推送失败", message: "图像 API 返回 HTTP 500：测试推送失败")
    )
  }

  @MainActor
  func testSuccessfulPushStoresHTTPResponseDetails() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: FakeImageClient()
    )

    await model.synchronize(upload: true, forceUpload: true)

    let request = try XCTUnwrap(model.lastPushRequest)
    XCTAssertEqual(request.endpoint, model.endpoint)
    XCTAssertNotNil(request.completedAt)
    XCTAssertEqual(request.outcome, .succeeded(statusCode: 200, responseText: "OK"))
  }

  @MainActor
  func testUnreachableKeyboardHidesLogo() async throws {
    let suiteName = "AppModelTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
      defaults: defaults,
      codexClient: FakeCodexClient(),
      imageAPIClient: DisconnectedImageClient()
    )

    await model.synchronize(upload: true, forceUpload: true)

    XCTAssertEqual(model.keyboardConnectionState, .disconnected)
    XCTAssertEqual(MenuBarIconAppearance.activePushDotCount(for: .disconnected), 0)
  }

  @MainActor
  private func makeTemporaryImage() throws -> URL {
    let image = NSImage(size: NSSize(width: 320, height: 180))
    image.lockFocus()
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: 320, height: 180).fill()
    image.unlockFocus()

    let tiffData = try XCTUnwrap(image.tiffRepresentation)
    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiffData))
    let pngData = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("codex-linx-test-\(UUID().uuidString).png")
    try pngData.write(to: url, options: .atomic)
    return url
  }

  private func waitUntil(
    _ condition: @escaping () async -> Bool
  ) async -> Bool {
    for _ in 0..<100 {
      if await condition() { return true }
      try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return false
  }
}

final class MenuBarStatusIconTests: XCTestCase {
  @MainActor
  func testEveryDisplayModeUsesDistinctMonochromeTemplateIcon() throws {
    let images = DisplayMode.allCases.map { mode in
      MenuBarStatusIcon.makeStatusImage(
        connectionState: .connected,
        displayMode: mode
      )
    }

    XCTAssertTrue(images.allSatisfy { !$0.isTemplate })
    XCTAssertEqual(Set(try images.map { try XCTUnwrap($0.tiffRepresentation) }).count, images.count)

    for image in images {
      let bitmap = try bitmap(for: image)
      var visibleCenterPixelCount = 0
      var coloredPixelCount = 0

      for x in 3..<15 {
        for y in 3..<15 {
          guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
            color.alphaComponent > 0.1
          else { continue }
          visibleCenterPixelCount += 1
          let maximum = max(color.redComponent, color.greenComponent, color.blueComponent)
          let minimum = min(color.redComponent, color.greenComponent, color.blueComponent)
          if maximum - minimum > 0.02 { coloredPixelCount += 1 }
        }
      }

      XCTAssertGreaterThan(visibleCenterPixelCount, 8)
      XCTAssertEqual(coloredPixelCount, 0)
    }
  }

  @MainActor
  func testLogoIsMonochromeTemplateWithTransparentTerminalMark() throws {
    let image = MenuBarStatusIcon.makeLogoImage()
    let bitmap = try bitmap(for: image)
    var visiblePixelCount = 0
    var coloredPixelCount = 0
    var transparentPromptPixelCount = 0

    for x in 0..<bitmap.pixelsWide {
      for y in 0..<bitmap.pixelsHigh {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
          continue
        }
        if color.alphaComponent > 0.1 {
          visiblePixelCount += 1
          let maximum = max(color.redComponent, color.greenComponent, color.blueComponent)
          let minimum = min(color.redComponent, color.greenComponent, color.blueComponent)
          if maximum - minimum > 0.02 {
            coloredPixelCount += 1
          }
        }
        if x >= 5, x <= 13, y >= 7, y <= 11,
          color.alphaComponent < 0.25
        {
          transparentPromptPixelCount += 1
        }
      }
    }

    XCTAssertGreaterThan(visiblePixelCount, 20)
    XCTAssertEqual(coloredPixelCount, 0)
    XCTAssertGreaterThan(transparentPromptPixelCount, 2)
    XCTAssertTrue(image.isTemplate)
  }

  @MainActor
  func testFrameContainsNoColoredPixels() throws {
    let bitmap = try bitmap(
      for: MenuBarStatusIcon.makeFrameImage()
    )
    var saturatedPixelCount = 0
    var visiblePixelCount = 0

    for x in 0..<bitmap.pixelsWide {
      for y in 0..<bitmap.pixelsHigh {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
          continue
        }
        let maximum = max(color.redComponent, color.greenComponent, color.blueComponent)
        let minimum = min(color.redComponent, color.greenComponent, color.blueComponent)
        if maximum - minimum > 0.1, color.alphaComponent > 0.1 {
          saturatedPixelCount += 1
        }
        if color.alphaComponent > 0.1 {
          visiblePixelCount += 1
        }
      }
    }

    XCTAssertEqual(saturatedPixelCount, 0)
    XCTAssertGreaterThan(visiblePixelCount, 20)
  }

  @MainActor
  func testDisconnectedStatusImageStillContainsFrame() throws {
    let bitmap = try bitmap(
      for: MenuBarStatusIcon.makeStatusImage(
        connectionState: .disconnected
      )
    )
    var visibleBorderPixelCount = 0
    var visibleCenterPixelCount = 0

    for x in 0..<bitmap.pixelsWide {
      for y in 0..<bitmap.pixelsHigh {
        guard let color = bitmap.colorAt(x: x, y: y) else { continue }
        guard color.alphaComponent > 0.1 else { continue }
        if x <= 2 || x >= 15 || y <= 2 || y >= 15 {
          visibleBorderPixelCount += 1
        } else if x >= 5, x <= 13, y >= 5, y <= 13 {
          visibleCenterPixelCount += 1
        }
      }
    }

    XCTAssertGreaterThan(visibleBorderPixelCount, 20)
    XCTAssertGreaterThan(visibleCenterPixelCount, 8)
  }

  func testKeyboardPushAppearanceRules() {
    XCTAssertEqual(MenuBarIconAppearance.activePushDotCount(for: .disconnected), 0)
    XCTAssertEqual(MenuBarIconAppearance.activePushDotCount(for: .pushFailed), 1)
    XCTAssertEqual(MenuBarIconAppearance.activePushDotCount(for: .connected), 3)
  }

  @MainActor
  func testMissingUsageAndInactivePushDotsRemainVisibleAsPlaceholders() throws {
    let missingUsage = try bitmap(
      for: MenuBarStatusIcon.makeStatusImage(
        connectionState: .disconnected,
        remainingPercent: nil
      )
    )
    let hiddenUsage = try bitmap(
      for: MenuBarStatusIcon.makeStatusImage(
        connectionState: .disconnected,
        showUsage: false,
        remainingPercent: nil
      )
    )

    XCTAssertGreaterThan(alpha(in: missingUsage, x: 11, y: 19), 0.12)
    XCTAssertLessThan(alpha(in: missingUsage, x: 11, y: 19), 0.45)
    XCTAssertLessThan(alpha(in: hiddenUsage, x: 11, y: 19), 0.08)

    for point in [(5, 4), (11, 2), (17, 4)] {
      let dotAlpha = alpha(in: missingUsage, x: point.0, y: point.1)
      XCTAssertGreaterThan(dotAlpha, 0.12)
      XCTAssertLessThan(dotAlpha, 0.45)
    }
  }

  @MainActor
  func testPushDotsFillProgressivelyWhileUnusedDotsStayVisible() throws {
    let failed = try bitmap(
      for: MenuBarStatusIcon.makeStatusImage(
        connectionState: .pushFailed,
        showUsage: false
      )
    )
    let connected = try bitmap(
      for: MenuBarStatusIcon.makeStatusImage(
        connectionState: .connected,
        showUsage: false
      )
    )

    XCTAssertGreaterThan(alpha(in: failed, x: 5, y: 4), 0.75)
    XCTAssertLessThan(alpha(in: failed, x: 11, y: 2), 0.45)
    XCTAssertLessThan(alpha(in: failed, x: 17, y: 4), 0.45)
    for point in [(5, 4), (11, 2), (17, 4)] {
      XCTAssertGreaterThan(alpha(in: connected, x: point.0, y: point.1), 0.75)
    }
  }

  @MainActor
  private func bitmap(for image: NSImage) throws -> NSBitmapImageRep {
    let data = try XCTUnwrap(image.tiffRepresentation)
    return try XCTUnwrap(NSBitmapImageRep(data: data))
  }

  private func alpha(in bitmap: NSBitmapImageRep, x: Int, y: Int) -> CGFloat {
    let pixelX = min(bitmap.pixelsWide - 1, x * bitmap.pixelsWide / 22)
    let pixelY = min(bitmap.pixelsHigh - 1, (21 - y) * bitmap.pixelsHigh / 22)
    return bitmap.colorAt(x: pixelX, y: pixelY)?
      .usingColorSpace(.deviceRGB)?.alphaComponent ?? 0
  }
}

@MainActor
private final class FakeCodexActivityMonitor: CodexActivityMonitoring {
  var stateOnRefresh: CodexActivityState?
  private(set) var state: CodexActivityState = .idle
  private(set) var lastEventDate: Date?
  var onStateChange: ((CodexActivityState) -> Void)?
  var onEventObserved: ((Date) -> Void)?

  private(set) var isStarted = false
  func start() { isStarted = true }
  func stop() { isStarted = false }
  func refresh() {
    if let stateOnRefresh { state = stateOnRefresh }
  }

  func send(_ state: CodexActivityState) {
    self.state = state
    let date = Date()
    lastEventDate = date
    onEventObserved?(date)
    onStateChange?(state)
  }
}

private actor FakeCodexClient: CodexRateLimitFetching {
  private(set) var fetchCount = 0

  func fetch() async throws -> UsageSnapshot {
    fetchCount += 1
    return .sample
  }
}

private actor FakeGeminiClient: GeminiUsageFetching {
  func fetch() async throws -> GeminiUsageSnapshot { .sample }
}

private actor ExhaustedCodexClient: CodexRateLimitFetching {
  func fetch() async throws -> UsageSnapshot {
    UsageSnapshot(
      remainingPercent: 0,
      resetDate: Date().addingTimeInterval(3600),
      windowMinutes: 10_080,
      availableResetCount: 0,
      planType: "plus",
      fiveHourRemainingPercent: 0,
      fiveHourResetDate: Date().addingTimeInterval(300)
    )
  }
}

private actor FailingCodexClient: CodexRateLimitFetching {
  func fetch() async throws -> UsageSnapshot {
    throw TestError.queryFailed
  }
}

private actor RejectingImageClient: ImageUploading {
  func upload(_ imageData: Data, endpoint: String) async throws -> ImageUploadResult {
    throw ImageAPIError.rejected(500, "测试推送失败")
  }
}

private actor DisconnectedImageClient: ImageUploading {
  func upload(_ imageData: Data, endpoint: String) async throws -> ImageUploadResult {
    throw ImageAPIError.connectionFailed
  }
}

private enum TestError: LocalizedError {
  case queryFailed

  var errorDescription: String? { "测试查询失败" }
}

private actor FlakyLocalNetworkImageClient: ImageUploading {
  private let failuresBeforeSuccess: Int
  private(set) var uploadCount = 0

  init(failuresBeforeSuccess: Int) {
    self.failuresBeforeSuccess = failuresBeforeSuccess
  }

  func upload(_ imageData: Data, endpoint: String) async throws -> ImageUploadResult {
    uploadCount += 1
    if uploadCount <= failuresBeforeSuccess {
      throw ImageAPIError.networkUnavailable
    }
    return ImageUploadResult(statusCode: 200, responseText: "OK")
  }
}

private actor FakeImageClient: ImageUploading {
  private(set) var uploadCount = 0
  private(set) var lastUploadedImage: Data?

  func upload(_ imageData: Data, endpoint: String) async throws -> ImageUploadResult {
    uploadCount += 1
    lastUploadedImage = imageData
    return ImageUploadResult(statusCode: 200, responseText: "OK")
  }
}
