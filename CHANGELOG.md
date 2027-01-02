# Changelog

## [0.3.24] - 2027-01-02

### Added
- Restore the GitHub-owned technical workflow inspection, exact evaluation history and dormant CLI through optional native workflow and schedule interfaces.
- Preserve the existing Host command until explicit owner cutover; keep collection and retained-source recovery independent of workflow installation.
- Reconcile only an original positively unsubmitted collector through optional Scheduler 0.4.12 support; retain accepted and uncertain publication evidence without replacement work.

### Fixed
- Use declared native Settings and canonical SDK defaults without presence fallbacks, preserve explicit overrides, and expose programming faults.
- Bound OAuth polling and PR-file pagination while retaining the callback server lifecycle and published SDK response shapes.
- Select native lite transport explicitly in source tests so CI and local integration use the same connector.

## [0.3.23] - 2027-01-01

### Fixed
- Remove the unshipped GitHub workflow and CLI path that coupled this extension to Scheduler, Host workflow and Eval internals.
- Keep bounded collector recovery at GitHub's feed and generic Task receipt boundary; unresolved retained roots remain visibly held without a replacement send.

## [0.3.22] - 2026-12-31

### Added
- Add GitHub-owned technical collection, checkpoint and recovery classification while leaving schedule, relationship and destination ownership to their existing owners.

### Changed
- Require Data 1.11.26 for native shared model-binding validation. Preserve existing collector checkpoints, receipts and migrations.

## [0.3.21] - 2026-12-31

### Fixed
- Load the technical feed model in GitHub's native extension namespace while preserving its table, checkpoints and pending task receipts.

## [0.3.20] - 2026-12-31

### Changed
- Keep collector source-task checks and feed-generation claims in native conditional model statements without application transactions or row locks. Preserve original task receipts and report unsupported conditional insertion before writing.
- Move runner implementation helpers out of native operation discovery, retain supported positional inputs, and accept additional keyword context without changing required fields.
- Express existing interactive authentication and App setup as local daemon operations using native metadata and preserve ordinary GitHub fleet runners.
- Use native logging and Legion JSON across the existing SDK while preserving public response envelopes and legacy wire-key formats.
- Use the public Crypt KV API with the existing literal owner keys and documented scalar `value` records; retain OAuth record hashes without migrating stored data.
- Replace handwritten Host/Data test substitutes with native SDK interfaces and disposable owner-migrated databases; deny network access except the existing literal local callback example.

### Fixed
- Report and propagate an undefined configured webhook poller source instead of silently returning; the separate source-contract gap remains tracked in #12.


## [0.3.19] - 2026-12-31

### Added
- Read uncached, bounded PR evidence through the local client, binding complete check/status, latest review and thread-resolution facts to the expected immutable head without deciding approval.

## [0.3.18] - 2026-12-31

### Fixed
- Require `legion-transport >= 1.4.17` so Factory issue intake can resolve its explicit exchange through the native Task message.

## [0.3.17] - 2026-12-31

### Fixed
- Forward repository-response callback metadata as keywords, preserving the existing credential and scope decisions.
- Keep the technical collector on native symbol-keyed Legion JSON while preserving ordinary client response shapes.
- Report rejected or unconfirmed issue-task publications without claiming successful absorption, and retain native exception reporting.

## [0.3.16] - 2026-12-27

### Added
- Carry bounded, complete repository-relative change paths in screened merged-change events, bound to the observed revision. Incomplete or unsafe file lists cannot become operation evidence.

## [0.3.15] - 2026-12-27

### Fixed
- Derive exchange from `target_route` instead of hardcoding `lex.factory` in `publish_next`; the default Assessor route no longer sends to the Factory exchange.

## [0.3.14] - 2026-12-26

### Added
- Route absorbed GitHub issues to the Factory task chain when `fleet.work_item.engine` is `factory`; the default Assessor route remains unchanged.

### Fixed
- Publish Factory issue tasks to `lex.factory`, the exchange bound to the Factory queue.

## [Unreleased]

## [0.3.13] - 2026-12-24

### Fixed
- Recheck a scheduled collector's task, tenant, stored occurrence and execution scope after the source read. A cancelled or replaced task can no longer advance the feed or reserve a revision with its late response.
- Preserve a running poll when a delayed copy loses its claim or finds a newer checkpoint. A superseded queued poll can still skip without reading GitHub.
- Keep the winning receipt readable when two first polls race to create the same feed in a PostgreSQL transaction.

## [0.3.12] - 2026-12-24

### Added
- Report technical origin separately from CI results. Check the existing commit window, generated-work declarations and linked issues. Keep an incomplete origin visible as unverified.
- Recheck one legacy parent through the local client. Bind the short-lived local result to the tenant, task, exact event and active policy without changing saved receipts.

### Fixed
- Match explicit repository and issue exclusions regardless of case. Distinguish a reference to another issue or an ordinary deployment term from direct work on the learning system.
- Reject a partial origin stamp instead of treating it as an older collector receipt.

## [0.3.11] - 2026-12-24

### Fixed
- Ignore older deliveries from the same schedule once a later collection has persisted its receipt or an idle scan has saved its cursor. A retry of the pending task returns its own event. Failed collection leaves the previous cursor available.
- Confirm the running state before network access for schedules that allow one stale delivery. Only the execution scope stored on the source task can authorize this transition.

## [0.3.10] - 2026-12-24

### Added
- Added an opt-in, read-only GitHub task for public open issues and merged pull requests. It excludes generated and self-improvement work, checks changed paths and records required CI evidence for the pull request head.
- Added bounded pagination and one durable checkpoint per tenant and repository. The source waits for a matching persisted task result before advancing. Empty polls skip downstream work.
- Preserve earlier required check failures and recoveries separately from the final head, with explicit history limits and evidence gaps. Inspect same-repository closing events and reopenings before reporting links.
- Give new revisions a configurable share of polls while historical pages continue from their existing checkpoints.
- Added a dedicated collector profile. Collection requires a host that persists declared task outputs, `legion-data >= 1.11.7` and `legion-settings >= 1.4.5`.

## [0.3.9] - 2026-04-17
### Fixed
- Fix `IssuesActor` pattern call to use the single-argument form `pattern 'github.issues.*'` — the two-argument form `pattern :routing_key, value` is only valid on `Absorbers::Base` subclasses; on `Actors::Subscription` subclasses the method accepts a single routing key string

## [0.3.8] - 2026-04-15

### Fixed
- `Runners::App#setup` and `#complete_setup` were not being picked up by `build_routes` because `instance_methods(false)` only returns methods defined directly on a module, not included ones; explicitly defined both methods on `Runners::App` to surface them to the route builder

## [0.3.7] - 2026-04-15

### Fixed
- `CLI::AppRunner#setup` and `#complete_setup` were posting to `/api/extensions/github/cli/app/*` which is not a valid daemon route; corrected to `/api/extensions/github/runners/app/*`
- `Runners::App` was missing entirely — added `runners/app.rb` as a proper runner module including `CLI::App` so the daemon auto-registers the routes via `build_routes`
- Added `require 'legion/extensions/github/runners/app'` to main `github.rb` load chain
- `AppRunner` now prompts interactively for `name`, `url`, and `webhook_url` when not provided; bumped `read_timeout` to 300s to survive the OAuth callback wait

## [0.3.6] - 2026-04-14

### Added
- `Absorbers::Issues`: normalizes GitHub issue webhook events to fleet work items; filters bot-generated events, already-claimed issues (fleet labels), and ignored actions; stores raw payload in Redis; publishes to assessor queue
- `Absorbers::IssuesActor`: subscription actor with `pattern 'github.issues.*'` that delegates to `Absorbers::Issues`
- `Absorbers::WebhookSetup`: mixin for idempotent webhook registration and fleet label creation (`fleet:received`, `fleet:implementing`, `fleet:pr-open`, `fleet:escalated`) on target repos
- `Absorbers::Helpers`: shared utilities — `bot_generated?`, `has_fleet_label?`, `ignored?`, `work_item_fingerprint`, `generate_work_item_id`, `transport_connected?`

## [0.3.5] - 2026-04-13

### Added
- `mark_pr_ready`: GraphQL `markPullRequestAsReady` mutation to remove draft status from a PR (REST API has no endpoint for this); includes private `graphql_connection` helper
- `get_tree`: fetch recursive repo file tree via Git Trees API (`GET /repos/{owner}/{repo}/git/trees/{sha}`)
- `get_file_content`: fetch a single file's content via Contents API with optional `ref` param
- `list_all_pull_request_files`: paginated variant that collects all pages (100/page) until exhausted; original `list_pull_request_files` preserved for backward compat
- `list_pull_request_review_comments`: fetch inline code review comments (`GET /pulls/{n}/comments`), distinct from issue comments
- `list_pull_request_commits`: simplified variant (per_page: 100, no cache) for fleet validator stale-diff guard

## [0.3.4] - 2026-04-06

### Added
- `resolve_broker_app` to `CREDENTIAL_RESOLVERS` for Broker integration (Phase 8 Wave 3)
- Stable `installation_id` fingerprint for consistent credential caching across GitHub App installations

## [0.3.3] - 2026-03-31

### Fixed
- CLI runner output: `status` and `login` commands now print JSON results to stdout
- CLI runner errors print to stderr via `warn`

## [0.3.2] - 2026-03-31

### Added
- CLI command registration: `legionio lex exec github auth status|login` and `legionio lex exec github app setup|complete_setup`
- `CLI::AuthRunner` and `CLI::AppRunner` wrapper classes for `lex exec` dispatch
- Self-registering CLI manifest at `~/.legionio/cache/cli/lex-github.json` (written on first require)
- Require redirect `lib/lex/github.rb` for `lex exec` compatibility

## [0.3.1] - 2026-03-30

### Changed
- Unpin jwt dependency from `~> 2.7` to `>= 2.7` to resolve conflict with jwt 3.x

## [0.3.0] - 2026-03-30

### Added
- GitHub App authentication (JWT generation, installation tokens via `App::Runners::Auth`)
- OAuth delegated user authentication (Authorization Code + PKCE, device code flow via `OAuth::Runners::Auth`)
- GitHub App manifest flow for streamlined app registration (`App::Runners::Manifest`)
- Webhook signature verification and event parsing (`App::Runners::Webhooks`)
- 8-source credential resolution chain: Vault delegated → Settings delegated → Vault App → Settings App → Vault PAT → Settings PAT → GH CLI → ENV (`Helpers::Client`)
- Rate limit fallback across credential sources with scope-aware skipping (`Helpers::ScopeRegistry`)
- Token lifecycle management with expiry tracking and rate limit recording (`Helpers::TokenCache`)
- Two-tier API response caching (global Redis + local in-memory) with configurable per-resource TTLs (`Helpers::Cache`)
- `jwt` (~> 2.7) and `base64` (>= 0.1) runtime dependencies

## [0.2.5] - 2026-03-30

### Changed
- update to rubocop-legion 0.1.7, resolve all offenses

## [0.2.4] - 2026-03-28

### Added
- `Runners::Branches` — `create_branch` using the Git Data API (GET ref + POST refs)
- `Runners::Contents` — `commit_files` for multi-file commits via the Git Data API (ref, commit, tree, new commit, ref update)
- Specs for both new runners (57 total, up from 47)

## [0.2.3] - 2026-03-22

### Changed
- Add runtime dependencies for all 7 legion sub-gems (legion-cache, legion-crypt, legion-data, legion-json, legion-logging, legion-settings, legion-transport)
- Update spec_helper to require real sub-gem helpers and stub Helpers::Lex with all 7 includes

## [0.2.1] - 2026-03-18

### Changed
- deleted gemfile.lock

## [0.2.0] - 2026-03-15

### Added
- `Runners::Labels` — full label management: `list_labels`, `get_label`, `create_label`, `update_label`, `delete_label`, `add_labels_to_issue`, `remove_label_from_issue`
- `Runners::Comments` — issue comment threads: `list_comments`, `get_comment`, `create_comment`, `update_comment`, `delete_comment`
- `Runners::PullRequests#list_pull_request_reviews` — GET reviews for a pull request
- `Runners::Commits` included in `Client` class (was already implemented but not wired up)
- Specs for all new methods

## [0.1.0] - 2026-03-13

### Added
- Initial release
