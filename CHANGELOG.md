# Changelog

## Unreleased

- Checkpoint large usage imports in batches. After interruption, Token Bar can resume at a validated record boundary. Disk and memory checks can pause a scan before the next batch.

- Enable ledger retention by default. Set `ledgerRetention.apply` to false before upgrading to opt out. Older builds cannot open packed stores. It packs saved requests older than 35 days without changing totals, history, charts or exports, removes a cost-recovery rollback copy once that recovery is verified, and keeps at most two others. `--ledger-retention-report` lists what a pass would do.
- Release each log record, saved row and Grok or OpenCode batch as soon as it is read. A first import or ledger load no longer holds every parsed record in memory until the whole scan ends.
- Commit changed usage rows, source positions and event identities together in SQLite. Ordinary usage commits are spaced 10 minutes apart and quit still flushes pending work. The report index saves at most every 5 minutes, and file-change scans coalesce for 2 seconds.
- Use a zero-safe logarithmic scale for token and cost timelines, and show current Anthropic rates under Pricing basis. Add Haiku 5.5 and Claude 4.6/4.7 comparison rates, update Sonnet 5.5 cache reads, and retain dated historical tariffs.
- Reuse one owned cost-recovery workspace after interruption, and avoid rewriting unchanged recovered details or creating duplicate rollback copies.
- Decide log usage once through admitted counter coverage across Codex, Claude, Grok and OpenCode. Preserve unknown legacy coverage and recovery witnesses; covered intervals cannot add usage under another receipt or scan scope.
- Qualify current allowance numbers through one account, source-date and authentication boundary shared by Live, Settings, Fable and Quota Guard. Keep relay and undated refresh replies as transport/completion evidence.
- Refuse malformed Claude reset clocks without treating them as legitimate null resets; preserve independent allowance windows and measured remaining when a reset is absent.

- Clarify historical coverage gaps, current read failures, unknown allowance and unpriced usage. Add Refresh history to Cost and a History route from live source details; explain recovery limits while preserving retained usage and diagnostics.

- Keep allowance warnings visible for each provider's display window while retaining the stricter notification freshness and confirmation rules. Show aged Claude warnings without sending new alerts; preserve account/reset boundaries and measured remaining when a reset clock is missing.
- Give each confirmed active CLI its own menu-bar dial and output rate. Auto shows all active tools, with optional five-second rotation and hidden names that preserve spoken provider identity.
- Derive status-item activity from dated lifecycle and counter evidence; keep idle quiet and show unavailable speed as an em dash. Preserve saved units and appearance, with allowances in the popover.

## 0.2.2 — Released 2026-09-24

- Replace lime marketing colors with graphite, silver and Frost; use one glass gauge icon for the app and website.
- Add native Liquid Glass to live footer controls on macOS 26+, with native material or solid controls on earlier systems and when transparency is reduced.
- Preserve saved accents and System defaults; Frost replaces Lime in the preset list.
- Refresh the website and native sample captures alongside the signed, notarized 0.2.2 installer.
- Keep candidate notes out of the public release list and load the changelog script and styles through files allowed by the site's Content Security Policy.
- Coordinate click feedback across the website and native app: quick presses, stable play/pause icons, reversible disclosures and a moving report selection. Keep hidden module details out of keyboard and accessibility navigation, and respect Reduce Motion.

- Extend the live dropdown's charcoal canvas and rounded modules across native reports, Settings, and detail sheets, with adaptive Light and increased-contrast treatments.
- Add session dismissal to source, continuity, integrity and allowance warnings; keep diagnostics reachable and resurface changed or escalated warnings.
- Keep the native Settings window at its explicit size instead of collapsing its scrolling content to a zero-size window.
- Brand the macOS installer with the app's glass gauge icon and bind its welcome artwork and distribution metadata into release verification.

- Lead History and Cost with their summary, compact source coverage and scope controls, distinguish report tabs from chart measures, and tighten attribution rows. Add proportional tool/cost composition and keep unpriced cost rows distinct from zero.

### Architecture changes included in 0.2.2

- Distinguish a completed usage read with incomplete coverage from a failed refresh; retain accepted totals, diagnostic scope and the last successful read across restart.
- Share structured diagnostic details across Live, History and Cost, with separate coverage warnings and operational failures.
- Give report scheduling and native window commands explicit owners; keep completed reports visible during source updates and reject obsolete filter results.
- Retain History measure and breakdown and Cost breakdown across report navigation; reopen the live popover when the app is opened again.

### Live and Reports changes included in 0.2.2

- Make the menu-bar popover the canonical live surface, with stable expandable provider modules and explicit speed and remaining labels.
- Open History, Cost and Allowances in a dedicated Reports window; retain selection and filters across navigation.
- Share reading-state notices and Method presentation, preserving missing, zero, partial and stale distinctions.
- Group Settings into menu bar, appearance, allowance warnings, connections and general controls; place source and update status below live readings.


## 0.1.14 — Released 2026-09-24

- Menu-bar remaining is one line that spells out each provider and says remaining once, e.g. `Claude 45% Grok 80% Codex 12% remaining`. Only tools with dated activity in the last hour appear, most recent first; after an hour idle a tool drops off, and with none recent the status item returns to the clean idle face instead of stale remaining.
- Native test groups compile again: two settings headers depended on dashboard navigation, which the logic groups do not link.
- Restore compact speed dials on working popover rows; fix AccessibilityNode accessibilityLabel recursion that crashed 0.1.11; trust the reduceMotion parameter in menu-bar value animation.
- Strip attachment characters from the live menu-bar status item and settings preview accessibility labels (same plain-text path as the preview field), so VoiceOver cannot re-enter the dial attachment.
- Add SF Symbols across navigation, popover, tool markers, activity states, and settings headers for clearer hierarchy.
- Tighten settings empty/sizing chrome and refresh in-app iconography after the e2e stills pass.

## 0.1.13 — Released 2026-09-23

- Quiet first-view chrome on Now, Cost, Quota Guard, and Menu bar settings. Guard no longer prints a no-warning disclaimer; Cost leads with estimate and coverage; the working column puts rate above remaining; method links use native label ink, not the accent; occupancy rules stay in Glance grammar rather than a settings essay.
- Keep configuration in the settings window. Menu bar and Appearance leave the capsule; the popover Settings control opens the existing window, not a SwiftUI Settings scene.
- Name measured Grok remaining on idle Auto and the popover the same way as Codex and Claude, including a measured zero. Unavailable remaining still does not mint a name; working Auto still omits idle neighbors.
- Capsule is Now, History, Cost, and Allowances. Allowances leads with the three CLI remainings; Insights stays in tree without a tab.
- After an end-to-end stills pass: Guard chrome only when a warning exists; View quota opens Allowances; idle Now and the popover keep unconfirmed chairs for stale or failed remaining; Allowances does not reprint Codex remaining under the disclosures; Settings Rate units stays a readable label; welcome and empty Allowances name all three CLIs.

## 0.1.12 — Released 2026-09-19

- Align package identity with the built bundle, share preview/release and static-site paths, and keep website recordings synchronized with the native product.

- Converge report evidence and native presentation: shared read age, scoped calculations, output-based Today totals, provider-column layout, and macOS accent defaults.

- Align allowance windows, reset clocks, forecast lookback, and notification actions across Now, Accounts, Guard and previews. Keep provider display horizons distinct from Guard freshness, snooze and Fable pacing; missing reset and remaining remain independent.

- Reconcile provider discovery, event identity and timestamp parsing, account-attribution copy, and optional cache-write counters with their shared owners. Publish private ledgers, checkpoints and recovery files through the same protected replacement path.

- Keep History, Cost and Insights usable with thousands of retained source warnings: show a compact incomplete-coverage summary and selectable details on demand, without deleting diagnostics.
- Keep diagnostic ordering stable across refreshes and let native selectable text expose its own accessibility label, avoiding recursive accessibility reads when navigating to Cost.
- Avoid a false replacement warning when replaying a fork log containing copied parent metadata before the original child. Recovery still requires the child’s exact counter boundary; genuine and previously retained gaps stay explicit.

### 0.1.11 development work included in 0.1.12

These changes shipped in 0.1.12; there was no separate public 0.1.11 release.

- Retain the installed optional launch-time update check, its saved opt-out and privacy disclosures; downloads remain a manual browser action.
- Preserve console-user reopen after installation.
- Verify development package contents against an exact commit with explicit `--development`; the default release verifier still requires Developer ID signing and notarization.
- Keep idle Auto and the popover focused on measured Codex/Claude remaining, with no invented speed field; preserve working-only Now columns and each tool’s gauge alignment.
- Share remaining and speed copy across Now, Accounts, the status item and VoiceOver. Apply the same account, source-failure and freshness checks before displaying allowance, while qualifying speed and reset time independently.
- Put remaining in the same Now column as that tool's rate and dial. Working Codex no longer shows 64% remaining on a full-bleed row while the gauge sits in a separate centered column.
- Admit Claude remaining when the cache still has utilization even if `resets_at` is null. A missing reset stays unavailable and is not a projected-zero clock; a failed decode is not a measured zero.

## 0.1.9 — Released 2026-09-16

- Keep Now columns aligned with working tools. Auto already stayed quiet and the popover already omitted unused remaining; Now still minted an empty Claude chair from a connection with no reading, so one Codex dial sat between two names. While any tool is working, Now shows exactly those tools. Measured remainings stay when nothing is working. Connection without a reading is not a seat.

## 0.1.8 — Released 2026-09-16

- Keep the menu bar quiet when nothing is running. Auto no longer invents an idle Codex readout, omits unused remaining (including unused Fable remaining and unused Codex or Grok zeros) and a measured Fable zero, and keeps Codex off the bar until it has a measured rate or is running. The dropdown still shows Claude at 0% when that remaining is a measured zero. Fable time left still says no recent use on an explicit or working Claude line. An enabled Quota Guard warning may appear on idle Auto as warning text, not occupancy. `docs/DESIGN.md` states that occupancy rule as a closed glance grammar: Claude-at-zero is the one named idle exception, not a pattern for the next tool.

## 0.1.7 — Released 2026-09-16

- Name History, Accounts and Settings owners in source so DestinationHost matches dashboard titles. The dashboard still uses the capsule destinations; this is not a scene rewrite.
- Declare CFBundlePackageType APPL so Launch Services treats the bundle as an application. The app already launched without it; this fills the omitted application package type.

## 0.1.6 — Released 2026-09-16

- Keep the menu-bar line readable while values change. The status item crossfaded every update, and when a number changed its digit count the whole line shifted, so for a moment it drew two offset copies of itself; with the Fable fields enabled this read as the line rolling to a different value. Text now crossfades only when the old and new lines align exactly, and otherwise switches at once while the speed dial still moves smoothly.

## 0.1.5 — Released 2026-09-16

- Replace an installed 2.x development build. macOS Installer compared short versions first, so 0.1.x packages reported a successful install while leaving the older 2.x app in place. The installer now compares build numbers itself, and refuses a newer installed build with a visible message instead of silently skipping.

## 0.1.4 — Released 2026-09-15

- Keep Claude Code allowance current: every 15 minutes Token Bar asks the installed Claude Code for usage, without a prompt or saved session, and reads only its account-matched cache. The status-line relay still supplies no quota.
- Add optional Fable quota and Fable time-left menu-bar fields. Fable quota is the lowest remaining of Claude’s 5-hour, weekly and Fable weekly limits, named by the limit that binds; time left projects the first of them to run out from a time-weighted average of recent burn.
- Compare Claude reset times at whole seconds so readings from one period line up, letting Claude projected zero and Quota Guard forecasts form.

## 0.1.3 — Released 2026-09-15

- Keep each active tool’s name, rate, status and model details attached to its speed gauge, with aligned column separators and provider-specific accessibility groups.
- Keep account allowances visible while tools are idle; hide Spark allowance cards on Accounts & plans without deleting saved account or plan history.
- Warn on fresh, account-bound quota exhaustion risk while keeping stale or unavailable readings explicit.
- Recover Codex log continuity and delayed appends without recounting previously admitted usage.
- Release synthetic preview models and database owners before removing their temporary files, including interactive close and failure paths.

## 0.1.2 — Released 2026-09-13

- Restore equal active-provider columns and aligned separators, quota rows and large gauges on Now, with complete rate digits and explicit units.
- Compare full request cost per output token, with daily/model coverage, and inspect sourced model API rate changes by effective date.
- Compare account-bound Codex allowance changes with the locally observed input/output/cache mix over matching retained intervals. Resets, gaps and ambiguous evidence remain explicit; no model-specific subscription tariff or host identity is inferred.
- Reuse background comparison results across navigation and matching archived timing when available. Bound archived timing recovery to relevant groups, reuse unchanged history, and retry visible failures with backoff.

### 0.1.1 work included in 0.1.2

These changes shipped in 0.1.2; there was no separate public 0.1.1 release.

- Keep History and Cost reports warm across navigation; publish completed results while new usage is queued.
- Persist the report index and extend it with appended usage instead of rebuilding settled entries.
- Persist private per-chat prompt statistics and byte checkpoints; relaunch and repeat reads reuse processed chats, and changed chats read only their new tail. Prompt text stays out of storage.
- Show native menu-bar and dashboard previews at the top of README.

## 0.1.0 — Initial public release

- Native macOS menu-bar readout for active AI tools, with explicit output-rate units.
- Local usage history for Codex, Claude Code, Grok and OpenCode.
- Account allowance where supported, with freshness and availability labels.
- Durable incremental storage and lazy report updates across launches and pages.
- History filters, CSV exports, API-equivalent cost estimates and local insights.
- Configurable menu-bar fields, rate units, appearance and accent color.
- Product website and private-contact feedback flow in the same source repository.

The public version sequence starts at 0.1.0. A Developer ID signed and
Apple-notarized macOS installer is available in the [v0.1 GitHub Release](https://github.com/rogu3bear/token-bar/releases/tag/v0.1).
An OCI archive with the identical installer was uploaded to GitHub Packages at
launch; that listing is private and is not the current installer. The
public website and README used the direct v0.1 Release asset at launch.
Installation needs no build tools or reboot.
Claude after-turn account allowance refresh remains unavailable; the
account-matched local cache is used when fresh. OpenCode provides history only.
