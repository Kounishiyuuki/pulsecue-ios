/**
 * Bindings and shared types for the `pulsecue-api` Worker.
 *
 * This is a separate Worker from `pulsecue-gym-machine-api`. That one is
 * machine-to-machine: a static import key and short-lived HMAC tokens, with
 * no concept of a user. This one owns accounts and per-user data, so its
 * authorization model is entirely different and the two are kept apart
 * rather than sharing a router.
 */

export interface ApiEnv {
	/** D1 binding declared in `wrangler.api.jsonc`. */
	DB: D1Database;
	/**
	 * The bundle identifier Apple issues identity tokens for — the `aud`
	 * every token must carry. Not a secret (it is visible in the app), but
	 * it is environment-specific, so it is configured rather than compiled
	 * in. Verification refuses to run when it is unset: an empty audience
	 * would otherwise mean "accept a token minted for any Apple client".
	 */
	APPLE_AUDIENCE?: string;
	/**
	 * The `aud` every Google ID token must carry: PulseCue's **Web
	 * application ("server") OAuth client id**, the same value the iOS app
	 * sets as `GIDServerClientID`.
	 *
	 * Not the iOS OAuth client id. That one is `GIDClientID` and the reversed
	 * URL scheme on the app side, and it never appears in `aud` — configuring
	 * it here would reject every real token.
	 *
	 * Not a secret (a client id is public), but environment-specific, so it is
	 * configured rather than compiled in. Verification refuses to run when it
	 * is unset: an empty audience would mean "accept a token minted for any
	 * Google client", including one an attacker registered.
	 */
	GOOGLE_AUDIENCE?: string;

	// --- Apple token lifecycle ---
	//
	// These four are required *together* to exchange an authorization code and
	// to revoke a refresh token. None has a value in this repository: the
	// first three are configuration, `APPLE_PRIVATE_KEY` is a Worker secret.
	// With none of them set, Apple sign-in refuses rather than degrading into
	// an account that cannot be deleted per Apple's requirements.

	/** The app's bundle identifier / Services ID. Becomes the secret's `sub`. */
	APPLE_CLIENT_ID?: string;
	/** Apple Developer Team ID. Becomes the client secret's `iss`. */
	APPLE_TEAM_ID?: string;
	/** Key ID of the .p8 signing key. Becomes the client secret's `kid`. */
	APPLE_KEY_ID?: string;
	/**
	 * PKCS#8 PEM text of the .p8 private key. **A Worker secret** — set with
	 * `wrangler secret put`. Never in wrangler.api.jsonc, never committed.
	 */
	APPLE_PRIVATE_KEY?: string;

	/**
	 * Base64 of 32 random bytes: the AES-256-GCM key that encrypts stored
	 * refresh tokens. **A Worker secret.** Unset means Apple sign-in refuses —
	 * storing the token in plaintext is not an alternative.
	 */
	APPLE_TOKEN_ENCRYPTION_KEY?: string;
	/** Defaults to 1. Written into each row so a rotation stays readable. */
	APPLE_TOKEN_ENCRYPTION_KEY_VERSION?: string;
	/** Optional decrypt-only predecessor, for a rotation in progress. */
	APPLE_TOKEN_ENCRYPTION_KEY_PREVIOUS?: string;
	APPLE_TOKEN_ENCRYPTION_KEY_PREVIOUS_VERSION?: string;

	// --- Rate limiting (`ratelimits` in wrangler.api.jsonc) ---
	//
	// Optional in the type because a misconfigured deployment can lack them;
	// `middleware/rateLimit.ts` answers 503 rather than skipping the check.

	/** Every `/v1/*` route, keyed by `CF-Connecting-IP`. */
	API_IP_RATE_LIMITER?: RateLimit;
	/** Apple and Google sign-in together, keyed by `CF-Connecting-IP`. */
	AUTH_IP_RATE_LIMITER?: RateLimit;
	/** Sync uploads, keyed by the internal user UUID. */
	SYNC_USER_RATE_LIMITER?: RateLimit;
	/** `logout-all` and `DELETE /v1/me` together, keyed by the user UUID. */
	ACCOUNT_USER_RATE_LIMITER?: RateLimit;
	/**
	 * `"true"`: a sync upload must carry `baseChangeSeq` (null or a number)
	 * on every record; one without it is refused with 409
	 * `revision_required` instead of being written unconditionally. Unset by
	 * default, so clients from before revisions keep working. Turn it on only
	 * once no such client remains (see the README, "Conditional writes").
	 */
	SYNC_REQUIRE_REVISION?: string;

	/**
	 * Operator stop switch: exactly `"true"` makes every `/v1/sync/*` route
	 * answer `503 sync_paused` (see `middleware/syncPaused.ts`). Unset or any
	 * other value leaves sync running.
	 */
	SYNC_PAUSED?: string;

	/**
	 * Who may sync: `"allowlist"` (only `SYNC_ALLOWED_USER_IDS`) or
	 * `"everyone"` (general availability). Unset or any other value refuses
	 * everyone with `503 sync_paused`. See `middleware/syncPaused.ts`.
	 */
	SYNC_ACCESS?: string;

	/**
	 * Comma-separated user UUIDs allowed to sync when `SYNC_ACCESS` is
	 * `"allowlist"`. Missing or malformed refuses everyone. Must be unset when
	 * `SYNC_ACCESS` is `"everyone"`. See `middleware/syncPaused.ts`.
	 */
	SYNC_ALLOWED_USER_IDS?: string;
}

/**
 * What `requireSession` puts on the context for authenticated handlers.
 *
 * Declared here rather than in the middleware because *every* route shares
 * one Hono env — including the sign-in routes, which never read these. One
 * env keeps handlers interchangeable; the alternative is a cast at every
 * mount point, which is exactly where a type error would have been useful.
 */
export interface AuthVariables {
	session: SessionRow;
	user: UserRow;
}

export type AuthedEnv = { Bindings: ApiEnv; Variables: AuthVariables };

/**
 * The slice of `D1Database` the repositories actually use.
 *
 * Depending on the narrow shape rather than the whole binding is what lets
 * the tests run the real migration against an in-memory SQLite and exercise
 * the real SQL, with no Cloudflare runtime involved.
 */
export interface SqlDatabase {
	prepare(query: string): SqlStatement;
	batch<T = unknown>(statements: SqlStatement[]): Promise<D1Result<T>[]>;
}

export interface SqlStatement {
	bind(...values: unknown[]): SqlStatement;
	first<T = unknown>(): Promise<T | null>;
	all<T = unknown>(): Promise<{ results: T[] }>;
	run(): Promise<unknown>;
}

/** Unix epoch seconds, UTC — the only time representation the schema uses. */
export type EpochSeconds = number;

export type AuthProvider = "apple" | "google";
export type UserState = "active" | "deleting";

export interface UserRow {
	id: string;
	state: UserState;
	created_at: EpochSeconds;
	updated_at: EpochSeconds;
	deleted_at: EpochSeconds | null;
}

export interface AuthIdentityRow {
	id: string;
	user_id: string;
	provider: AuthProvider;
	subject: string;
	email: string | null;
	email_verified: 0 | 1;
	created_at: EpochSeconds;
	last_seen_at: EpochSeconds;
}

export interface UserProfileRow {
	user_id: string;
	display_name: string | null;
	locale: string | null;
	created_at: EpochSeconds;
	updated_at: EpochSeconds;
}

export interface ProviderCredentialRow {
	id: string;
	auth_identity_id: string;
	provider: AuthProvider;
	/** Base64 AES-256-GCM ciphertext. Blank once revoked. */
	encrypted_refresh_token: string;
	/** Base64 96-bit IV, fresh per write. Blank once revoked. */
	encryption_iv: string;
	encryption_key_version: number;
	created_at: EpochSeconds;
	updated_at: EpochSeconds;
	revoked_at: EpochSeconds | null;
}

export interface WorkoutSessionRow {
	id: string;
	user_id: string;
	started_at: EpochSeconds;
	ended_at: EpochSeconds | null;
	title: string | null;
	/** 0007: the session as recorded. */
	routine_id: string | null;
	day_date: EpochSeconds | null;
	status: string | null;
	total_seconds: number | null;
	change_seq: number;
	updated_at: EpochSeconds;
	deleted_at: EpochSeconds | null;
}

export interface StepResultRow {
	id: string;
	user_id: string;
	session_id: string;
	exercise_name: string;
	order_index: number;
	reps: number | null;
	weight_kg: number | null;
	duration_seconds: number | null;
	completed_at: EpochSeconds | null;
	/** 0007: set metadata. NULL is "not recorded" / working / none. */
	reps_in_reserve: number | null;
	set_type: string | null;
	drop_parent_result_id: string | null;
	superset_group_id: string | null;
	superset_position: number | null;
	/** 0007: the set's identity as recorded. `done` is 0/1. */
	step_id: string | null;
	set_index: number | null;
	done: number | null;
	memo: string | null;
	planned_sets_at_execution: number | null;
	exercise_id_at_execution: string | null;
	change_seq: number;
	updated_at: EpochSeconds;
	deleted_at: EpochSeconds | null;
}

export interface AccountDeletionRow {
	user_id: string;
	requested_at: EpochSeconds;
	attempts: number;
	last_attempt_at: EpochSeconds | null;
	/** A fixed code from a closed set in code. Never a provider message. */
	last_error_code: string | null;
	next_attempt_at: EpochSeconds;
}

export interface SessionRow {
	id: string;
	user_id: string;
	token_sha256: string;
	created_at: EpochSeconds;
	last_used_at: EpochSeconds;
	expires_at: EpochSeconds;
	revoked_at: EpochSeconds | null;
	device_name: string | null;
}
