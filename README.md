# lex-github

GitHub integration for [LegionIO](https://github.com/LegionIO/LegionIO). Provides runners for interacting with the GitHub REST API including repositories, issues, pull requests, labels, comments, commits, users, organizations, gists, search, Actions workflows, checks, releases, deployments, webhooks, and full GitHub App + OAuth authentication.

## Installation

```bash
gem install lex-github
```

## Authentication

### Personal Access Token (PAT)

```ruby
client = Legion::Extensions::Github::Client.new(token: 'ghp_your_token')
```

### GitHub App (JWT + Installation Token)

```ruby
# Set in Legion::Settings
# github.app.app_id: '12345'
# github.app.private_key_path: '/path/to/private-key.pem'
# github.app.installation_id: '67890'

client = Legion::Extensions::Github::Client.new
# Credentials resolved automatically from settings
```

Or via Vault:
```
vault write secret/github/app/app_id value='12345'
vault write secret/github/app/private_key value='-----BEGIN RSA PRIVATE KEY-----...'
vault write secret/github/app/installation_id value='67890'
```

### OAuth Delegated (browser-based login)

```bash
# CLI login
legion lex exec github auth login
```

```ruby
# Programmatic (using the CLI::Auth mixin)
auth = Object.new.extend(Legion::Extensions::Github::CLI::Auth)
result = auth.login(client_id: 'Iv1.abc', client_secret: 'secret')
# Opens browser → PKCE flow; token can be stored in Vault if Vault integration is configured
```

### Credential Resolution Chain

lex-github resolves credentials automatically in priority order:

1. Vault OAuth delegated token
2. Settings OAuth access token
3. Vault GitHub App installation token (auto-generates on miss)
4. Settings GitHub App installation token
5. Vault PAT
6. Settings PAT (`github.token`)
7. `gh` CLI token (`gh auth token`)
8. `GITHUB_TOKEN` environment variable

Rate-limited credentials are skipped automatically. Scope-denied credentials (`403`) are skipped for the specific owner/repo and retried with the next source.

## Standalone Usage

```ruby
require 'legion/extensions/github'

client = Legion::Extensions::Github::Client.new(token: 'ghp_your_token')

# Repositories
client.list_repos(username: 'octocat')
client.get_repo(owner: 'octocat', repo: 'Hello-World')
client.create_repo(name: 'my-new-repo', private: true)

# Issues
client.list_issues(owner: 'octocat', repo: 'Hello-World')
client.create_issue(owner: 'octocat', repo: 'Hello-World', title: 'Bug report')

# Pull Requests
client.list_pull_requests(owner: 'octocat', repo: 'Hello-World')
client.create_pull_request(owner: 'octocat', repo: 'Hello-World', title: 'Fix', head: 'fix-branch', base: 'main')
client.merge_pull_request(owner: 'octocat', repo: 'Hello-World', pull_number: 42)

# GitHub Actions
client.list_workflows(owner: 'octocat', repo: 'Hello-World')
client.trigger_workflow(owner: 'octocat', repo: 'Hello-World', workflow_id: 'ci.yml', ref: 'main')
client.get_workflow_run(owner: 'octocat', repo: 'Hello-World', run_id: 12345)

# Check Runs (CI status)
client.create_check_run(owner: 'octocat', repo: 'Hello-World', name: 'CI', head_sha: 'abc123')
client.update_check_run(owner: 'octocat', repo: 'Hello-World', check_run_id: 1,
                        status: 'completed', conclusion: 'success')

# Releases
client.list_releases(owner: 'octocat', repo: 'Hello-World')
client.create_release(owner: 'octocat', repo: 'Hello-World', tag_name: 'v1.0.0')

# Deployments
client.create_deployment(owner: 'octocat', repo: 'Hello-World', ref: 'main', environment: 'production')
client.create_deployment_status(owner: 'octocat', repo: 'Hello-World', deployment_id: 1, state: 'success')

# Webhooks
client.list_webhooks(owner: 'octocat', repo: 'Hello-World')
client.create_webhook(owner: 'octocat', repo: 'Hello-World',
                      config: { url: 'https://example.com/webhook', content_type: 'json' })

# GitHub App
jwt_token = client.generate_jwt(app_id: '12345', private_key: File.read('private-key.pem'))
client.create_installation_token(jwt: jwt_token, installation_id: '67890')
client.list_installations(jwt: jwt_token)

# Webhook verification
client.verify_signature(payload: request.body.read, signature: request.env['HTTP_X_HUB_SIGNATURE_256'],
                        secret: 'webhook_secret')
```

Factory issue intake requires `legion-transport >= 1.4.17` for native explicit-exchange routing.

SDK cache and scope TTL defaults are registered through native Settings at the
existing root `github` keys. Explicit configuration, including disabled
credential fallback, takes precedence. Runtime integration failures retain
structured diagnostics; programming faults propagate. PR-file pagination
honors GitHub's documented [3000-file endpoint maximum](https://docs.github.com/en/rest/pulls/pulls#list-pull-requests-files),
and [device polling](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/authorizing-oauth-apps#device-flow) retains its original deadline even when GitHub requests a slower interval.

### Read current PR evidence locally

`client.pull_request_evidence(owner:, repo:, pull_number:, expected_head_sha:)` reads the exact PR and full commit SHA through the configured native connection, including the Enterprise endpoint. It starts no job and makes no mutation. Existing cached PR reads keep their contract.

A successful read returns `success: true, complete: true`, the observed head/target, native PR state/draft/review decision, typed check/status contexts with native requiredness, latest non-pending review states, and every review thread's resolved/outdated flags. It returns no actor identities, comment bodies, titles or diffs, and supplies no approval verdict. A missing rollup or native review decision remains `nil`. Completeness describes only the selected fetched facts: reported contexts do not inventory required checks that never reported. User-requested check contracts, measured quality and permission to merge remain separate.

Each connection uses pages of 100 with at most 100 page requests, plus initial/closing identity reads. Each request retains configured timeouts or uses bounded connection/read limits of 10/30 seconds. Missing, truncated, detectably changing or inaccessible evidence returns `success: false, complete: false, reason:`; native transport exceptions propagate. The final read rechecks head and target. This is observed evidence over a read interval, not an atomic remote lock or permission to ship.

## SDK and local operations

The published SDK response envelopes and raw provider key formats remain
compatible. Native Legion JSON handles serialization; collector and bounded
PR evidence data remain symbol keyed. Global `github` credential/configuration
inputs retain their existing location. Interactive authentication and App setup
remain local daemon operations.

Vault writes use the public Crypt KV API with the documented literal `github/...`
keys. App scalar records retain their `value` field; OAuth records retain their
existing hash fields and reads return the stored record. This release performs
no secret migration or path fallback.

The inherited App webhook poller has no established source identity or delivery
contract. A repository name alone cannot identify a webhook's deliveries. A
configured unsupported source reports an error; it does not choose a hook or
substitute repository activity events. See [issue #12](https://github.com/LegionIO/lex-github/issues/12).

## Functions

### Read-only technical events

`Github::Runners::TechnicalEvents#collect` is an opt-in source for a scheduled
LegionIO workflow. Each job reads one configured public LegionIO repository
through the existing GitHub client with native `Legion::JSON` serialization and
symbol-keyed collection data. Ordinary client responses keep their existing key
format. It returns at most one open issue revision
or merged pull request. It never starts a second workflow, creates a webhook,
posts a comment, runs code from GitHub or invokes a model.

For a dedicated collector, add the following to the host settings before boot.
This profile keeps the GitHub App and OAuth management components out of
discovery. The root GitHub extension then registers only the collection job
and exposes no MCP tools.

```json
{
  "extensions": {
    "github": {
      "app": { "enabled": false },
      "o_auth": { "enabled": false },
      "technical_events": {
        "enabled": true,
        "only": true,
        "repositories": [
          "LegionIO/LegionIO",
          "LegionIO/legion-data",
          "LegionIO/legion-transport",
          "LegionIO/legion-settings",
          "LegionIO/legion-llm"
        ]
      }
    }
  }
}
```

Both `enabled` and `only` default to false. Existing installations keep their
usual runners. Leave `only` false when adding the collector to a host that
already uses the other GitHub runners. The five repositories above are the
default list. An explicit list replaces it. Additional public LegionIO
repositories require exact names. Patterns and self-improvement repositories
are rejected.

Use a credential from the normal client chain with read access to GitHub
GraphQL for issues, pull requests, changed paths and checks. Supply no token or
API URL in job arguments. After boot with Data connected, schedule
`github/technical_events/collect` with one argument per schedule, for example
`{"repository":"LegionIO/legion-data"}`. The installer can read the defaults
with `require 'legion/extensions/github/settings'` and validate its repository
list with `Legion::Extensions::Github.technical_repositories(policy: policy)`.
The extension creates no schedules itself.

| Setting under `technical_events` | Default | Effect |
|---|---|---|
| `interval_seconds` | 120 | Recommended interval for the scheduler installer |
| `overlap_policy` | `allow_one_stale` | Let the installer allow one newer poll after a confirmed delivery remains untouched beyond the scheduler's grace period. Use `forbid` to wait for each prior poll |
| `page_size` | 8 | Number of candidates per stream per poll, from 1 to 100 |
| `file_pages` | 4 | Maximum pages of 100 paths per PR. Incomplete path lists are excluded |
| `timeout_seconds` | 10 | Connection and response timeout for each request |
| `check_delay_seconds` | 600 | Time after merge to let required checks settle |
| `history_commits` | 12 | Number of most recent PR commits to examine, from 1 to 100 |
| `history_episodes` | 8 | Maximum historical failure sequences to return, from 1 to 100 |
| `refresh_every` | 4 | During a backlog, reserve every fourth poll for newer revisions. Minimum 2 |
| `excluded_authors` | `[]` | Additional GitHub logins to omit |
| `excluded_changes` | `[]` | Additional `owner/repo#number` references to omit, including unmarked local trials. Repository matching ignores case |
| `origin_ttl_seconds` | 3600 | Lifetime in seconds of a local recheck for one legacy parent |

The collector excludes bot accounts, generated branches, explicit generator
declarations and direct GAIA or agentic work in titles, descriptions, labels,
changed paths or the bounded commit window. It checks cross-issue references
through the actual closing links. A client name or an ordinary deployment term
alone does not identify a generated change.
Only a public title, author login and association, canonical link, identity,
revision and technical evidence enter the result. Issue text, diffs, comments,
commit messages, check logs and credentials stay out of it. Treat the title as an external label.

An event carries `origin_status` and a policy digest. `screened` means the
collector found no exclusion in the inspected evidence. This cannot establish
human authorship or identify an unmarked change hidden in ordinary files.
Use explicit exclusions for known mixed work. Missing or truncated commit
coverage, incomplete links or an assistant co-author declaration leave origin
`unverified`. A passing head alone cannot clear this condition.

### Review one older technical event

On a host with the collector enabled, Data connected and the local cache
available, an operator can check a saved event that predates origin fields.
Use the completed **collector parent** in the configured tenant.

```ruby
client = Legion::Extensions::Github::Client.new
result = client.recheck_technical_origin(parent_id: parent_id)
result.slice(:success, :origin_status, :origin_reason)
```

The local client uses the stored repository and number. It queries one
public issue or PR, reuses the bounded file and check readers and checks
the original revision. An edited issue, changed head, altered check evidence
or new exclusion cannot qualify. The client caches only digests, a timestamp
and the decision. Repeating a current check uses that receipt. The eligibility
period is one TTL. A second TTL allows an expired receipt to be distinguished
from a cache miss. No scheduler cursor, task, signal or grade changes.

Ordinary readers use the stored status or a matching local receipt without
contacting GitHub. A missing, expired, changed or unavailable receipt leaves
the legacy event unverified. A recheck cannot promote an explicitly
unverified event. Use Eval 0.3.20 and Synapse 0.4.48 or later for origin-aware
review. The collector has no runtime dependency on either.

### Technical receipts

The completed task persists `{success: true, repository:, events: [event]}`.
The event ID combines the repository, kind, number and either the issue
update time or the merge commit SHA. `closes` comes from GitHub's same-repository
closing references. `checks` counts required pull-request workflow runs at the
original head SHA. Scheduled runs and unrelated pushes cannot grade a merge.
Missing, ambiguous, incomplete and skipped-only checks leave the result ungraded.

`check_history` describes earlier required checks separately from the final
grade. A recovery requires a later successful check on a different commit in
the same workflow with the same name. A gap interrupts the sequence. Each PR
still produces one event. The history reports the total and examined commit
counts, whether the configured window truncated the evidence and whether
observations were missing or ambiguous.

`issue_links` records the observed state and reopening history of linked
issues, including GitHub's latest closing event when available. A reference
alone does not prove a fix. The collector checks linked issues for excluded
work before returning a PR. It fetches no details for foreign links. Open
issues include creation and reopening times without a check grade.

The native extension model is
`Legion::Extensions::Github::Data::Model::GithubTechnicalFeed`. Its migration creates
`github_technical_feeds` with one checkpoint per tenant and repository.
A subsequent job advances past a claimed revision only
after the previous source task saved the matching receipt. Failure leaves the
revision eligible for a later poll. New work can arrive while an older scan is
still running. The periodic refresh reads a newer time range and preserves the
existing cursor, so an old backlog can continue in later jobs. If the selected
range has no eligible item the task
returns `task.skipped`, so no downstream relationship starts.

From 0.3.11 a delayed poll from the same schedule cannot consume another
revision after a later scheduled poll has advanced the checkpoint. The
collector reads the occurrence from the persisted task envelope. Runner
arguments cannot override it. A retry of the same unfinished task receives
its original event. A different poll waits for that task to finish, and a
failure keeps the previous cursor available.

For an interval schedule with `overlap_policy` set to `allow_one_stale`, the
collector uses the host task helper to mark the original task running before
calling GitHub. This distinguishes a slow read from an untouched delivery.
The stored task owns the attempt and tenant. Older and ordinary schedules
keep their existing lifecycle.

Before saving a scheduled poll, the collector uses a native conditional
model statement matching the original task snapshot and feed generation.
Changes visible to that statement, including cancellation, tenant, occurrence
or execution scope changes during the GitHub read, refuse the receipt. First
insertion requires native conditional-insert support with an actual returned
result; an unsupported adapter is reported before writing. No application
transaction, row lock or lease surrounds the read or claim.

A task change after the statement snapshot remains the host outcome writer's
responsibility. Overlapping reads can still occur; a losing delivery reads the
winning receipt, and only the exact completed original source task can
acknowledge it. The checkpoint never authorizes a new send or a replacement
occurrence.

If a late copy cannot claim a poll and the original is still running, the
collector reports `task.running` with no events. An untouched superseded poll
reports `task.skipped` with `skip_if_queued`. A compatible host checks that
condition again at the database write, so a worker that has since started
retains its task. Older hosts can ignore the condition. Upgrade workers
before relying on this protection. Neither the checkpoint nor a delayed
response authorizes republishing a stored task.

### Technical workflow owner

`Legion::Extensions::Github::Workflow::GithubEval` inspects the configured
GitHub-to-Eval relationship, its schedules and exact saved evaluation receipts.
Load `legion/extensions/github/workflow/github_eval` and call
`new(mode: :status).call`, `new(mode: :history, limit: 20).call` or
`new(mode: :enable, dry_run: true).call`. The call accepts `expected_revision`,
`chain_id` and exact `relationship_ids`. Status, history and previews do not
write or fetch GitHub data. Quiet polls cannot replace prior matching evaluations.
Synapse observation is optional and cannot change ordinary history.

The owner composes only the optional native Host Manifest/Loader and public
Scheduler reconciliation operation. It performs no direct graph or schedule
writes. An incompatible installation reports a named conflict. The ordinary
GitHub SDK and collector do not load those workflow dependencies. Scheduler
remains generic and never imports GitHub's feed model or collection policy.

The packaged CLI preserves status/history/limit/enable/disable/dry-run,
JSON/color/config-directory options and failure exits. Its library registration
for `workflow github-eval` stays dormant while the Host owns that command.
The compatibility require keeps the existing Host class until that definition
is retired. Registration and package loading start no workflow or recovery.
Actual enable remains held before writes until the coordinated root-submission
and consumer cutover. Native withdrawal of a converted graph preserves IDs,
schedule definitions and pending history; an unconverted legacy edge stays held.
No package version or successful preview establishes deployment or activation.

### Collector recovery receiver

The existing TechnicalEvents subscription also declares `recover_collectors`.
GitHub reads its `GithubTechnicalFeed` rows and the retained generic source
Task receipt. A completed source with its exact saved result is acknowledged.
When Scheduler 0.4.12 or later is selected, recovery passes only the original
Task ID and exact saved payload to its public `Client#resume_occurrence`.
GitHub requires the current configured native tenant to match the Task and
recorded source, distinguishing an explicit nil tenant from a missing key.
Scheduler verifies its original occurrence, key and unchanged source before a
positively unsubmitted original can be published once. Confirmed publication
returns its retained receipt. Legacy, changed, terminal or uncertain work is
held without sending; missing native support reports
`retained_root_resume_unavailable`. The runner never clears the feed, marks an
old task complete, publishes a replacement or creates another task.
`recovered` counts actual original dispatches, not evaluations or new work.

Defaults are `collector_recovery: { enabled: true, grace_seconds: 600,
max_age_seconds: 604800, batch_size: 5 }` under `extensions.github`. All windows
and limits must be positive integers, with maximum age greater than grace.
The configured batch size caps an explicitly supplied limit. A generic scheduler
may invoke this registered GitHub runner through a fresh occurrence, but schedule
identity and dispatch remain at their owners. The GitHub collector-to-Eval path is
a Tasker-owned relationship; this gem neither installs nor invokes that link.

### Repositories
- `list_repos`, `get_repo`, `create_repo`, `update_repo`, `delete_repo`, `list_branches`, `list_tags`

### Issues
- `list_issues`, `get_issue`, `create_issue`, `update_issue`, `list_issue_comments`, `create_issue_comment`

### Pull Requests
- `list_pull_requests`, `get_pull_request`, `create_pull_request`, `update_pull_request`, `merge_pull_request`
- `list_pull_request_commits`, `list_pull_request_files`, `list_pull_request_reviews`, `create_review`

### Labels
- `list_labels`, `get_label`, `create_label`, `update_label`, `delete_label`
- `add_labels_to_issue`, `remove_label_from_issue`

### Comments
- `list_comments`, `get_comment`, `create_comment`, `update_comment`, `delete_comment`

### Users
- `get_authenticated_user`, `get_user`, `list_followers`, `list_following`

### Organizations
- `list_user_orgs`, `get_org`, `list_org_repos`, `list_org_members`

### Gists
- `list_gists`, `get_gist`, `create_gist`, `update_gist`, `delete_gist`

### Search
- `search_repositories`, `search_issues`, `search_users`, `search_code`

### Commits
- `list_commits`, `get_commit`, `compare_commits`

### Branches
- `create_branch`

### Contents
- `commit_files`

### GitHub Actions
- `list_workflows`, `get_workflow`, `list_workflow_runs`, `get_workflow_run`, `trigger_workflow`
- `cancel_workflow_run`, `rerun_workflow`, `rerun_failed_jobs`
- `list_workflow_run_jobs`, `download_workflow_run_logs`, `list_workflow_run_artifacts`

### Checks
- `create_check_run`, `update_check_run`, `get_check_run`
- `list_check_runs_for_ref`, `list_check_suites_for_ref`, `get_check_suite`
- `rerequest_check_suite`, `list_check_run_annotations`

### Releases
- `list_releases`, `get_release`, `get_latest_release`, `get_release_by_tag`
- `create_release`, `update_release`, `delete_release`
- `list_release_assets`, `delete_release_asset`

### Deployments
- `list_deployments`, `get_deployment`, `create_deployment`, `delete_deployment`
- `list_deployment_statuses`, `create_deployment_status`, `get_deployment_status`

### Repository Webhooks
- `list_webhooks`, `get_webhook`, `create_webhook`, `update_webhook`, `delete_webhook`
- `ping_webhook`, `test_webhook`, `list_webhook_deliveries`

### GitHub App Auth
- `generate_jwt`, `create_installation_token`, `list_installations`, `get_installation`
- `generate_manifest`, `exchange_manifest_code`, `manifest_url`
- `verify_signature`, `parse_event`, `receive_event`

### OAuth
- `generate_pkce`, `authorize_url`, `exchange_code`, `refresh_token`
- `request_device_code`, `poll_device_code`, `revoke_token`

## Error Handling

```ruby
begin
  client.get_repo(owner: 'org', repo: 'private-repo')
rescue Legion::Extensions::Github::RateLimitError => e
  puts "Rate limited, resets at: #{e.reset_at}"
rescue Legion::Extensions::Github::ScopeDeniedError => e
  puts "No credential authorized for #{e.owner}/#{e.repo}"
rescue Legion::Extensions::Github::AuthorizationError => e
  puts "All credentials exhausted: #{e.attempted_sources}"
end
```

## Requirements

- Ruby >= 3.4
- [LegionIO](https://github.com/LegionIO/LegionIO) framework (optional for standalone client usage)
- `faraday` >= 2.0
- `jwt` ~> 2.7 (for GitHub App authentication)
- `base64` >= 0.1 (for OAuth PKCE)

## License

MIT
