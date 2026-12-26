# TestFlight releases

By default, both [Stable](https://testflight.apple.com/join/hfm795kG) and
[Beta](https://testflight.apple.com/join/UrcQqxhc) testers receive releases
from `main`. Only the Beta group receives TestFlight builds that combine
selected open pull requests from this repository or forks for testing before
merge. Both workflows use the same protected signing and upload process.

`Build and Release IPA` automatically evaluates changes after successful tests
on `main` and creates the stable GitHub IPA with its existing sideload identity
when a release is needed.
`Release to TestFlight` is the manual Stable upload workflow. `Beta Release`
builds an unsigned GitHub pre-release IPA and a signed TestFlight Beta build
from the same combined source. TestFlight builds independently with the
configured bundle and team identifiers.

Stable and Beta use GitHub's [`xcode-27` Apple silicon runners](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md)
with Xcode 27.2 for archiving, signing, exporting, and uploading. The tvOS 27.2
SDK meets [Apple's April 2027 upload requirement](https://developer.apple.com/app-store/submitting/).
Both workflows check the archived app and exported IPA for a tvOS device SDK
of 27 or later and a minimum tvOS version of 26.2.

## Automatic GitHub IPA release

After successful Tests on a `main` push, the release workflow compares the
original and tested commits to evaluate every changed path. It skips the IPA
archive and GitHub release when all changes are confined to the following paths.

- `Documentation/`, `docs/`, `App Store Media/`, `README.md`, `CONTRIBUTING.md`,
  `AGENTS.md`, `CLAUDE.md`, `LICENSE`, `index.html`, and `privacy.html` for
  documentation, website content, and store media.
- `Scripts/` for release automation, test tooling, and community tooling outside
  the app build.
- `CloudNowTests/`, `CloudNowUITests/`, and `CloudNow.xctestplan` for test-only
  changes outside the app archive.
- `.github/`, `.gitlab/`, `.agents/`, `.claude/`, `.gitlab-ci.yml`,
  `.gitlab-ci.yaml`, `.gitignore`, `.git-blame-ignore-revs`,
  `.pre-commit-config.yaml`, `.swiftformat`, `.swiftlint.yml`, `skills-lock.json`,
  and `Local.xcconfig.example` for CI and repository metadata.

App source, resources, shared Xcode project files, and other paths trigger a
release even when combined with the paths above. The workflow builds a release
if it cannot determine the exact push range. Tests and Lint run for `main` and
pull requests. Beta and Stable TestFlight releases use their manual workflow
controls below.

## Required GitHub setup

The repository owner must configure these settings before adding credentials:

1. Protect `main`: require pull requests, successful Tests/Lint checks, and code
   owner approval. Dismiss stale approvals, require approval of the latest push,
   and prevent direct pushes, force pushes, and bypasses.
2. In **Settings > Environments**, create `testflight`.
3. Set deployment branches to **Selected branches and tags**, with exactly one
   **branch** rule: `main`. Add no tag rules or wildcards.
4. Set required reviewers to exactly `owenselles` and `aarikmudgal`. Leave
   **Prevent self-review** off so either person can approve their own release.
   Disable **Allow administrators to bypass configured protection rules**.
5. Add the following credentials as **environment secrets inside `testflight`**.
   Do not duplicate them as repository or organization secrets.

| Secret | Value |
|---|---|
| `APPLE_CERTIFICATE_BASE64` | Base64 of the Apple Distribution `.p12`, including its private key |
| `APPLE_CERTIFICATE_PASSWORD` | Password protecting that `.p12` |
| `APPLE_PROVISIONING_PROFILE_BASE64` | Base64 of the tvOS App Store distribution `.mobileprovision` for the configured bundle ID, matching the certificate |
| `ASC_KEY_ID` | Key ID of the Team App Store Connect API key |
| `ASC_ISSUER_ID` | Issuer ID shown with the Team keys in App Store Connect |
| `ASC_PRIVATE_KEY` | Entire `.p8` file contents, including the BEGIN/END lines |

The Beta coordinator explicitly maps these six secret names to the reusable
TestFlight workflow. GitHub resolves their values from the `testflight`
environment after its required approval. The same credentials serve both Beta
and Stable releases. The signing job checks that all six are present before
using them.

6. Under **Settings > Secrets and variables > Actions**, add these two
   **repository secrets**. They contain app identifiers, not credentials:

| Secret | Value |
|---|---|
| `APPLE_TEAM_ID` | Confirmed Apple Developer Team ID |
| `APPLE_BUNDLE_ID` | Exact Bundle ID of the existing App Store Connect app |

Enable **User Management** for the TestFlight App ID, then generate a new tvOS
App Store distribution profile and replace `APPLE_PROVISIONING_PROFILE_BASE64`.
The signing step checks that the profile authorizes
`runs-as-current-user-with-user-independent-keychain` and that the exported app
carries that entitlement. Free-account sideload builds use single-user storage.

These identifiers are needed by the unsigned build and signing jobs. Keep them
only at repository scope; do not duplicate them in the environment. This keeps
their values out of the workflow source without giving the build job access to
the environment containing signing and upload credentials.

No GitHub variables, numeric Apple ID, Apple account password, or
personal GitHub token are required.
The Team key must be active with the App Manager role.

In App Store Connect, create external testing groups named exactly **Stable**
and **Beta**. App Store Connect automatically adds processed uploads to any internal
group with automatic distribution enabled. Disable that setting for your
internal group if you want to assign its builds manually. Testers enrolled in
both external groups can access the builds available to either group.

For binary secrets, these local commands copy base64 to the macOS clipboard:

```bash
base64 -i /path/to/distribution.p12 | pbcopy
base64 -i /path/to/profile.mobileprovision | pbcopy
```

Paste each result into its corresponding environment secret. Paste the `.p8`
as text. Never commit or upload private signing files as workflow artifacts.

## Release inputs

Both release workflows accept build numbers such as `12`, `12.1`, and
`12.1.2`. Use a positive first component from 1 to 9999, optionally followed
by one or two dot-separated components from 0 to 99. Enter each component
without leading zeros. The workflow preserves the supplied build string when
building and finding the uploaded version in App Store Connect. Stable and
Beta use the same App Store Connect app, so choose an unused build number across
both groups. Apple interprets omitted trailing components as zeros, so treat
`12`, `12.0`, and `12.0.0` as equivalent when choosing an unused number.
See [Apple's build string documentation](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleversion).

The **What to Test** field in GitHub's **Run workflow** form accepts a single
line. Enter `\n` to create a line break and `\\` to enter a literal backslash.
Here is an example of a single-line input.

```text
Verify sign-in.\nCheck streaming.\nConfirm settings are preserved.
```

Testers receive these notes as three lines. The Beta workflow also includes the
selected pull request links in its generated notes.

To supply actual multiline text, save your notes in `notes.txt` and pass the
file to [GitHub CLI](https://cli.github.com/manual/gh_workflow_run). Actual line
breaks are preserved, and the same backslash escapes apply to the file.

```bash
gh workflow run pr-beta-release.yml --ref main \
  -f pr_numbers=160 -f version=1.2 -f build_number=12.1 \
  -F what_to_test=@notes.txt

gh workflow run testflight.yml --ref main \
  -f version=1.2 -f build_number=12.1.2 \
  -f include_external_testers=true -f include_beta_testers=true \
  -F what_to_test=@notes.txt
```

The notes are visible to testers and in the workflow run metadata.

For Stable releases, `include_external_testers` controls the Stable group
and `include_beta_testers` controls the Beta group. If an existing script
passes only `include_external_testers=false`, Beta distribution stays enabled.
Pass both flags as `false` to upload without external distribution.

## Stable release

1. After merging this workflow, wait for Tests and Lint on the intended `main`
   commit to pass. Complete applicable [release validation](ReleaseValidation.md).
2. Open **Actions > Release to TestFlight > Run workflow** and select `main`.
3. Check App Store Connect, then enter the intended version and a new, unused
   [build number](#release-inputs). The workflow has no defaults for either.
4. **Include external Stable testers** and **Include external Beta testers**
   are both checked by default. Clear either box to exclude that group or
   clear both to upload without external distribution. You can add the build
   to an external group later in App Store Connect.
5. Enter optional **What to Test** notes for all selected groups and run the
   workflow.
6. Once the unsigned build succeeds, approve its `testflight` environment job.
   Either `owenselles` or `aarikmudgal` can dispatch and self-approve.

## Beta release

Dispatching the workflow and approving protected TestFlight signing are the
two routine manual actions. The workflow prepares and checks the combined
source, uploads the TestFlight build, publishes the GitHub pre-release, and
cleans up the temporary candidate branch.

1. Open **Actions > Beta Release > Run workflow** and select `main`. Either
   `owenselles` or `aarikmudgal` can dispatch the workflow.
2. Enter one pull request number or a comma-separated list in the order you want
   the changes combined, for example `113,114,115`. Every selected PR must be
   open against `main` in this repository, with its source branch in this
   repository or a fork. Tests, Lint, and all reported checks and commit statuses
   must succeed for the exact PR head. If GitHub omits the PR association from a
   fork's workflow run, the workflow matches the source repository, branch, and
   commit. CodeQL is required for PRs from this repository.
   [GitHub's default CodeQL setup](https://docs.github.com/en/code-security/concepts/code-scanning/setup-types)
   excludes pull requests from forks, so the initial PR checks accept a missing
   default CodeQL result only for fork PRs. Any reported pending or failed check,
   including CodeQL, blocks release. All combined beta candidates undergo the
   dedicated CodeQL gate before either type of publication.
   Changes to workflows, local GitHub Actions, trusted release scripts, or Git
   checkout configuration must be reviewed and merged before a beta can include
   them. For a single PR, you can also enter its head branch name to verify the
   source.
3. Enter the TestFlight version and a new [build number](#release-inputs). Add
   optional **What to Test** notes describing what testers should focus on. The
   workflow includes the selected PR links in the generated notes. If any
   selected PR modifies build settings, package dependencies, test infrastructure,
   or executable scripts, review those exact changes and enable **I reviewed
   build, dependency or test-infrastructure changes in the selected PRs**. The
   workflow rejects such changes when this input is clear.
4. The workflow pins the selected `main` commit and each PR's source repository
   name and ID, head branch, and head commit. It fetches each PR from the upstream
   repository's `refs/pull/<number>/head` reference, verifies the pinned commit,
   and automatically performs clean merges in the specified order into a temporary
   candidate branch. The trusted coordinator dispatches a separate Beta worker
   on that branch. It runs Tests, Lint, candidate CodeQL and a single versioned
   unsigned archive build in parallel, alongside the coordinator's baseline
   CodeQL scan. An unavailable or moved PR head, conflicting
   merge, or failed check stops the release. Fix conflicts in the selected PRs
   and allow their checks to pass before starting a new run.
5. After Tests, Lint, the unsigned archive, and the
   [dedicated beta CodeQL gate](#dedicated-beta-codeql-gate) succeed, the trusted
   coordinator verifies the worker's run identity, exact source commit, expected
   successful jobs, artifact IDs, and SHA-256 digests. Review the pinned PR heads
   and sensitive changes in the run summary, then approve the `testflight`
   environment job. A fresh protected runner checks the selected PRs again,
   validates the archive, and signs and uploads the combined build for the
   external Beta group using trusted release scripts.
6. After the protected TestFlight job succeeds, the workflow packages the same
   verified unsigned archive as `CloudNow.ipa` and publishes it as a GitHub
   pre-release with a tag such as `v2026.09.26-7267df9-beta.113.114.115`.
   Every included PR receives a comment linking to the pre-release. Testers can
   [sideload the IPA](../README.md#option-b-pre-built-ipa) or install the signed
   TestFlight build when Apple approves it. If any selected PR changes or closes
   during the run, start a new run with open PRs whose checks pass. The cleanup
   job removes the temporary candidate branch when the run finishes.
7. Testers can [join the Beta group](https://testflight.apple.com/join/UrcQqxhc)
   and install the single combined build after Apple approves it. Review and
   merge the original pull requests through the normal PR process.

### Beta runner availability

Beta uses Intel Macs (`macos-26-intel`) with Xcode 26.6 for lint and both
CodeQL scans. The tvOS simulator tests also use Xcode 26.6 and run on
Apple silicon (`macos-26`) because the
[pinned WebRTC framework](https://github.com/livekit/webrtc-xcframework/blob/883f7f39f0733be564eb033d7fa6ce10960f7b7e/README.md#binaries-included)
ships only an arm64 tvOS simulator binary.

If GitHub confirms it could not assign a runner to one or more worker jobs
and every other validation passed, the coordinator waits one minute and
dispatches one fresh worker. Both workers share the 150-minute wait limit.
The coordinator rechecks the temporary branch, pins the same commit, version
and build number, and requires all checks and artifacts from the new worker.
Both worker links appear in the coordinator log.

Manual cancellations, failed test steps, missing evidence of a runner shortage,
and failures outside the worker stop the release. Signing and upload never
retry automatically. If capacity remains unavailable, start a new **Beta
Release** run when it returns. A failure before upload leaves the build number
unused by that run.

### Dedicated beta CodeQL gate

Every Beta release runs standalone CodeQL CLI scans for Swift, Python, and
GitHub Actions using the `macos-26-intel` runner with Xcode 26.6. The baseline uses
the pinned `main` commit, and the candidate uses the exact combined commit.
Both scans use the same CodeQL version and query sets. Swift analysis runs
its own unoptimized Release-configuration build with an explicit CodeQL memory
budget. The baseline scan runs on `main`. The candidate scan, Tests, Lint, and
versioned unsigned archive build run as independent jobs in the temporary
branch's worker workflow. Publication waits
for all jobs and the comparison gate to succeed.

The Beta coordinator and worker disable GitHub Actions cache access using
`cache-mode: none`. The restriction also applies to their reusable workflows.
GitHub enforces this policy when issuing each job's cache token. The worker's
read-only token and separate branch and run scope isolate candidate execution
from the coordinator's dispatch, publication, and signing permissions. The
worker uses the configured app bundle and team identifiers from repository
secrets for the unsigned build. The coordinator and signing runner validate the
same configured bundle identifier.
The signing runner receives Apple credentials only in the protected release job.

The gate compares the candidate findings against the baseline. A newly
introduced finding with high or critical security severity, or one reported at
error level, blocks GitHub pre-release publication and TestFlight distribution.
An unsuccessful scan, missing or invalid SARIF report, or mismatch in scan
versions or enabled rules also stops the release. Existing baseline findings
remain visible in the comparison. Fix blocking findings before retrying.

The workflow retains SARIF reports as run artifacts with a comparison in the
job summary. The dedicated gate works with the existing GitHub default CodeQL
configuration, main-only signing environment, and credentials. Review the
selected changes before approving external distribution. Automated checks and
archive digests provide security findings and provenance for that review.

See [CodeQL build options for compiled languages](https://docs.github.com/en/code-security/reference/code-scanning/codeql/build-options-for-compiled-languages).

## External TestFlight distribution

When external distribution is enabled, the workflow verifies each selected
group before upload. After processing, it assigns the same build to all
selected groups and submits it once for TestFlight beta review. Once Apple
approves the build, the workflow notifies eligible testers in those groups.

Apple controls processing and review, so this can take several hours. The
workflow waits up to five hours after upload. If review is still pending,
the build remains uploaded, assigned, and submitted with automatic tester
notifications enabled. Check its review status in App Store Connect. If Apple
rejects it, inspect the review details in App Store Connect.

The app-level **Beta App Description** and beta-review contact details must
already be configured in App Store Connect. The workflow sets per-build
**What to Test** notes for the selected release.

Re-runs are deliberately rejected, including re-running only the upload job.
Start a new manual run. If Apple already accepted the previous upload, use a new
build number. Releases are serialized; avoid queuing several versions at once.

## Security and maintenance

The first step checks the triggering username, then the immutable GitHub account
ID. Only `owenselles` and `aarikmudgal` qualify. GitHub still lets other repository
writers press Run; their runs fail before checkout. The workflow must be dispatched
from this repository's `main` branch, including when a selected PR comes from a
fork.
Environment branch restrictions and required reviewers protect secrets even if a
writer changes the YAML on another branch. These settings are essential; YAML
alone cannot enforce them. Administrators can still reconfigure protections.

Compilation of the selected Stable or combined Beta commit, including fork
source, runs on a separate hosted runner with only the two app identifiers.
The Beta coordinator dispatches the worker with its own narrowly scoped Actions
permission, and the worker verifies the bot identity and exact temporary branch
commit. The coordinator accepts the expected artifacts from that worker run by
their IDs and digests before transferring them to the main release run.
Signing downloads the verified archive by ID, checks its SHA-256 and validates
its contents and app identity before loading credentials. Only pinned release
scripts and Apple's export tools run beside signing credentials. The App Store
Connect key is available only to the group verification, upload, and
distribution steps. Each step handles it in a private temporary directory and
removes any key files on exit. Signing files and the temporary keychain are
removed before the workflow waits for Apple's review; hosted runners are
discarded afterward.

Secrets keep configured values out of the workflow source and enable log
masking; they do not make app identifiers confidential. The existing Xcode
project already contains a Team ID. Built archives and apps contain identifiers
and versions, and repository readers can download workflow artifacts. Workflow
inputs and the triggering account also remain visible in GitHub run metadata.
Repository writers can use repository secrets from other workflows; only the
two non-credential identifiers belong there. The public GitHub usernames,
account IDs, repository identity, and reviewed tool pins remain in source so
authorization and dependency changes require code review.

Actions use full commit pins. Uploads use `altool` from the selected Xcode version;
its required options are checked before signing or upload credentials are loaded.
`altool` signs a Team-key JWT using `ASC_ISSUER_ID` as its issuer (`iss`).
No Individual-key user subject (`sub: user`) is sent.

The first credentialed run must confirm archive export and Apple's acceptance
with the supplied certificate, profile, and API key. Local checks cannot prove
those without the credentials. Export/signature failures stop before upload.

References: [GitHub environment protections](https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments),
[Apple API tokens](https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests),
[Apple build uploads](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/).
