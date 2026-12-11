//
//  WorkoutDataScope.swift
//  Pulse Cue
//
//  Whose workout data this device is currently showing, resuming and syncing.
//
//  `AccountScopedSync` answered "who owns this row". This answers the other
//  half — "who is asking" — and the two meet in one predicate,
//  `matches(ownerAccountID:)`, so no screen gets to invent its own idea of
//  what belongs to the person in front of it. A History that filtered and a
//  Home that did not would not read as a bug; it would read as History being
//  broken, and the leak would be the part nobody noticed.
//
//  Three cases, and the third is the one that matters:
//
//    * `.guest` — no server session. Guest rows, and only guest rows.
//    * `.account(id)` — a server-confirmed account. That account's rows only.
//    * `.undetermined` — we cannot name the scope right now. **Nothing.**
//
//  `.undetermined` is not an error state to be smoothed over. At launch, while
//  a stored session is being confirmed, the honest answer to "whose data is
//  this" is "not known yet", and the two ways to smooth that over are both
//  wrong: showing guest data flashes somebody else's history at an account
//  holder, and guessing an account shows an account's history to whoever is
//  holding the phone. Showing nothing for the moment it takes to confirm is
//  the only answer that is never wrong.
//
//  **Offline is not undetermined.** A signed-in user in a basement gym must
//  still see their own history — that is most of what this app is for, and
//  `ServerAccountStore` is built around never treating a network failure as a
//  sign-out. So the last account the server actually confirmed is remembered
//  on this device, and `.unreachable` resolves to it. The remembered value is
//  a server-confirmed account UUID, the same one already written into every
//  row that account owns; it is not a provider subject and never becomes one.
//
//  A sign-out clears it, so the next launch after signing out is `.guest`
//  rather than a stale account.
//

import Foundation
import Combine
import SwiftData

/// Whose workout data is in scope right now.
enum WorkoutDataScope: Hashable {
    case guest
    case account(UUID)
    /// The scope is not knowable yet. Shows nothing, resumes nothing.
    case undetermined

    /// Whether a row with this owner belongs to the current scope.
    ///
    /// The single definition of "mine" for workout data. Views, the Runner and
    /// the sync boundary all ask this question here.
    func matches(ownerAccountID: UUID?) -> Bool {
        switch self {
        case .guest:
            return ownerAccountID == nil
        case let .account(id):
            return ownerAccountID == id
        case .undetermined:
            return false
        }
    }

    /// The account rows created right now belong to, or nil for guest.
    ///
    /// `.undetermined` deliberately has no answer — see `canCreateWorkouts`.
    var creationOwnerAccountID: UUID? {
        if case let .account(id) = self { return id }
        return nil
    }

    /// Whether a new workout may be started at all.
    ///
    /// False only while the scope is unknown. Starting one there would have to
    /// guess an owner, and the guess that looks harmless — "call it guest for
    /// now" — is the one that quietly makes an account holder's workout
    /// unsyncable and invisible the moment their session confirms.
    var canCreateWorkouts: Bool {
        self != .undetermined
    }

    /// The account this scope may sync as, if any.
    ///
    /// Guest data is never sync-eligible. It becomes eligible by being
    /// adopted, which is a decision only the person holding the phone makes —
    /// so there is deliberately no `owner ?? currentAccount` anywhere.
    var syncAccountID: UUID? {
        creationOwnerAccountID
    }

    // MARK: Filtering

    func visible(_ sessions: [Session]) -> [Session] {
        sessions.filter { matches(ownerAccountID: $0.ownerAccountID) }
    }

    func visible(_ results: [StepResult]) -> [StepResult] {
        results.filter { matches(ownerAccountID: $0.ownerAccountID) }
    }

    /// Whether a routine may be shown, edited or started in this scope (V20).
    ///
    /// An account's routine only to that account, a guest's only signed out —
    /// the rule sessions follow. A routine whose owner is not known (used by
    /// more than one owner before V20, or not yet classified) stays usable
    /// everywhere, as every routine was before V20, but is never synced.
    func canAccess(_ routine: Routine) -> Bool {
        switch routine.ownership {
        case .account?:
            if case let .account(id) = self { return routine.ownerAccountID == id }
            return false
        case .guest?:
            return self == .guest
        case .undetermined?, nil:
            return true
        }
    }

    func visible(_ routines: [Routine]) -> [Routine] {
        routines.filter(canAccess)
    }

    // MARK: Resolution

    /// The scope implied by an account state, given the last account the
    /// server confirmed on this device.
    ///
    /// Pure, so the whole policy can be read — and tested — in one place
    /// rather than inferred from what each screen happens to do.
    static func resolve(
        state: ServerAccountState,
        lastConfirmedAccountID: UUID?
    ) -> WorkoutDataScope {
        switch state {
        case .guest, .notConfigured:
            // No session, or no account feature in this build. Both are
            // ordinary, fully working states, and both mean guest data.
            return .guest

        case let .authenticated(profile):
            // Fail closed on an id we cannot read. Falling back to guest here
            // would silently hand an authenticated user a different data set
            // and make everything they then recorded unsyncable.
            guard let id = UUID(uuidString: profile.user.id) else { return .undetermined }
            return .account(id)

        case .unreachable:
            // A held session the server could not confirm this launch. The
            // account is known from the last confirmation; without one there
            // is nothing honest to show.
            guard let last = lastConfirmedAccountID else { return .undetermined }
            return .account(last)

        case .unresolved, .restoring, .signingIn:
            return .undetermined

        case .localCleanupFailed:
            // A sign-out that did not finish. Showing the account's data would
            // ignore what the user asked for; showing guest data would claim
            // the sign-out succeeded. Neither is true yet.
            return .undetermined
        }
    }
}

/// Everything a cached progress derivation reads, including whose data it is.
///
/// Progress screens cache their summary and recompute when their inputs
/// change, which means the cache is only as correct as the definition of
/// "inputs". Counting rows is not that definition: two accounts with ten
/// sessions each produce the same count, so switching between them left one
/// account looking at the other's totals — the cache never learned anything
/// had changed. Row identity catches that on its own, and the scope is carried
/// as well so the guarantee does not rest on two accounts never sharing a set
/// of ids.
struct ScopedProgressSignature: Equatable {
    let scope: WorkoutDataScope
    let history: HomeProgressSummary.ChangeSignature
    /// Present only on screens that actually render per-exercise insights.
    /// Nil elsewhere so Home and Training do not recompute their weekly totals
    /// every time a rep count is edited — a figure neither of them displays.
    let insights: WorkoutProgressQuery.InsightSignature?

    /// For the weekly summary alone.
    ///
    /// Takes the *unscoped* arrays and filters them here, so the signature and
    /// the value it guards cannot be computed over different inputs.
    init(
        scope: WorkoutDataScope,
        allSessions: [Session],
        allResults: [StepResult],
        routines: [Routine]
    ) {
        self.scope = scope
        self.history = HomeProgressSummary.changeSignature(
            sessions: scope.visible(allSessions),
            results: scope.visible(allResults),
            routines: routines
        )
        self.insights = nil
    }

    /// For a screen that also renders per-exercise insights.
    ///
    /// Steps are not scoped: a `Step` belongs to a routine, not to an account,
    /// and the insights only reach one through a result that is already in
    /// scope.
    init(
        scope: WorkoutDataScope,
        allSessions: [Session],
        allResults: [StepResult],
        routines: [Routine],
        allSteps: [Step]
    ) {
        self.scope = scope
        let visibleResults = scope.visible(allResults)
        self.history = HomeProgressSummary.changeSignature(
            sessions: scope.visible(allSessions),
            results: visibleResults,
            routines: routines
        )
        self.insights = WorkoutProgressQuery.insightSignature(
            steps: allSteps,
            results: visibleResults
        )
    }
}

/// The current scope as a write permission that a scope change revokes.
///
/// Holding a workout object is not the right to write through it. Every
/// change of scope starts a new generation, and a grant taken in an earlier
/// one never becomes valid again — not even when the scope comes back to the
/// same account (A → B → A): the workout must be re-opened under the new
/// generation. The generation is bumped synchronously where the scope is
/// set, so no action can run between the change and the revocation, and
/// SwiftUI coalescing A → B → A into "no change" cannot skip it.
@MainActor
final class WorkoutScopeAuthority {
    private(set) var scope: WorkoutDataScope
    private(set) var generation = 0

    init(scope: WorkoutDataScope) {
        self.scope = scope
    }

    /// Re-stating the same scope keeps every grant.
    func update(_ newScope: WorkoutDataScope) {
        guard newScope != scope else { return }
        scope = newScope
        generation += 1
        for observer in observers { observer(newScope) }
    }

    /// Called synchronously with every new generation, so state kept outside
    /// a grant (the rest timer) ends with it even when nothing re-renders.
    private var observers: [(WorkoutDataScope) -> Void] = []

    func addObserver(_ observer: @escaping (WorkoutDataScope) -> Void) {
        observers.append(observer)
    }

    struct Grant {
        let authority: WorkoutScopeAuthority
        let generation: Int
    }

    /// A grant to write rows owned by `ownerAccountID`, or nil when the
    /// current scope may not write them.
    func grant(forOwner ownerAccountID: UUID?) -> Grant? {
        scope.matches(ownerAccountID: ownerAccountID) ? Grant(authority: self, generation: generation) : nil
    }

    func isValid(_ grant: Grant, forOwner ownerAccountID: UUID?) -> Bool {
        grant.authority === self && grant.generation == generation && scope.matches(ownerAccountID: ownerAccountID)
    }
}

/// Publishes the current `WorkoutDataScope`, and remembers the last account
/// the server confirmed so offline launches stay in the right scope.
///
/// Observes `ServerAccountStore` rather than changing it: sign-in, sign-out
/// and deletion behave exactly as they did, and nothing here can end a
/// session.
@MainActor
final class WorkoutDataScopeResolver: ObservableObject {
    @Published private(set) var scope: WorkoutDataScope = .undetermined {
        didSet { authority.update(scope) }
    }
    /// Revokes what was opened under an earlier scope (see
    /// `WorkoutScopeAuthority`). Updated in step with `scope`.
    let authority = WorkoutScopeAuthority(scope: .undetermined)
    /// Whether this launch confirmed whose data the scope is: the server
    /// answered for the account, or there is no session (guest, or no account
    /// feature in this build). False for the offline fallback to the last
    /// confirmed account — fine for showing and resuming a workout, not enough
    /// for a button pressed outside the app (#281). Set before `scope`, so an
    /// observer of the new scope reads the matching value.
    private(set) var isOwnerVerified = false

    private let defaults: UserDefaults
    private var cancellable: AnyCancellable?
    /// Whether an account's server-confirmed deletion still has a pending
    /// local cleanup: true, false, or nil when that cannot be read.
    private let isPendingDeletion: (UUID) -> Bool?

    /// Where the last server-confirmed account id is kept. A UUID string, and
    /// nothing else about the person.
    static let lastConfirmedAccountKey = "sync.lastConfirmedAccountID"

    /// `isPendingDeletion` has no default on purpose: production must pass the
    /// marker store, and a forgotten argument must not mean "nothing pending".
    init(
        account: ServerAccountStore,
        defaults: UserDefaults = .standard,
        isPendingDeletion: @escaping (UUID) -> Bool?
    ) {
        self.defaults = defaults
        self.isPendingDeletion = isPendingDeletion
        apply(account.state)
        cancellable = account.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in self?.apply(state) }
    }

    /// For tests and previews: a fixed scope with no store behind it.
    init(fixed scope: WorkoutDataScope, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isPendingDeletion = { _ in false }
        self.isOwnerVerified = scope != .undetermined
        self.scope = scope
        authority.update(scope)
    }

    private func apply(_ state: ServerAccountState) {
        switch state {
        case let .authenticated(profile):
            // A deleted account is never remembered again, or its cleanup
            // could not finish removing it.
            if let id = UUID(uuidString: profile.user.id), isPendingDeletion(id) == false {
                defaults.set(id.uuidString, forKey: Self.lastConfirmedAccountKey)
            }
        case .guest:
            // A confirmed sign-out. Forgetting is the point: the next launch
            // must be guest, not a stale account.
            defaults.removeObject(forKey: Self.lastConfirmedAccountKey)
        case .unresolved, .restoring, .signingIn, .unreachable, .notConfigured, .localCleanupFailed:
            break
        }
        let resolved = WorkoutDataScope.resolve(
            state: state,
            lastConfirmedAccountID: lastConfirmedAccountID
        )
        // The deletion marker outranks every route to an account — a live
        // session or the offline fallback alike — and an unreadable marker
        // store is treated as pending. Its cleanup may have failed and left
        // the account's rows and remembered id behind; the scope, not the
        // cleanup, is what keeps them out of sight.
        let next: WorkoutDataScope
        if case let .account(id) = resolved, isPendingDeletion(id) != false {
            next = .undetermined
        } else {
            next = resolved
        }
        switch state {
        case .authenticated, .guest, .notConfigured:
            isOwnerVerified = next != .undetermined
        case .unresolved, .restoring, .signingIn, .unreachable, .localCleanupFailed:
            isOwnerVerified = false
        }
        scope = next
    }

    private var lastConfirmedAccountID: UUID? {
        defaults.string(forKey: Self.lastConfirmedAccountKey).flatMap(UUID.init(uuidString:))
    }
}
