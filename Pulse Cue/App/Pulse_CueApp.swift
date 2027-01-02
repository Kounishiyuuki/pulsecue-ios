//
//  Pulse_CueApp.swift
//  Pulse Cue
//
//  Created by yuuki kounishi on 2026/02/06.
//

import SwiftUI
import UIKit
import SwiftData
#if canImport(GoogleSignIn)
import GoogleSignIn
#endif

@main
struct Pulse_CueApp: App {
    @StateObject private var settings: SettingsStore
    @StateObject private var runnerViewModel: RunnerViewModel
    // Local auth *shell* state (PR #112). Provided so future PRs (Login/Register
    // UI, Apple, Google) have a ready place to read account state. It does not
    // gate any existing feature and persists nothing.
    @StateObject private var authSession = AuthSessionStore()
    // The PulseCue *server* account, which is a different thing from the local
    // provider link above. With no API base URL configured — the shipped state
    // today — this sits in `.notConfigured` and touches nothing: Guest and
    // every local feature behave exactly as before.
    @StateObject private var serverAccount: ServerAccountStore
    // Whose workout data the app is showing and resuming, derived from the
    // account state above. Read-only with respect to the account: it observes
    // and never writes back, so sign-in, sign-out and deletion are untouched.
    @StateObject private var dataScope: WorkoutDataScopeResolver

    let sharedModelContainer: ModelContainer

    init() {
        // The one runtime, shared with a Live Activity button that may have
        // launched this process before any scene (#281): one container, one
        // Runner, one account store.
        let runtime = AppRuntime.shared
        sharedModelContainer = runtime.container
        _settings = StateObject(wrappedValue: runtime.settings)
        _runnerViewModel = StateObject(wrappedValue: runtime.runner)
        _serverAccount = StateObject(wrappedValue: runtime.serverAccount)
        _dataScope = StateObject(wrappedValue: runtime.dataScope)
    }

    var body: some Scene {
        WindowGroup {
            rootView
                .onOpenURL { url in
                    // GoogleSignIn URL callback only. No other app flow uses
                    // custom URL schemes, so this is scoped to the SDK.
                    handleOpenURL(url)
                }
        }
        .modelContainer(sharedModelContainer)
    }

    @ViewBuilder
    private var rootView: some View {
        #if DEBUG
        if let route = PulseCueUITestSupport.requestedGlassUIRoute() {
            // Hosted outside ContentView, so it applies the appearance itself.
            GlassUIVisualQARoot(route: route).tint(AppTheme.accent).pulsePreferredColorScheme()
        } else if PulseCueUITestSupport.isProfileOnboardingFixture() {
            ProfileOnboardingFixtureRoot()
        } else if PulseCueUITestSupport.isGuestFirstLaunchFixture() {
            GuestFirstLaunchFixtureRoot()
        } else if let exerciseId = PulseCueUITestSupport.requestedFormGuideExerciseId() {
            // Isolated debug root: no ContentView, no SampleDataSeeder, no
            // onboarding, in-memory store only.
            FormGuide3DDebugRoot(
                exerciseId: exerciseId,
                staticProgress: PulseCueUITestSupport.requestedFormGuideProgress()
            )
        } else {
            normalRoot
        }
        #else
        normalRoot
        #endif
    }

    private var normalRoot: some View {
        ContentView()
            // Applied before the environment objects below, so the prompt's
            // own body is inside them rather than wrapped around them.
            // The first-launch cover asks it itself, over the cover.
            .guestWorkoutAdoptionPrompt(isBlocked: !settings.hasCompletedOnboarding)
            .environmentObject(settings)
            .environmentObject(runnerViewModel)
            .environmentObject(authSession)
            .environmentObject(serverAccount)
            .environmentObject(dataScope)
            .environment(\.workoutSync, AppRuntime.shared.workoutSync)
    }

    /// Routes incoming URLs to GoogleSignIn only. Returns immediately when the
    /// SDK is unavailable, so the app builds and runs without it.
    private func handleOpenURL(_ url: URL) {
        #if canImport(GoogleSignIn)
        GIDSignIn.sharedInstance.handle(url)
        #endif
    }
}

/// What the app needs to know whose rest is running, built once per process
/// and shared by the scene and by a Live Activity button (#281).
///
/// A `LiveActivityIntent` runs in the app's process, which the system may
/// launch just for it, with no scene and so no `ContentView.task`. Both
/// paths come here instead: the same container, stores and Runner, wired
/// once (`wire()`), and one account restore however many ask for it.
@MainActor
final class AppRuntime {
    static let shared = AppRuntime()

    let container: ModelContainer
    let settings: SettingsStore
    let runner: RunnerViewModel
    let serverAccount: ServerAccountStore
    let dataScope: WorkoutDataScopeResolver
    let restTimers: RestTimerStore
    let coordinator: RestLiveActivityCoordinator
    /// Workout sync. Built always, runs only while `WorkoutSyncFeature` is on.
    let workoutSync: WorkoutSyncCoordinator?
    private var isWired = false
    private var restoring: Task<Void, Never>?

    /// The Keychain slot for the session token. A DEBUG launch pointed at a
    /// local Worker uses its own slot, so the production token is never sent
    /// to it and a local token can never be sent to production afterwards.
    static var sessionTokenAccount: String {
        #if DEBUG
        if PulseCueAPIConfiguration.debugLoopbackOverride(.standard) != nil {
            return "server-session-token.debug-loopback"
        }
        #endif
        return "server-session-token"
    }

    private convenience init() {
        // Before anything reads it: a UI test's first launch starts clean.
        PulseCueUITestSupport.resetTransientStateIfRequested()
        // Built first: the account store needs it to record a confirmed
        // deletion before it can delete the session.
        let container = Self.makeSharedModelContainer()
        if ProcessInfo.processInfo.arguments.contains(RestNotificationPrimer.uiTestArgument) {
            // Its UI test starts from a user who has decided nothing yet.
            UserDefaults.standard.removeObject(forKey: RestNotificationPrimer.dismissedKey)
            UserDefaults.standard.removeObject(forKey: "settings.notificationsEnabled")
        }
        let settings = SettingsStore()
        if PulseCueUITestSupport.shouldCompleteCustomMachineOnboarding() {
            // Custom-machine UI fixture skips onboarding. The Form Guide debug
            // route does NOT write onboarding — it uses a separate root.
            settings.completeOnboarding()
        }
        let tokenStore = KeychainServerSessionTokenStore(account: Self.sessionTokenAccount)
        let account = ServerAccountStore(
            api: PulseCueAccountAPIClient(configuration: .fromMainBundle()),
            tokenStore: tokenStore,
            deviceName: UIDevice.current.name,
            recordConfirmedDeletion: { try AccountLocalDataCleanup(container: container).recordConfirmedDeletion(of: $0) }
        )
        let dataScope = WorkoutDataScopeResolver(
            account: account,
            isPendingDeletion: { AccountLocalDataCleanup(container: container).isPending($0) }
        )
        RoutineStamping.install(container: container, scope: { [authority = dataScope.authority] in authority.scope })
        let workoutSync = WorkoutSyncCoordinator(
            container: container,
            api: WorkoutSyncAPIClient(configuration: .fromMainBundle()),
            token: { tokenStore.tokenIfPresent() },
            authority: dataScope.authority
        )
        self.init(container: container, settings: settings, runner: RunnerViewModel(settings: settings),
                  serverAccount: account, dataScope: dataScope,
                  restTimers: .shared, coordinator: .shared, workoutSync: workoutSync)
        // A deleted account's cleanup that a crash or failed save interrupted.
        // Its rows are already out of every scope; this finishes removing them.
        AccountLocalDataCleanup(container: container).resumePending()
    }

    init(container: ModelContainer, settings: SettingsStore, runner: RunnerViewModel,
         serverAccount: ServerAccountStore, dataScope: WorkoutDataScopeResolver,
         restTimers: RestTimerStore, coordinator: RestLiveActivityCoordinator,
         workoutSync: WorkoutSyncCoordinator? = nil) {
        self.container = container
        self.settings = settings
        self.runner = runner
        self.serverAccount = serverAccount
        self.dataScope = dataScope
        self.restTimers = restTimers
        self.coordinator = coordinator
        self.workoutSync = workoutSync
    }

    private static func makeSharedModelContainer() -> ModelContainer {
        // In-memory (never opening the user's persistent V4 store) for the
        // deterministic UI-test / QA fixtures. These are ALL DEBUG-only launch
        // arguments: Release never honours them, so a production build always
        // opens the real persistent store regardless of any argument.
        var inMemory = false
        var fixtureStoreURL: URL?
        #if DEBUG
        inMemory = PulseCueUITestSupport.usesInMemoryStore()
        if !inMemory { fixtureStoreURL = PulseCueUITestSupport.quickPlanStoreURL() }
        #endif
        let schema = Schema(versionedSchema: PulseCueSchemaV20.self)
        let modelConfiguration = fixtureStoreURL.map { ModelConfiguration(schema: schema, url: $0) }
            ?? ModelConfiguration(schema: schema, isStoredInMemoryOnly: inMemory)

        do {
            let container = try ModelContainer(
                for: Schema(versionedSchema: PulseCueSchemaV20.self),
                migrationPlan: PulseCueMigrationPlan.self,
                configurations: modelConfiguration
            )
            try PulseCueSchemaV8.backfillScopedDayKeys(in: ModelContext(container))
            // Not part of the migration and never fatal: a failed pass leaves
            // every drop as it was, read by position, and the next launch
            // tries again.
            DropParentBackfill.run(in: ModelContext(container))
            // Same rules: once per unclassified routine, never fatal, never
            // from whoever is signed in. Before stamping is installed.
            RoutineOwnershipBackfill.run(in: ModelContext(container))
            return container
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }

    /// Connects the Runner, the Free Workout rest and the Live Activity to
    /// the scope. Synchronous and once per process, whoever calls first.
    ///
    /// Order matters on each scope change: the Free Workout store and the
    /// Runner restore their own saved rest before the coordinator looks, so
    /// it reconciles Activities against the rest that is really there.
    func wire() {
        guard !isWired else { return }
        isWired = true
        let context = container.mainContext
        FreeWorkoutLauncher.routineWorkoutIsRunningDefault = { [weak runner] in runner?.isRunning ?? false }
        runner.configure(modelContext: context, scope: dataScope.scope)
        // The Free Workout rest is not any screen's: it follows every
        // scope generation from the authority itself, so it ends — entry,
        // notification, token — with no workout screen, card or History
        // list on hand, and even for an A → B → A SwiftUI never shows (#273).
        // A rest saved by the previous launch comes back here, once the
        // scope is known, and only for a workout that can still hold it.
        restTimers.observe(dataScope.authority) { [context] sessionId, ownerAccountID in
            FreeWorkoutRecovery.canHoldRest(sessionId: sessionId, ownerAccountID: ownerAccountID, in: context)
        }
        // The Runner follows the scope here too, not only from a view: a
        // process with no scene still has to restore (or let go of) its rest.
        dataScope.authority.addObserver { [weak runner] scope in runner?.applyScope(scope) }
        let coordinator = coordinator
        restTimers.onUntrustedSnapshot = { [weak coordinator] in coordinator?.revokeBinding(of: .freeWorkout) }
        // Mirrors the rest shown (the Runner's first) onto a Live Activity.
        // Reads the two timers only; nothing waits on it.
        coordinator.start(runner: runner, freeWorkout: restTimers, scope: dataScope.authority,
                          isOwnerVerified: { [weak dataScope] in dataScope?.isOwnerVerified ?? false })
        // Workout sync: launch, foreground and a finished workout. Scope
        // changes (sign-in) are observed by the coordinator itself. Each is
        // debounced, and nothing happens while the feature is off.
        if let workoutSync {
            workoutSync.requestSync()
            // Until the channel is known the build offers no sync; once it
            // is, the switch appears (internal builds) and sync may start.
            Task { @MainActor [weak workoutSync] in
                await WorkoutSyncAvailability.resolveChannel()
                workoutSync?.refreshAvailability()
            }
            for name in [UIApplication.didBecomeActiveNotification, .workoutRecordFinished] {
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak workoutSync] _ in
                    MainActor.assumeIsolated { workoutSync?.requestSync() }
                }
            }
        }
    }

    /// The launch's one account restore, started by whoever asks first and
    /// awaited by anyone. Never cancelled by a caller that stops waiting.
    @discardableResult
    func restoreAccount() -> Task<Void, Never> {
        if let restoring { return restoring }
        let account = serverAccount
        let task = Task { @MainActor in await account.restore() }
        restoring = task
        return task
    }

    /// For a Live Activity button: wires and starts the restore, without
    /// waiting (the button waits on the coordinator, with its own timeout).
    func prepareInBackground() {
        wire()
        restoreAccount()
    }
}

enum PulseCueUITestSupport {
    /// Starts a UI test from a known state. Passed only on a test's *first*
    /// launch (a relaunch inside the same test must see what was left, or a
    /// "nothing came back" assertion would pass for the wrong reason).
    ///
    /// What one test can leave for the next lives outside the in-memory
    /// fixture stores: the Runner's and Free Workout's recovery files, the
    /// rest binding, and the Quick Plan fixture's on-disk store. All of it is
    /// removed before anything loads. DEBUG-only; Release ignores it.
    static let freshStateArgument = "-pulsecue-ui-test-fresh-state"
    /// The Quick Plan fixture's own on-disk store, so it never shares the
    /// developer's `default.store` and a fresh start can delete it.
    static let quickPlanStoreName = "UITestQuickPlan.store"

    static func isFreshStateLaunch(_ args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        #if DEBUG
        return args.contains(freshStateArgument)
        #else
        return false
        #endif
    }

    /// The Quick Plan fixture's store file, or nil when not running it.
    static func quickPlanStoreURL(_ args: [String] = ProcessInfo.processInfo.arguments) -> URL? {
        #if DEBUG
        guard args.contains(quickPlanFlowArgument) else { return nil }
        return try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent(quickPlanStoreName)
        #else
        return nil
        #endif
    }

    /// Removes what a previous UI test may have left, when asked to.
    ///
    /// `baseDirectory` is Application Support unless a test gives its own:
    /// the real one holds the Runner's saved state, which other tests in the
    /// same host process write while this runs.
    static func resetTransientStateIfRequested(
        _ args: [String] = ProcessInfo.processInfo.arguments,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        baseDirectory: URL? = nil
    ) {
        #if DEBUG
        guard isFreshStateLaunch(args),
              let base = baseDirectory ?? (try? fileManager.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
              ))
        else { return }
        var names = ["RunnerState", "FreeWorkoutRest", "FreeWorkoutDraft"]
        names += ["", "-wal", "-shm"].map { quickPlanStoreName + $0 }
        for name in names {
            let url = base.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                // Not fatal (the launch goes on), but a UI test that then
                // finds an earlier test's state should be traceable to this.
                print("[UITestFreshState] could not remove \(name): \(error)")
            }
        }
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix(RunnerPersistence.guestKey) || key == UserDefaultsRestActivityBindings.key {
            defaults.removeObject(forKey: key)
        }
        #endif
    }

    /// Sample routines are a development convenience whose presence used to
    /// depend on which launch happened to come first. A fresh UI-test launch
    /// decides it: the Quick Plan fixture always gets them (it is the one that
    /// stands for an ordinary store), an in-memory fixture never does (it
    /// holds exactly what it seeds). `nil` keeps the ordinary behaviour.
    static func sampleSeedingDecision(_ args: [String] = ProcessInfo.processInfo.arguments) -> Bool? {
        #if DEBUG
        guard isFreshStateLaunch(args) else { return nil }
        return quickPlanStoreURL(args) != nil && !usesInMemoryStore(args)
        #else
        return nil
        #endif
    }

    /// The fixtures that run on an in-memory store.
    static func usesInMemoryStore(_ args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        #if DEBUG
        return args.contains(customMachineFlowArgument)
            || args.contains(completionFlowArgument)
            || requestedTrainingRoutineCount(args) != nil
            || isFormGuideDebugRoute(args)
            || requestedGlassUIRoute(args) != nil
            || isProfileOnboardingFixture(args)
            || isGuestFirstLaunchFixture(args)
        #else
        return false
        #endif
    }

    static let customMachineFlowArgument = "-pulsecue-ui-test-custom-machine-flow"
    /// Seeds an active gym with a few available machines so the Today card
    /// shows the Quick Plan entry, and (like the custom-machine fixture)
    /// skips onboarding. DEBUG-only; compiled out of Release.
    static let quickPlanFlowArgument = "-pulsecue-ui-test-quick-plan-flow"
    /// Seeds a single one-set, zero-rest routine into an in-memory store and
    /// skips onboarding, so the Workout Completion flow can be driven end to
    /// end (start → Complete/種目をスキップ → completion → 履歴) in a few taps
    /// without waiting on a rest timer. DEBUG-only; compiled out of Release.
    static let completionFlowArgument = "-pulsecue-ui-test-completion-flow"

    /// Dates a new workout's start 8 hours back and each recorded set 7
    /// hours back, so the end-time check for a workout left running is
    /// reachable without waiting, and without touching the device clock.
    /// DEBUG-only; compiled out of Release.
    static let longWorkoutArgument = "-pulsecue-ui-test-long-workout"

    static func longWorkoutBackdate(_ args: [String] = ProcessInfo.processInfo.arguments) -> (start: TimeInterval, sets: TimeInterval)? {
        #if DEBUG
        return args.contains(longWorkoutArgument) ? (8 * 3600, 7 * 3600) : nil
        #else
        return nil
        #endif
    }

    /// Shows the profile onboarding alone, for a fixed fake account, over its
    /// own on-disk store so a relaunch can resume it. No server, no gate —
    /// the screen itself is what is under test. `…-reset` starts the store
    /// empty. DEBUG-only; compiled out of Release.
    static let profileOnboardingArgument = "-pulsecue-ui-test-profile-onboarding"
    static let profileOnboardingResetArgument = "-pulsecue-ui-test-profile-onboarding-reset"

    static func isProfileOnboardingFixture(_ args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        #if DEBUG
        return args.contains(profileOnboardingArgument)
        #else
        return false
        #endif
    }

    /// Shows the first-launch cover in guest scope, offline, over its own
    /// on-disk store so a relaunch can resume or skip it. `…-reset` starts
    /// it fresh. DEBUG-only; compiled out of Release.
    static let guestFirstLaunchArgument = "-pulsecue-ui-test-guest-first-launch"
    static let guestFirstLaunchResetArgument = "-pulsecue-ui-test-guest-first-launch-reset"

    static func isGuestFirstLaunchFixture(_ args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        #if DEBUG
        return args.contains(guestFirstLaunchArgument)
        #else
        return false
        #endif
    }

    /// Seeds an exact number of user-saved routines into an in-memory store
    /// and skips onboarding: `-pulsecue-ui-test-training-routines <n>`.
    ///
    /// The quick-plan fixture reads the *persistent* store, so how many
    /// routines Training shows there depends on whatever the simulator was
    /// left holding. That is fine for tests about a screen existing and
    /// useless for tests about what a list of a given length does to the
    /// screen around it. DEBUG-only; Release honours no launch argument.
    static let trainingRoutinesArgument = "-pulsecue-ui-test-training-routines"

    /// The requested count, or nil when the fixture was not asked for.
    /// A count of 0 is meaningful — it is the empty-library state.
    static func requestedTrainingRoutineCount(
        _ args: [String] = ProcessInfo.processInfo.arguments
    ) -> Int? {
        #if DEBUG
        guard let index = args.firstIndex(of: trainingRoutinesArgument),
              args.indices.contains(index + 1),
              let count = Int(args[index + 1]),
              count >= 0
        else { return nil }
        return count
        #else
        return nil
        #endif
    }

    /// The custom-machine, quick-plan, and completion fixtures are the only
    /// launch modes allowed to update onboarding. Isolated DEBUG roots win when
    /// arguments are accidentally combined, preserving their
    /// no-UserDefaults-write guarantee.
    static func shouldCompleteCustomMachineOnboarding(
        _ args: [String] = ProcessInfo.processInfo.arguments
    ) -> Bool {
        // DEBUG-only fixture: Release never skips onboarding via a launch
        // argument, so a production build always shows the real first-run flow.
        #if DEBUG
        guard args.contains(customMachineFlowArgument)
            || args.contains(quickPlanFlowArgument)
            || args.contains(completionFlowArgument)
            || requestedTrainingRoutineCount(args) != nil
        else { return false }
        return requestedGlassUIRoute(args) == nil && !isFormGuideDebugRoute(args)
        #else
        return false
        #endif
    }

    /// Test/development-only: opens a deterministic 3D Form Guide directly at
    /// launch for visual/screenshot review. Recognized only in DEBUG builds
    /// (see `ContentView`); it presents an existing guide, persists nothing,
    /// and never appears on any normal user path.
    static let formGuide3DArgument = "-pulsecue-ui-test-form-guide-3d"
    /// Optional companion: `-pulsecue-ui-test-exercise-id <exerciseId>` selects
    /// which of the 10 guided exercises to open (defaults to chest press).
    static let formGuide3DExerciseIdArgument = "-pulsecue-ui-test-exercise-id"

    /// Optional companion: `-pulsecue-ui-test-progress <0..1>` freezes the
    /// guide at a static cycle progress for deterministic screenshots.
    static let formGuide3DProgressArgument = "-pulsecue-ui-test-progress"

    #if DEBUG
    /// Opens one isolated, deterministic Glass UI state. The argument and
    /// route values are compiled out of Release builds.
    static let glassUIRouteArgument = "-pulsecue-debug-glass-ui-route"

    static func requestedGlassUIRoute(
        _ args: [String] = ProcessInfo.processInfo.arguments
    ) -> GlassUIVisualQARoute? {
        guard let index = args.firstIndex(of: glassUIRouteArgument),
              args.indices.contains(index + 1)
        else { return nil }
        return GlassUIVisualQARoute(rawValue: args[index + 1])
    }
    #endif

    /// Pure launch-mode selection (testable): the requested exercise id for
    /// the deterministic guide route, or `nil` when the route argument is
    /// absent. Whether this is honored is gated by `#if DEBUG` at the call
    /// site — in Release the route has no effect.
    static func requestedFormGuideExerciseId(_ args: [String] = ProcessInfo.processInfo.arguments) -> String? {
        guard args.contains(formGuide3DArgument) else { return nil }
        if let i = args.firstIndex(of: formGuide3DExerciseIdArgument), i + 1 < args.count {
            return args[i + 1]
        }
        return "machine_chest_press"
    }

    /// Optional static progress for the guide route (`nil` = animate normally).
    static func requestedFormGuideProgress(_ args: [String] = ProcessInfo.processInfo.arguments) -> Float? {
        guard args.contains(formGuide3DArgument),
              let i = args.firstIndex(of: formGuide3DProgressArgument), i + 1 < args.count,
              let v = Float(args[i + 1]) else { return nil }
        return min(max(v, 0), 1)
    }

    /// Whether launching straight into the isolated debug guide root. This is
    /// the ONE predicate the app uses to fork startup — always evaluated
    /// inside `#if DEBUG`, so Release never forks.
    static func isFormGuideDebugRoute(_ args: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        args.contains(formGuide3DArgument)
    }
}

// MARK: - SwiftData schema versioning
//
// Adding the gym workout flow introduced `Gym` and `GymMachine` to
// the SwiftData store. SwiftData on iOS 17/18 can lightweight-migrate
// purely additive schema changes when an explicit `VersionedSchema`
// + `SchemaMigrationPlan` is provided. Without a plan, opening an
// existing on-disk store created by V1 can `fatalError` at launch,
// which is what manifested as a black launch screen on devices with
// any prior install of the app.
//
// V1 → V2 is additive only (two new entities); no data transform is
// required, so the stage is `.lightweight`.
//
// V2 → V3 adds `CustomMachine` (user-created gym equipment). It is a
// single new entity with no change to any existing model, so it is again
// purely additive and lightweight — existing rows are not enumerated or
// mutated. See Docs for the V3 schema / rollback note.
//
// V3 → V4 adds ONE optional attribute, `Step.exerciseId: String?`. Unlike
// V1→V2 / V2→V3 (which added whole new *entities*), this changes an
// existing entity's shape. Historical V1/V2/V3 must keep the pre-V4 `Step`
// shape so their on-disk schema hashes stay identical to what already
// shipped. Since every prior version referenced the same shared top-level
// `Step`, adding a property there would silently mutate the historical
// schemas too. To avoid that, V1/V2/V3 pin a version-specific legacy Step
// (`PulseCueSchemaV1.Step`, same entity name "Step", pre-V4 attributes),
// and only V4 uses the current top-level `Step` (with `exerciseId`). The
// added attribute is optional, so V3 → V4 is `.lightweight`: existing rows
// gain `exerciseId == nil` with no enumeration, transform, or title
// backfill. Proven both by a synthetic historical-schema migration test and
// by migrating a fixture generated with the actual pre-PR #132 source at
// commit 1974ab87200d4f9e023e57b2815717885b0f6cc7.

enum PulseCueSchemaV1: VersionedSchema {
    static var versionIdentifier = Schema.Version(1, 0, 0)

    /// Version-specific historical `Step` (schemas V1–V3). Mirrors the
    /// pre-V4 shipped `Step` exactly — same entity name "Step" and the same
    /// attributes, with NO `exerciseId`. Referenced by V1/V2/V3 so their
    /// schema shape remains compatible with already-shipped stores; V4 uses
    /// the current top-level `Step`. Compatibility is guarded by an actual
    /// pre-PR #132 source-generated V3 fixture. Not used by app code.
    @Model
    final class Step {
        @Attribute(.unique) var id: UUID
        var routineId: UUID
        var order: Int
        var title: String
        var sets: Int
        var repsTarget: Int
        var restSeconds: Int
        var note: String
        var isWarmup: Bool

        init(
            id: UUID = UUID(),
            routineId: UUID,
            order: Int,
            title: String,
            sets: Int,
            repsTarget: Int,
            restSeconds: Int,
            note: String = "",
            isWarmup: Bool = false
        ) {
            self.id = id
            self.routineId = routineId
            self.order = order
            self.title = title
            self.sets = sets
            self.repsTarget = repsTarget
            self.restSeconds = restSeconds
            self.note = note
            self.isWarmup = isWarmup
        }
    }

    /// Version-specific historical `Routine` (schemas V1–V4). Mirrors the
    /// pre-V5 shipped `Routine` exactly — same entity name "Routine" and the
    /// same attributes, with NO `origin`. V5 uses the current top-level
    /// `Routine`, which adds `origin`. Not used by app code.
    @Model
    final class Routine {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var updatedAt: Date
        var isPinned: Bool

        init(
            id: UUID = UUID(),
            name: String,
            createdAt: Date = Date(),
            updatedAt: Date = Date(),
            isPinned: Bool = false
        ) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.isPinned = isPinned
        }
    }

    /// Version-specific historical `Session` (schemas V1–V5). Mirrors the
    /// pre-V6 shipped `Session` exactly — same entity name "Session" and the
    /// same attributes, with NO `ownerAccountID`. V6 uses the current
    /// top-level `Session`. Not used by app code.
    @Model
    final class Session {
        @Attribute(.unique) var id: UUID
        var routineId: UUID
        var dayDate: Date
        var startedAt: Date
        var endedAt: Date?
        var status: SessionStatus
        var totalSeconds: Int

        init(
            id: UUID = UUID(),
            routineId: UUID,
            dayDate: Date,
            startedAt: Date = Date(),
            endedAt: Date? = nil,
            status: SessionStatus = .inProgress,
            totalSeconds: Int = 0
        ) {
            self.id = id
            self.routineId = routineId
            self.dayDate = dayDate
            self.startedAt = startedAt
            self.endedAt = endedAt
            self.status = status
            self.totalSeconds = totalSeconds
        }
    }

    /// Version-specific historical `StepResult` (schemas V1–V5). Mirrors the
    /// pre-V6 shipped `StepResult` exactly, with NO `ownerAccountID`. Not used
    /// by app code.
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
        }
    }

    /// Version-specific historical health models (schemas V1–V7). Each mirrors
    /// the pre-V8 shipped model exactly — same entity name, same attributes,
    /// same `.unique` — with NO `ownerAccountID`, and `DayLog.date` still
    /// globally unique. None of the three changed shape between V1 and V7
    /// (verified against git history), so one pinned copy serves all seven
    /// versions. V8 uses the current top-level models. Not used by app code.
    @Model
    final class DayLog {
        @Attribute(.unique) var date: Date
        var intakeCalories: Int?
        var exerciseCalories: Int?
        var sleepMinutes: Int?
        var weightKg: Double?
        var note: String?

        init(
            date: Date,
            intakeCalories: Int? = nil,
            exerciseCalories: Int? = nil,
            sleepMinutes: Int? = nil,
            weightKg: Double? = nil,
            note: String? = nil
        ) {
            self.date = date
            self.intakeCalories = intakeCalories
            self.exerciseCalories = exerciseCalories
            self.sleepMinutes = sleepMinutes
            self.weightKg = weightKg
            self.note = note
        }
    }

    @Model
    final class MealEntry {
        @Attribute(.unique) var id: UUID
        var dayDate: Date
        var slotRaw: String
        var name: String
        var kcal: Int
        var proteinGrams: Int?
        var carbGrams: Int?
        var fatGrams: Int?
        var statusRaw: String
        var sourceRaw: String
        var note: String?
        var createdAt: Date

        init(
            id: UUID = UUID(),
            dayDate: Date,
            slotRaw: String,
            name: String,
            kcal: Int,
            proteinGrams: Int? = nil,
            carbGrams: Int? = nil,
            fatGrams: Int? = nil,
            statusRaw: String,
            sourceRaw: String,
            note: String? = nil,
            createdAt: Date
        ) {
            self.id = id
            self.dayDate = dayDate
            self.slotRaw = slotRaw
            self.name = name
            self.kcal = kcal
            self.proteinGrams = proteinGrams
            self.carbGrams = carbGrams
            self.fatGrams = fatGrams
            self.statusRaw = statusRaw
            self.sourceRaw = sourceRaw
            self.note = note
            self.createdAt = createdAt
        }
    }

    @Model
    final class UserProfile {
        @Attribute(.unique) var id: UUID
        var heightCm: Int
        var ageYears: Int
        var biologicalSexRaw: String
        var activityFactorRaw: String
        var goalWeightKg: Double
        var weeklyChangeKg: Double
        var updatedAt: Date

        init(
            id: UUID = UUID(),
            heightCm: Int,
            ageYears: Int,
            biologicalSexRaw: String,
            activityFactorRaw: String,
            goalWeightKg: Double,
            weeklyChangeKg: Double,
            updatedAt: Date
        ) {
            self.id = id
            self.heightCm = heightCm
            self.ageYears = ageYears
            self.biologicalSexRaw = biologicalSexRaw
            self.activityFactorRaw = activityFactorRaw
            self.goalWeightKg = goalWeightKg
            self.weeklyChangeKg = weeklyChangeKg
            self.updatedAt = updatedAt
        }
    }

    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV1.Routine.self,
            PulseCueSchemaV1.Step.self,
            PulseCueSchemaV1.Session.self,
            PulseCueSchemaV1.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self
        ]
    }
}

enum PulseCueSchemaV2: VersionedSchema {
    static var versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV1.Routine.self,
            PulseCueSchemaV1.Step.self,
            PulseCueSchemaV1.Session.self,
            PulseCueSchemaV1.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self,
            Gym.self,
            GymMachine.self
        ]
    }
}

enum PulseCueSchemaV3: VersionedSchema {
    static var versionIdentifier = Schema.Version(3, 0, 0)
    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV1.Routine.self,
            PulseCueSchemaV1.Step.self,
            PulseCueSchemaV1.Session.self,
            PulseCueSchemaV1.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self,
            Gym.self,
            GymMachine.self,
            CustomMachine.self
        ]
    }
}

enum PulseCueSchemaV4: VersionedSchema {
    static var versionIdentifier = Schema.Version(4, 0, 0)

    /// `Step` exactly as it shipped from V4 (`exerciseId`) through V18.
    /// Frozen when V19 added `supersetGroupId` so V4–V18 keep describing the
    /// on-disk shape.
    @Model
    final class Step {
        @Attribute(.unique) var id: UUID
        var routineId: UUID
        var order: Int
        var title: String
        var sets: Int
        var repsTarget: Int
        var restSeconds: Int
        var note: String
        var isWarmup: Bool
        var exerciseId: String?

        init(
            id: UUID = UUID(),
            routineId: UUID,
            order: Int,
            title: String,
            sets: Int,
            repsTarget: Int,
            restSeconds: Int,
            note: String = "",
            isWarmup: Bool = false,
            exerciseId: String? = nil
        ) {
            self.id = id
            self.routineId = routineId
            self.order = order
            self.title = title
            self.sets = sets
            self.repsTarget = repsTarget
            self.restSeconds = restSeconds
            self.note = note
            self.isWarmup = isWarmup
            self.exerciseId = exerciseId
        }
    }
    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV1.Routine.self,
            PulseCueSchemaV4.Step.self,
            PulseCueSchemaV1.Session.self,
            PulseCueSchemaV1.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self,
            Gym.self,
            GymMachine.self,
            CustomMachine.self
        ]
    }
}

/// Adds `Routine.storedOrigin` so workout-generated routines can be kept out
/// of the library. Lightweight: the new attribute is optional, so existing
/// rows migrate to nil, which `Routine.origin` reads as `.userSaved` — every
/// pre-V5 routine stays visible.
enum PulseCueSchemaV5: VersionedSchema {
    static var versionIdentifier = Schema.Version(5, 0, 0)

    /// `Routine` exactly as it shipped from V5 through V10. Frozen when V11
    /// added the saved-plan link so V5–V10 keep describing the on-disk shape
    /// (the live type would change their hashes and orphan existing stores).
    @Model
    final class Routine {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var updatedAt: Date
        var isPinned: Bool
        var storedOrigin: RoutineOrigin?

        init(
            id: UUID = UUID(),
            name: String,
            createdAt: Date = Date(),
            updatedAt: Date = Date(),
            isPinned: Bool = false,
            storedOrigin: RoutineOrigin? = .userSaved
        ) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.isPinned = isPinned
            self.storedOrigin = storedOrigin
        }
    }

    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV5.Routine.self,
            PulseCueSchemaV4.Step.self,
            PulseCueSchemaV1.Session.self,
            PulseCueSchemaV1.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self,
            Gym.self,
            GymMachine.self,
            CustomMachine.self
        ]
    }
}

/// Adds the account-scoped sync foundation: `Session.ownerAccountID` and
/// `StepResult.ownerAccountID`, plus the `SyncCursor` and `SyncOutboxItem`
/// entities.
///
/// Lightweight on both counts. The two attributes are optional, so every row
/// that already exists migrates to `nil` — which `AccountScopedSyncStore`
/// reads as guest, unowned data. That is the only safe default: history
/// recorded before this version says nothing about which account it belongs
/// to, and assigning it to whoever happens to be signed in is exactly the
/// move this whole foundation exists to make impossible. It becomes owned
/// only through an explicit `adoptGuestWorkoutData` call. The two new
/// entities are additive, like V1→V2 and V2→V3 before them.
enum PulseCueSchemaV6: VersionedSchema {
    static var versionIdentifier = Schema.Version(6, 0, 0)

    /// `StepResult` exactly as it shipped from V6 through V11. Frozen when V12
    /// added `weightKg` so V6–V11 keep describing the on-disk shape (the live
    /// type would change their hashes and orphan existing stores).
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
        }
    }

    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV5.Routine.self,
            PulseCueSchemaV4.Step.self,
            Session.self,
            PulseCueSchemaV6.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self,
            Gym.self,
            GymMachine.self,
            CustomMachine.self,
            SyncCursor.self,
            SyncOutboxItem.self
        ]
    }
}

/// Adds `SyncTombstone`: which entities an account has deleted, for good.
///
/// Purely additive — one new entity, no change to any existing model — so it
/// is lightweight and existing rows are never enumerated. Nothing is
/// backfilled: a store upgrading to V7 has no tombstones, which is correct,
/// because nothing has been uploaded yet and so nothing has been deleted
/// server-side to remember.
enum PulseCueSchemaV7: VersionedSchema {
    static var versionIdentifier = Schema.Version(7, 0, 0)
    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV5.Routine.self,
            PulseCueSchemaV4.Step.self,
            Session.self,
            PulseCueSchemaV6.StepResult.self,
            PulseCueSchemaV1.DayLog.self,
            PulseCueSchemaV1.MealEntry.self,
            PulseCueSchemaV1.UserProfile.self,
            Gym.self,
            GymMachine.self,
            CustomMachine.self,
            SyncCursor.self,
            SyncOutboxItem.self,
            SyncTombstone.self
        ]
    }
}

/// Adds account ownership to health and nutrition data: `ownerAccountID` on
/// `DayLog`, `MealEntry` and `UserProfile` (V1–V7 keep the owner-less pinned
/// `PulseCueSchemaV1` copies, so their shipped hashes are untouched).
///
/// - Every pre-existing row migrates to `ownerAccountID == nil` — guest data.
///   Nothing is attributed to whoever is signed in; that only ever happens
///   through an explicit guest adoption (not part of this version).
/// - `DayLog.date` loses its global `.unique`. Guest, A and B each need their
///   own log for the same day. Per-owner uniqueness moves to the new
///   `DayLog.scopedDayKey` (`.unique`, "<owner or guest>|<exact date bits>"),
///   which collides exactly when (owner, date) does — the same upsert
///   semantics `date` had, now scoped. iOS 17 has no compound `#Unique`.
/// - `MealEntry.id` / `UserProfile.id` stay globally unique. One profile per
///   owner is left to the repository; the schema does not enforce it.
///
/// Lightweight stage: it adds the optional columns and drops the `date`
/// constraint. Legacy DayLogs come out with `scopedDayKey == nil`, and
/// `backfillScopedDayKeys` fills them as soon as the container opens. That
/// cannot collide: pre-V8 dates were globally unique and every legacy row is
/// guest. It is not a `.custom` stage because a custom stage in the plan makes
/// every container opened at an intermediate version through the plan fail
/// to load (observed on the V2–V7 migration tests). Owners are never touched.
enum PulseCueSchemaV8: VersionedSchema {
    static var versionIdentifier = Schema.Version(8, 0, 0)

    /// Idempotent; a no-op once every DayLog has its key.
    static func backfillScopedDayKeys(in context: ModelContext) throws {
        let pending = try context.fetch(FetchDescriptor<DayLog>(
            predicate: #Predicate { $0.scopedDayKey == nil }
        ))
        guard !pending.isEmpty else { return }
        for log in pending {
            log.refreshScopedDayKey()
        }
        try context.save()
    }
    /// The V8/V9 profile, pinned when V10 added the training fields to the
    /// shared `UserProfile` — the same reason V1 pins its models: V8 and V9
    /// must keep the hash they shipped with.
    @Model
    final class UserProfile {
        @Attribute(.unique) var id: UUID
        var heightCm: Int
        var ageYears: Int
        var biologicalSexRaw: String
        var activityFactorRaw: String
        var goalWeightKg: Double
        var weeklyChangeKg: Double
        var updatedAt: Date
        var ownerAccountID: UUID?

        init(
            id: UUID = UUID(),
            heightCm: Int,
            ageYears: Int,
            biologicalSexRaw: String,
            activityFactorRaw: String,
            goalWeightKg: Double,
            weeklyChangeKg: Double,
            updatedAt: Date,
            ownerAccountID: UUID?
        ) {
            self.id = id
            self.heightCm = heightCm
            self.ageYears = ageYears
            self.biologicalSexRaw = biologicalSexRaw
            self.activityFactorRaw = activityFactorRaw
            self.goalWeightKg = goalWeightKg
            self.weeklyChangeKg = weeklyChangeKg
            self.updatedAt = updatedAt
            self.ownerAccountID = ownerAccountID
        }
    }

    static var models: [any PersistentModel.Type] {
        [
            PulseCueSchemaV5.Routine.self,
            PulseCueSchemaV4.Step.self,
            Session.self,
            PulseCueSchemaV6.StepResult.self,
            DayLog.self,
            MealEntry.self,
            PulseCueSchemaV8.UserProfile.self,
            Gym.self,
            GymMachine.self,
            CustomMachine.self,
            SyncCursor.self,
            SyncOutboxItem.self,
            SyncTombstone.self
        ]
    }
}

/// Adds `PendingAccountLocalCleanup`: the durable receipt of a server-confirmed
/// account deletion whose local cleanup has not finished.
///
/// Purely additive — one new entity, no change to any existing model — so it
/// is lightweight and existing rows are never enumerated. A store upgrading to
/// V9 has no markers, which is correct: before V9 no deletion was recorded.
enum PulseCueSchemaV9: VersionedSchema {
    static var versionIdentifier = Schema.Version(9, 0, 0)
    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV8.models + [PendingAccountLocalCleanup.self]
    }
}

/// Adds the training profile and the onboarding marker to `UserProfile`:
/// five optional attributes, no default that means anything, so the stage is
/// lightweight and a migrated profile reads as "never onboarded".
enum PulseCueSchemaV10: VersionedSchema {
    static var versionIdentifier = Schema.Version(10, 0, 0)
    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV9.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV8.UserProfile.self) ? UserProfile.self : $0
        }
    }
}

/// Adds `SavedTrainingPlan` and two optional links on `Routine`
/// (`savedTrainingPlanId`, `planDayIndex`). Purely additive: existing routines
/// migrate with nil links and stay ordinary routines, so the stage is
/// lightweight and no row is rewritten or removed.
enum PulseCueSchemaV11: VersionedSchema {
    static var versionIdentifier = Schema.Version(11, 0, 0)

    /// `Routine` exactly as it shipped from V11 through V19. Frozen when V20
    /// added ownership, so V11–V19 keep describing the on-disk shape.
    @Model
    final class Routine {
        @Attribute(.unique) var id: UUID
        var name: String
        var createdAt: Date
        var updatedAt: Date
        var isPinned: Bool
        var storedOrigin: RoutineOrigin?
        var savedTrainingPlanId: UUID?
        var planDayIndex: Int?

        var origin: RoutineOrigin { storedOrigin ?? .userSaved }

        init(id: UUID = UUID(), name: String, createdAt: Date = Date(), updatedAt: Date = Date(),
             isPinned: Bool = false, origin: RoutineOrigin? = .userSaved,
             savedTrainingPlanId: UUID? = nil, planDayIndex: Int? = nil) {
            self.id = id
            self.name = name
            self.createdAt = createdAt
            self.updatedAt = updatedAt
            self.isPinned = isPinned
            self.storedOrigin = origin
            self.savedTrainingPlanId = savedTrainingPlanId
            self.planDayIndex = planDayIndex
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV10.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV5.Routine.self) ? Routine.self : $0
        } + [SavedTrainingPlan.self]
    }
}

/// Adds `StepResult.weightKg`: the load actually used for each set. Optional
/// with no meaningful default, so the stage is lightweight and every existing
/// result migrates to `nil` ("not recorded") — never to 0.
enum PulseCueSchemaV12: VersionedSchema {
    static var versionIdentifier = Schema.Version(12, 0, 0)

    /// `StepResult` exactly as it shipped in V12. Frozen when V13 added
    /// `plannedSetsAtExecution` so V12 keeps describing the on-disk shape (the
    /// live type would change its hash and orphan existing stores).
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV11.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV6.StepResult.self) ? PulseCueSchemaV12.StepResult.self : $0
        }
    }
}

/// Adds `StepResult.plannedSetsAtExecution`: the set count a step was planned
/// for when the session ran it. Optional, so the stage is lightweight and
/// every existing result migrates to `nil` ("unknown") — nothing is backfilled
/// from the live `Step.sets` or inferred from the recorded sets.
enum PulseCueSchemaV13: VersionedSchema {
    static var versionIdentifier = Schema.Version(13, 0, 0)

    /// `StepResult` exactly as it shipped in V13. Frozen when V14 added the
    /// exercise-identity snapshot so V13 keeps describing the on-disk shape
    /// (the live type would change its hash and orphan existing stores).
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?
        var plannedSetsAtExecution: Int?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil,
            plannedSetsAtExecution: Int? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
            self.plannedSetsAtExecution = plannedSetsAtExecution
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV12.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV12.StepResult.self) ? PulseCueSchemaV13.StepResult.self : $0
        }
    }
}

/// Adds `StepResult.exerciseIdAtExecution` / `exerciseTitleAtExecution`: the
/// exercise a step was when the session ran it. `Step` is mutable (Runner
/// replacement, Routine Editor), so it cannot say what an earlier session did.
/// Both optional, so the stage is lightweight and every existing result
/// migrates to `nil` ("unknown") — never backfilled from the live `Step`,
/// which may already have been replaced.
enum PulseCueSchemaV14: VersionedSchema {
    static var versionIdentifier = Schema.Version(14, 0, 0)

    /// `StepResult` exactly as it shipped in V14. Frozen when V15 added
    /// `actualDurationSeconds` so V14 keeps describing the on-disk shape.
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?
        var plannedSetsAtExecution: Int?
        var exerciseIdAtExecution: String?
        var exerciseTitleAtExecution: String?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil,
            plannedSetsAtExecution: Int? = nil,
            exerciseIdAtExecution: String? = nil,
            exerciseTitleAtExecution: String? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
            self.plannedSetsAtExecution = plannedSetsAtExecution
            self.exerciseIdAtExecution = exerciseIdAtExecution
            self.exerciseTitleAtExecution = exerciseTitleAtExecution
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV13.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV13.StepResult.self) ? PulseCueSchemaV14.StepResult.self : $0
        }
    }
}

/// Adds `StepResult.actualDurationSeconds`: how long a set of a timed
/// exercise actually ran. Optional, so the stage is lightweight and every
/// existing result migrates to `nil` ("not recorded") — never derived from an
/// older timed result's rep count.
enum PulseCueSchemaV15: VersionedSchema {
    static var versionIdentifier = Schema.Version(15, 0, 0)

    /// `StepResult` exactly as it shipped in V15. Frozen when V16 added
    /// `repsInReserve` so V15 keeps describing the on-disk shape.
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?
        var plannedSetsAtExecution: Int?
        var exerciseIdAtExecution: String?
        var exerciseTitleAtExecution: String?
        var actualDurationSeconds: Int?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil,
            plannedSetsAtExecution: Int? = nil,
            exerciseIdAtExecution: String? = nil,
            exerciseTitleAtExecution: String? = nil,
            actualDurationSeconds: Int? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
            self.plannedSetsAtExecution = plannedSetsAtExecution
            self.exerciseIdAtExecution = exerciseIdAtExecution
            self.exerciseTitleAtExecution = exerciseTitleAtExecution
            self.actualDurationSeconds = actualDurationSeconds
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV14.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV14.StepResult.self) ? PulseCueSchemaV15.StepResult.self : $0
        }
    }
}

/// Adds `StepResult.repsInReserve`: how many more reps the user felt they had
/// left at the end of a done rep-counted set (RIR, 0...4, 4 meaning "4+").
/// Optional, so the stage is lightweight and every existing result migrates
/// to `nil` ("not recorded") — never guessed. Local only for now: the server
/// `step_results` table has no column for it yet.
enum PulseCueSchemaV16: VersionedSchema {
    static var versionIdentifier = Schema.Version(16, 0, 0)

    /// `StepResult` exactly as it shipped in V16. Frozen when V17 added
    /// `setTypeRaw` so V16 keeps describing the on-disk shape.
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?
        var plannedSetsAtExecution: Int?
        var exerciseIdAtExecution: String?
        var exerciseTitleAtExecution: String?
        var actualDurationSeconds: Int?
        var repsInReserve: Int?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil,
            plannedSetsAtExecution: Int? = nil,
            exerciseIdAtExecution: String? = nil,
            exerciseTitleAtExecution: String? = nil,
            actualDurationSeconds: Int? = nil,
            repsInReserve: Int? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
            self.plannedSetsAtExecution = plannedSetsAtExecution
            self.exerciseIdAtExecution = exerciseIdAtExecution
            self.exerciseTitleAtExecution = exerciseTitleAtExecution
            self.actualDurationSeconds = actualDurationSeconds
            self.repsInReserve = repsInReserve
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV15.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV15.StepResult.self) ? PulseCueSchemaV16.StepResult.self : $0
        }
    }
}

/// Adds `StepResult.setTypeRaw`: whether a set was a warm-up or a working set
/// (`WorkoutSetType`). Optional, so the stage is lightweight and every
/// existing result migrates to `nil`, read as a working set — exactly how it
/// counted before. Local only for now: the server `step_results` table has no
/// column for it.
enum PulseCueSchemaV17: VersionedSchema {
    static var versionIdentifier = Schema.Version(17, 0, 0)

    /// `StepResult` exactly as it shipped in V17. Frozen when V18 added
    /// `dropParentResultId` so V17 keeps describing the on-disk shape.
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?
        var plannedSetsAtExecution: Int?
        var exerciseIdAtExecution: String?
        var exerciseTitleAtExecution: String?
        var actualDurationSeconds: Int?
        var repsInReserve: Int?
        var setTypeRaw: String?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil,
            plannedSetsAtExecution: Int? = nil,
            exerciseIdAtExecution: String? = nil,
            exerciseTitleAtExecution: String? = nil,
            actualDurationSeconds: Int? = nil,
            repsInReserve: Int? = nil,
            setTypeRaw: String? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
            self.plannedSetsAtExecution = plannedSetsAtExecution
            self.exerciseIdAtExecution = exerciseIdAtExecution
            self.exerciseTitleAtExecution = exerciseTitleAtExecution
            self.actualDurationSeconds = actualDurationSeconds
            self.repsInReserve = repsInReserve
            self.setTypeRaw = setTypeRaw
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV16.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV16.StepResult.self) ? PulseCueSchemaV17.StepResult.self : $0
        }
    }
}

/// Adds `StepResult.dropParentResultId`: the working set a drop belongs to,
/// by its `StepResult.id`. Optional, so the stage is lightweight and every
/// existing result migrates to `nil`; existing drops keep reading their
/// parent from position until `DropParentBackfill` links them, a separate
/// step that never runs inside the migration. Local only for now: the server
/// `step_results` table has no column for it.
enum PulseCueSchemaV18: VersionedSchema {
    static var versionIdentifier = Schema.Version(18, 0, 0)

    /// `StepResult` exactly as it shipped in V18. Frozen when V19 added the
    /// superset fields so V18 keeps describing the on-disk shape.
    @Model
    final class StepResult {
        @Attribute(.unique) var id: UUID
        var sessionId: UUID
        var stepId: UUID
        var setIndex: Int
        var done: Bool
        var actualReps: Int?
        var memo: String?
        var ownerAccountID: UUID?
        var weightKg: Double?
        var plannedSetsAtExecution: Int?
        var exerciseIdAtExecution: String?
        var exerciseTitleAtExecution: String?
        var actualDurationSeconds: Int?
        var repsInReserve: Int?
        var setTypeRaw: String?
        var dropParentResultId: UUID?

        init(
            id: UUID = UUID(),
            sessionId: UUID,
            stepId: UUID,
            setIndex: Int,
            done: Bool,
            actualReps: Int? = nil,
            memo: String? = nil,
            ownerAccountID: UUID? = nil,
            weightKg: Double? = nil,
            plannedSetsAtExecution: Int? = nil,
            exerciseIdAtExecution: String? = nil,
            exerciseTitleAtExecution: String? = nil,
            actualDurationSeconds: Int? = nil,
            repsInReserve: Int? = nil,
            setTypeRaw: String? = nil,
            dropParentResultId: UUID? = nil
        ) {
            self.id = id
            self.sessionId = sessionId
            self.stepId = stepId
            self.setIndex = setIndex
            self.done = done
            self.actualReps = actualReps
            self.memo = memo
            self.ownerAccountID = ownerAccountID
            self.weightKg = weightKg
            self.plannedSetsAtExecution = plannedSetsAtExecution
            self.exerciseIdAtExecution = exerciseIdAtExecution
            self.exerciseTitleAtExecution = exerciseTitleAtExecution
            self.actualDurationSeconds = actualDurationSeconds
            self.repsInReserve = repsInReserve
            self.setTypeRaw = setTypeRaw
            self.dropParentResultId = dropParentResultId
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV17.models.map {
            ObjectIdentifier($0) == ObjectIdentifier(PulseCueSchemaV17.StepResult.self) ? PulseCueSchemaV18.StepResult.self : $0
        }
    }
}

/// Adds supersets (#295): `Step.supersetGroupId`, and on `StepResult` the
/// group and position the set was recorded in
/// (`supersetGroupIdAtExecution`, `supersetPositionAtExecution`). All
/// optional, so the stage is lightweight and every existing step and result
/// migrates to `nil` — a plain exercise, exactly as before. Local only: the
/// server has no column for them. A store opened at V19 cannot be opened by
/// a V18 build again.
enum PulseCueSchemaV19: VersionedSchema {
    static var versionIdentifier = Schema.Version(19, 0, 0)

    /// `Step` exactly as it shipped in V19. Frozen when V20 added ownership
    /// and `updatedAt`, so V19 keeps describing the on-disk shape.
    @Model
    final class Step {
        @Attribute(.unique) var id: UUID
        var routineId: UUID
        var order: Int
        var title: String
        var sets: Int
        var repsTarget: Int
        var restSeconds: Int
        var note: String
        var isWarmup: Bool
        var exerciseId: String?
        var supersetGroupId: UUID?

        init(id: UUID = UUID(), routineId: UUID, order: Int, title: String, sets: Int, repsTarget: Int,
             restSeconds: Int, note: String = "", isWarmup: Bool = false, exerciseId: String? = nil,
             supersetGroupId: UUID? = nil) {
            self.id = id
            self.routineId = routineId
            self.order = order
            self.title = title
            self.sets = sets
            self.repsTarget = repsTarget
            self.restSeconds = restSeconds
            self.note = note
            self.isWarmup = isWarmup
            self.exerciseId = exerciseId
            self.supersetGroupId = supersetGroupId
        }
    }

    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV18.models.map { model -> any PersistentModel.Type in
            switch ObjectIdentifier(model) {
            case ObjectIdentifier(PulseCueSchemaV18.StepResult.self): return StepResult.self
            case ObjectIdentifier(PulseCueSchemaV4.Step.self): return Step.self
            default: return model
            }
        }
    }
}

/// Adds ownership to routines and steps for Routine sync (#306):
/// `Routine.ownerAccountID` and `Routine.ownershipRaw`, `Step.ownerAccountID`
/// and `Step.updatedAt`. All optional, so the stage is lightweight and every
/// existing row migrates to nil — "not yet classified", which is never
/// synced. `RoutineOwnershipBackfill` then classifies them from the sessions
/// that used them; nothing is assigned to whoever is signed in. A store
/// opened at V20 cannot be opened by a V19 build again.
enum PulseCueSchemaV20: VersionedSchema {
    static var versionIdentifier = Schema.Version(20, 0, 0)
    static var models: [any PersistentModel.Type] {
        PulseCueSchemaV19.models.map { model -> any PersistentModel.Type in
            switch ObjectIdentifier(model) {
            case ObjectIdentifier(PulseCueSchemaV11.Routine.self): return Routine.self
            case ObjectIdentifier(PulseCueSchemaV19.Step.self): return Step.self
            default: return model
            }
        }
    }
}

enum PulseCueMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [
            PulseCueSchemaV1.self,
            PulseCueSchemaV2.self,
            PulseCueSchemaV3.self,
            PulseCueSchemaV4.self,
            PulseCueSchemaV5.self,
            PulseCueSchemaV6.self,
            PulseCueSchemaV7.self,
            PulseCueSchemaV8.self,
            PulseCueSchemaV9.self,
            PulseCueSchemaV10.self,
            PulseCueSchemaV11.self,
            PulseCueSchemaV12.self,
            PulseCueSchemaV13.self,
            PulseCueSchemaV14.self,
            PulseCueSchemaV15.self,
            PulseCueSchemaV16.self,
            PulseCueSchemaV17.self,
            PulseCueSchemaV18.self,
            PulseCueSchemaV19.self,
            PulseCueSchemaV20.self
        ]
    }

    static var stages: [MigrationStage] {
        [
            .lightweight(
                fromVersion: PulseCueSchemaV1.self,
                toVersion: PulseCueSchemaV2.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV2.self,
                toVersion: PulseCueSchemaV3.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV3.self,
                toVersion: PulseCueSchemaV4.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV4.self,
                toVersion: PulseCueSchemaV5.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV5.self,
                toVersion: PulseCueSchemaV6.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV6.self,
                toVersion: PulseCueSchemaV7.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV7.self,
                toVersion: PulseCueSchemaV8.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV8.self,
                toVersion: PulseCueSchemaV9.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV9.self,
                toVersion: PulseCueSchemaV10.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV10.self,
                toVersion: PulseCueSchemaV11.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV11.self,
                toVersion: PulseCueSchemaV12.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV12.self,
                toVersion: PulseCueSchemaV13.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV13.self,
                toVersion: PulseCueSchemaV14.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV14.self,
                toVersion: PulseCueSchemaV15.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV15.self,
                toVersion: PulseCueSchemaV16.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV16.self,
                toVersion: PulseCueSchemaV17.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV17.self,
                toVersion: PulseCueSchemaV18.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV18.self,
                toVersion: PulseCueSchemaV19.self
            ),
            .lightweight(
                fromVersion: PulseCueSchemaV19.self,
                toVersion: PulseCueSchemaV20.self
            )
        ]
    }
}
