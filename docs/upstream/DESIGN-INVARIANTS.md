# Design invariants

Decisions this fork has made that an upstream adoption could silently undo.

Each has an anchor. A ledger row with disposition `REJECT-DESIGN` **must** name
the anchor it violates in the `invariant` column. A row with disposition `TAKE`
or `ADAPT` that trips evidence check E2 must carry a written justification
against the named anchor.

`Enforced by` is the honest current state, not an aspiration. An invariant with
`Enforced by: nothing` is one that a careless merge breaks without any test
going red — those are the dangerous ones, and closing that column is the point
of Phase 0 of a catch-up campaign.

---

## Routing and rule-sets

### <a id="no-remote-rulesets"></a>No rule-set may be `Type: Remote`

Every rule-set is bundled in `assets/rulesets/*.srs`, and the core only ever
loads it as `Type: Local` from `<workingDir>/rulesets/`. Remote rule-sets
reintroduce a `raw.githubusercontent.com` dependency on the cold-start path and
leak the fact that this client fetches Hiddify's geo data. In this fork they are
also unsafe: a corrupt cached copy is fatal to start, and a failed first
download can crash the process (`rule_set_remote.go`).

Since 2026-10-04 the files can be refreshed at runtime, but by the app, not the
core: `RulesetUpdater` downloads a newer set from the Rayn mirror and
`RulesetStore` renames it into place, where the core's file watcher reloads it.
The core still sees only local files. See the three invariants below.

- **Enforced by:** `hiddify-core/v2/config/block_rulesets_test.go` ·
  `TestNoRemoteRuleSets`
- **Background:** `RULESETS.md`

### <a id="ruleset-downloads-tunnel-only"></a>Rule-set downloads go only through the tunnel, only from the Rayn mirror

The updater runs only while connected and fetches with `proxyOnly: true`, so the
request never leaves the device outside the tunnel and reveals nothing to the
local network. The mirror serves neutral file names under a Rayn-controlled
host, never an upstream or vendor URL. A direct fetch or an upstream URL would
bring back both reasons the bundle exists.

- **Enforced by:** `test/design/design_invariants_test.dart` · "rule-set
  downloads go only through the tunnel" (source check of
  `lib/core/rulesets/ruleset_updater.dart`)
- **Background:** `RULESETS.md` (Runtime updates), `RULESET-UPDATE-SERVER.md`

### <a id="ruleset-content-guards"></a>Rule-set contents pass the content guards before anyone receives them

The `direct-*` sets decide what bypasses the tunnel. A file that matched a
must-tunnel name (google.com, telegram.org, raynlabs.io, the public DNS
servers, ...) would route that traffic outside the VPN. The guard also caps
file and set size (the iOS extension holds the whole set in memory) and pins
each set's shape: one kind of condition per set, domain-only where a DNS rule
uses it. It reads each set's role off the built config, not off file names. The
mirror's pipeline runs the same test against freshly fetched upstream files and
refuses to publish on failure.

- **Enforced by:** `hiddify-core/v2/config/ruleset_guard_test.go` ·
  `TestRuleSetContentGuards`, `TestRuleSetRolesFollowTheBuiltConfig`,
  `TestRuleSetGuardsRejectBadFiles`
- **Background:** `RULESETS.md` (Content guards), `RULESET-UPDATE-SERVER.md` (the pipeline)

### <a id="ruleset-bundle-fallback"></a>The bundle is always the fallback for a downloaded rule-set

A missing or corrupt local rule-set is fatal to the next core start, so a
download must never be able to keep the VPN down. Every write is verified and
renamed into place with the MANIFEST last; a set that disagrees with its
MANIFEST, is for another schema or file list, is older than the bundle, or was
rejected, is replaced by the bundle at launch; and a core start the downloaded
set breaks puts the bundle back, rejects that version and starts again.

- **Enforced by:** `test/core/rulesets/ruleset_store_test.dart` ·
  `test/features/connection/ruleset_start_guard_test.dart`
- **Background:** `RULESETS.md` (How they reach the core, Safety net)

### <a id="ruleset-tag-filename-map"></a>The rule-set tag ↔ filename map spans four files, and the schema with it

`Makefile` `fetch-rulesets`, `scripts/regen_rulesets_manifest.sh` (`FILES`),
`hiddify-core/v2/config/builder.go` (`Path:` literals), and
`block_rulesets_test.go` (`expectedBlockRuleSets`) must all agree. Changing one
alone produces a core that fails to start.

Adding, removing or renaming a set also bumps `kRulesetSchema`
(`lib/core/rulesets/ruleset_manifest.dart`) and `SCHEMA` in the regen script,
and the mirror publishes the new set under `v<schema>/`. Without that, a build
would download file names its core does not load.

- **Enforced by:** `block_rulesets_test.go` ·
  `TestBundledRuleSetFilesSatisfyConfig` (partial — skips without build tags);
  `ruleset_guard_test.go` · `TestRuleSetRolesFollowTheBuiltConfig` (fails on any
  change to the set list); `test/core/rulesets/ruleset_manifest_test.dart`
  (bundled MANIFEST is `kRulesetSchema` and lists exactly the files beside it)
- **Background:** `RULESETS.md`

### <a id="no-ip-ruleset-in-dns-rule"></a>No IP-based rule-set in a DNS rule

A `geoip`/`-ips` set inside a sing-box **DNS** rule cannot match on address
(there is no address at query time), so the rule matches everything and every
domain is leaked to whichever resolver that branch selects. This has bitten this
fork before.

- **Enforced by:** `block_rulesets_test.go` · `TestBlockDNSRuleUsesDomainSetsOnly`
  (by name); `ruleset_guard_test.go` · `TestRuleSetContentGuards` (by content:
  every set a DNS rule references must hold domain rules only)

### <a id="no-fakeip"></a>FakeIP stays off

The hub runs `domainStrategy: AsIs` and needs real addresses. FakeIP was removed
along with `fakeip-remote-sites.srs`; `store_fakeip` is false.

- **Enforced by:** `v2/config/design_invariants_test.go` · `TestNoFakeIP`, which
  also pins the stronger claim `config_option_repository.dart` makes in a comment
  but never verified: asking for FakeIP explicitly (`EnableFakeDNS = true`) must
  still not produce one, so a subscription override cannot switch it back on.
- **Background:** `Makefile` `fetch-rulesets` comments, `RULESETS.md`

### <a id="no-ntp"></a>No NTP block in the built config

- **Enforced by:** `hiddify-core/v2/config/ntp_removal_test.go` ·
  `TestBuiltConfigHasNoNTPBlock`

### <a id="selector-defaults-to-fastest"></a>The selector offers Fastest server and the exits, and defaults to Fastest

With more than one exit, the `select` group's members are the url-test group
(`lowest`, "Fastest server") followed by the exits, and nothing else. Its
default is `lowest`. That default is where a first connect goes, and where
`Selector.Start` falls back when the cache file names a member that no longer
exists.

There is no round-robin `balance` group ("Auto rotate"). It sent each new
connection to the next exit in turn, so one page left from several addresses
at up to twice the best latency. It was removed in 1.6.4. Devices that had
chosen it fell back to the default with no core migration. App-side records
are cleared by preferences migration v8.

- **Enforced by:** `hiddify-core/v2/config/design_invariants_test.go` ·
  `TestSelectorOffersFastestThenTheExits`, and the golden fixtures
  (`v2/config/testdata/golden/`)

### <a id="fastest-skips-direct-node"></a>A direct node is never Fastest's choice, and never evidence about the hub

**What a direct node is.**
- The middleware can add one exit tagged `EXIT-[SPECIAL] …`, always last.
- It dials its own server and egresses there; it doesn't go through the tier's hub.
- Its tag and server are the same in the primary and standby configs.
- The app and the core recognise it only by that tag prefix, kept as one literal on each side.

**How it's handled:**
- **Fastest server:** the url-test group (`lowest`) leaves it out. The selector keeps it, so a user can still pick it by hand.
- **The fast path:** it isn't among the locations that judge the hub.
- **The hub fingerprint** (`hubDigest`): it leaves its server out.
- **The refresh ladder:** while the location in use is a direct node, the ladder doesn't probe through it or record a check. It doesn't fail over, or report a recovery, on the strength of it.

**Why.** Counted as a hub exit, it did four things wrong:
- hid a dead hub from the fast path;
- sent the ladder's probe to the wrong server;
- made adding or re-addressing it look like the primary hub moving;
- let Fastest move users onto it, silently, whenever the hub died.

- **Enforced by:**
  - `hiddify-core/v2/config/direct_node_test.go`: `TestFastestSkipsTheDirectNode`, `TestDirectNodePrefixMatchesTheApp`.
  - `test/design/design_invariants_test.dart`: "a direct node is never evidence about the hub".
  - `test/features/profile/url_test_snapshot_test.dart` and `hub_reachability_test.dart`.

---

## Confidentiality of configuration

### <a id="no-plaintext-config-dump"></a>`data/current-config.json` is deleted, not gated

The upstream core writes the fully built config to disk in plaintext and logs
`"Current Config is:"`. That file contains the hub address, per-user UUIDs and
Reality shortIDs. This fork **deleted** the write, rather than putting it behind
a runtime flag — a flag is something a shipped binary can be talked into opening.

If an upstream commit reintroduces the write, the only acceptable adoption is
behind `//go:build raynconfigdump`.

- **Enforced by:** `v2/hcore/debug_gating_test.go` ·
  `TestSaveCurrentConfigOnlyCalledUnderBuildTag`. The function itself still
  exists in `v2/config/debug.go`; what is pinned is that no file outside the
  build tag calls it.
- **Background:** `CORE_BUILD.md`

### <a id="config-encrypted-at-rest"></a>Config is encrypted at rest, and LevelDB never holds config content

Profiles live at `configs/<id>.enc` under AES-256-GCM with a per-install keystore
key. The core receives `configContent`, never `configPath`. `saveLastStartRequest`
persists the profile **name** only.

`CORE_BUILD.md` flags this as the regression that "silently undoes everything
above while every test still passes".

- **Enforced by:** *nothing yet.* Needs artifact inspection — assert a fixture
  hub hostname never appears in plaintext in `configs/` or in LevelDB — which the
  in-process harness the other tests use cannot do. **This is the largest
  remaining gap in this document.**
- **Background:** `CORE_BUILD.md`

### <a id="rayn-link-wire-format"></a>`rayn://import/<token>` is AES-256-GCM, and is obfuscation not authentication

Symmetric envelope since 2026-07-29; RSA is gone. Because the nonce is random,
cryptolinks must never be string-compared. The URL form must stay
`rayn://import/<token>` — `Uri.host` lowercases the authority and corrupts
case-sensitive base64url.

- **Enforced by:** `test/utils/rayn_link_key_test.dart`,
  `test/utils/rayn_token_test.dart`
- **Background:** `RAYN-LINK-SYMMETRIC-MIGRATION.md`

### <a id="rayn-only-deep-links"></a>Only `rayn://import/<token>` is accepted

Legacy schemes, raw `https` paste, base64 config paste, the manual-URL form and
the `?url=` parameter were all removed. Upstream continues to develop
profile-import deep links; adopting any of it re-opens the surface.

- **Enforced by:** `test/utils/link_parsers_test.dart` — 12 cases, including the
  *legacy schemes are rejected* group and a check that the `protocols` list
  contains only `rayn`. Already covered before this campaign; recorded here so it
  is not duplicated.

---

## Diagnostics

### <a id="pprof-behind-build-tag"></a>pprof is unreachable in shipped builds

**Corrected 2026-08-02.** This entry previously read "pprof … only exist behind
`raynconfigdump`", which is false and was caught by the test written to enforce
it. `/debug/pprof/*` **is** registered on `http.DefaultServeMux` in every shipped
build: the imported sing-box imports `net/http/pprof` itself, from three separate
packages (`github.com/sagernet/sing-box`, `.../experimental/libbox`,
`go-chi/chi/v5/middleware`), and that submodule is not ours to edit. Removing the
linkage would require forking it — see [never-edit-singbox](#never-edit-singbox).
The comment in `platform/mobile/mobile.go` had this right all along.

So the invariant is about **reachability**, and has two halves, both required:

1. Nothing in a shipped build serves `http.DefaultServeMux`. Passing `nil` as a
   handler means exactly that, and it is a one-word edit away at all times.
   Upstream did precisely this — `http.ListenAndServe("localhost:6060", nil)`
   gated on a user-settable Debug flag, i.e. an unauthenticated local profiling
   endpoint any user could switch on. That listener now lives in
   `v2/hcore/debugtools.go` behind the build tag.
2. `experimental.debug` is never set in the built config. sing-box serves its own
   `/debug/pprof/*` on `experimental.debug.listen` independently of anything we
   write, so leaving that key unset is what keeps *its* listener from starting.

Writing the first test found a live instance of half 1:
`v2/extension/server/run_server.go` served `DefaultServeMux` as its static-file
router behind a TLS listener on `:12346`, so `/debug/pprof/heap` would have been
reachable there. Latent rather than exploited — nothing calls
`StartExtensionServer`, and `cmd/cmd_extension.go` imports the *top-level*
`extension/server`, a different package — but fixed.

- **Enforced by:** `v2/hcore/debug_gating_test.go` ·
  `TestNothingServesDefaultServeMux` and `TestPprofImportOnlyUnderBuildTag`;
  `v2/config/design_invariants_test.go` ·
  `TestExperimentalDebugListenerNeverConfigured` (which also exercises
  `debug`/`trace` log levels, the realistic route by which someone would wire
  `experimental.debug` up)
- **Background:** `CORE_BUILD.md`, `platform/mobile/mobile.go`

### <a id="debug-log-level-debug-builds-only"></a>Debug mode and Log level exist only in debug builds

Below `warn` the core logs every connection destination and every DNS lookup,
documenting both the user's activity and this client's routing design. The two
tiles are wrapped in `if (kDebugMode)` so release AOT dead-code-eliminates them
and their string literals.

- **Enforced by:** the `kDebugMode` const itself
- **Background:** `CORE_BUILD.md`, `lib/features/settings/overview/settings_page.dart`

### <a id="never-ship-raynconfigdump"></a>A core built with `raynconfigdump` must never ship

It writes the full built config to `data/debug-built-config.json` in plaintext.

---

## Telemetry and store compliance

### <a id="no-sentry"></a>Sentry stays removed, and no telemetry replaces it

Removed entirely, including the DSN dart-defines in the Makefile and the native
crashpad checkouts under `external/`. No ambient telemetry may be reintroduced
without explicit approval.

- **Enforced by:** `test/design/design_invariants_test.dart`, group
  *Sentry stays removed* — the pubspec.yaml declaration, the pubspec.lock
  resolution (which catches a transitive reintroduction), and any
  `package:sentry` import under `lib/`.

### <a id="no-ip-lookups"></a>The core makes no IP-geolocation lookups

sing-box 1.14's outbound monitoring asks third-party services for the public IP
and location of every outbound it tests. Through a direct outbound that hands
them the user's real IP address; through an exit, the address of one of our
nodes. Three of the services are plain HTTP. `v2/config/ipinfo_off.go` replaces
the lists it walks with one entry that answers without touching the network.

A DNS reject rule does not stop this and must not be brought back for it. A
direct outbound resolves through `default_domain_resolver`, which skips the DNS
rules, and a VLESS exit sends the hostname to the hub unresolved. Such a rule only
stops users reaching those sites themselves.

The replacement is a variable `go:linkname`, which nothing checks: a sing-box bump
that renames the lists still builds, and the lookups silently resume.

- **Enforced by:** `hiddify-core/v2/config/no_ipinfo_probes_test.go` ·
  `TestIPLookupsNeverDial`, which measures whether anything is dialed

### <a id="no-query-all-packages"></a>`QUERY_ALL_PACKAGES` is not requested

Removed with the per-app-proxy feature for Play compliance. An upstream manifest
change re-adds a permission that blocks release.

- **Enforced by:** `test/design/design_invariants_test.dart`, *QUERY_ALL_PACKAGES
  is not requested in any manifest*. XML comments are stripped first, so the prose
  in `main/AndroidManifest.xml` explaining the removal does not trip it.
- **Background:** `PLAY-SUBMISSION.md`

### <a id="obfuscate-shipped-artifacts"></a>Every shipped artifact is built with `--obfuscate --split-debug-info`

This is the layer that hides the `rayn://` key derivation. Note obfuscation does
**not** strip string literals, which is why key-path logging is `kDebugMode`-gated
separately.

- **Enforced by:** `test/design/design_invariants_test.dart`, group *shipped
  artifacts are obfuscated* — one case per leaf release target (eight; the retired
  `macos-release` only fails, since the Mac client ships through the Mac App
  Store), plus a check that `FF_OBFUSCATE` still carries both flags.

### <a id="android-release-r8"></a>Android release builds run R8, and the Go bridge stays kept

Play scores the DEX code of every bundle for obfuscation, shrinking and
optimization and wants at least 25% in each. With R8 off, 1.6.2 scored 1% for
obfuscation. That `minifyEnabled false` was our own (a7ad3a89, 2026-06-14),
and nothing failed when it went in. Switching R8 off again, or adding one of the
global `-dont*` switches, would be just as quiet. The keeps are the other half:
a minified build that strips the gomobile bridge still builds and signs, then
fails at connect.

- **Enforced by:** `test/design/design_invariants_test.dart`, group *Android
  release runs R8*:
  - `minifyEnabled true` in `android/app/build.gradle`;
  - the `go.**`, `com.raynlabs.core.**` and `com.raynlabs.app.**` keeps in
    `proguard-rules.pro`;
  - none of `-ignorewarnings`, `-dontobfuscate`, `-dontshrink` or
    `-dontoptimize`;
  - both Android release recipes archive the mapping and fail without one.
- **Background:** `CORE_BUILD.md` → "Minification (R8)"

### <a id="never-adopt-prebuilt-core-url"></a>Never adopt upstream changes to the prebuilt-core download URL

`Makefile`'s `windows-libs`, `android-libs`, `macos-libs` and `linux-*-libs`
targets `curl $(CORE_URL)` and untar **Hiddify's prebuilt core** over whatever
was built locally. They are fenced off — only the `build-*` targets are safe.

Upstream keeps them working and will keep changing `CORE_URL` (it moved from
`hiddify-next-core` to `hiddify-core` releases in `14654bd0`). Adopting those
changes has no value here and makes a forbidden path look maintained.

- **Enforced by:** for Apple only, `test/design/design_invariants_test.dart`,
  group *Apple builds cannot fetch upstream prebuilt cores*: `ios-libs` and
  `macos-libs` download nothing and fail, and `ios-prepare` / `macos-prepare`
  depend on no `*-libs` target. The Windows, Android and Linux download targets
  are still live and fenced off only by this anchor and a ledger row; an
  assertion that no release target depends on a `*-libs` target would close it.
- **Background:** `CORE_BUILD.md`, `METHODOLOGY.md` (§ Never)

### <a id="self-update-windows-exe-only"></a>Self-update exists only in the Windows EXE build, and upstream's updater stays deleted

Upstream's `lib/features/app_update/` (a GitHub-releases and appcast checker that
opened a browser) and `appcast.xml` were deleted and stay deleted; upstream
continues to maintain them. Rayn has its own updater, `lib/core/app_update/`,
and it is compiled into the Windows EXE build alone. `kSelfUpdate` is a
dart-define that only `make windows-exe-release` sets, and every use outside the
module sits behind `if (kSelfUpdate && …)`, so the compiler drops the updater,
its manifest address and its pinned keys from Android, iOS, the Mac App Store,
MSIX and the portable ZIP. Google Play forbids an app that updates itself
outside the store, and the App Store answer says the app has no update-check
host. The portable ZIP and MSIX are never updated in place.

- **Enforced by:** `test/design/design_invariants_test.dart`, group *self-update
  exists only in the Windows EXE build*: only `windows-exe-release` defines
  `RAYN_SELF_UPDATE`, once; every `lib/` file outside the module that imports it
  carries the `kSelfUpdate &&` gate. Checked once in a binary (2026-10-04): a
  Windows release build without the define has none of the updater's strings in
  `app.so`, and one with it does.
- **Background:** `INSTALLER-UPDATE-SERVER.md`

### <a id="update-integrity"></a>An update runs only if a pinned key signed it, and only the exact file it names

An update installs code as administrator on every Windows client. The trust
root is an ECDSA P-256 key the owner holds offline; the app pins its public key
in `lib/core/app_update/update_keys.dart` (two slots, for rotation). The
signature covers the exact payload bytes, and the payload names one installer
under `app/windows/` by size and sha256. The R2 bucket, the CDN and any CI can
withhold or delete an update, but none of them can make a client install one.

- The private key never enters the repository or CI. The signing code
  (`update_signing.dart`) is used by `tool/publish_windows_update.dart` and the
  tests, never by `lib/`.
- A stored offer is verified again on every read, because the preferences file
  is user-writable. A manifest older than one already seen is refused.
- The installer is downloaded into `<install dir>\updates`, which only an
  administrator can write, and re-read from disk for its size and digest right
  before it is started. The app runs elevated and starts the installer
  elevated, so a user-writable folder (`%TEMP%`, `%LOCALAPPDATA%`) would let any
  process swap the file between the check and the launch.

- **Enforced by:** `test/core/app_update/update_manifest_test.dart` (signature,
  tampering, unpinned key, malformed envelopes, every pinned key valid) ·
  `update_check_test.dart` (refusals, replay, the stored offer re-verified) ·
  `update_install_test.dart` (size and digest) · `test/design/design_invariants_test.dart`,
  group *self-update exists only in the Windows EXE build* (signing code never
  in `lib/`, a key pinned, the download folder beside the executable, the check
  before the launch).
- **Background:** `INSTALLER-UPDATE-SERVER.md`

### <a id="update-downloads-tunnel-only"></a>Update checks and downloads go only through the tunnel

The checker runs only while connected, and both the manifest and the installer
are fetched with `proxyOnly: true`; a disconnect cancels a download. As with the
rule-sets, the request then shows nothing to the local network, and the host
may not be reachable any other way. A client that cannot connect gets the
account page instead, on the About page.

- **Enforced by:** `test/design/design_invariants_test.dart`, *the manifest and
  the installer come through the core only*.
- **Background:** `INSTALLER-UPDATE-SERVER.md`

---

## Networking policy

### <a id="auth-host-direct"></a>The auth host is always reached DIRECT, never tunnelled

### <a id="logout-local-only"></a>Logout is local-only

`POST /api/public/logout` must never be called; the server session simply lapses.

### <a id="no-url-rotation-allowlist"></a>No hardcoded domain allowlist for URL rotation

An allowlist for `new-url` / `fallback-url` breaks failover and fingerprints the
install base. The audit finding it came from is resolved by privacy-policy
disclosure, not code.

### <a id="probe-urls-cn-resolvable"></a>Connection-test hostnames must be CN-resolvable, or IP literals

Probe hostnames get force-pinned to `doh.pub` with a 24h TTL and the answer leaks
into browser traffic. Poisoning `gstatic`/`google` previously broke `google.com`.
Prefer IP literals.

### <a id="no-copy-about-censorship"></a>No GFW, China, censorship or country references in user-facing copy

Applies to all strings about routing, split-tunnelling and per-app proxy.
Upstream copy does not follow this rule.

---

## Data layer

### <a id="profile-override-is-the-backend-channel"></a>`profile_override` is the backend's per-subscription config channel and stays persisted

`ProfileParser` takes the subscription response headers, filters them to
`allowedOverrideConfigs`, JSON-encodes the survivors and stores them in the
`profile_override` column (`profile_parser.dart:791-805`). At connect,
`connection_repository.dart:231` calls
`configOptionRepository.fullOptionsOverrided(prof.profileOverride)` and merges
them over the serialised options.

That was meant to let the backend retune `remote-dns-address`,
`direct-dns-address` and the rest **per subscription, without a client rebuild**,
and several settings were removed from the UI on that understanding.

**It does not do that today (found 2026-11-08).** Every header first passes the
`allowedProfileHeaders` filter (`profile_parser.dart:670`), which names none of
the override keys, so they are gone before `allowedOverrideConfigs` runs. The only
value that reaches the column is `tls-tricks`, which the parser builds itself from
`enable-fragment` (`:754`). `block-quic` and `url-test-tolerance` were never in
`allowedOverrideConfigs`. The same filter is at the merge base, so this is
inherited. The column still has to stay: `tls-tricks` depends on it, and so does
any future use of the channel.

It is derived-then-persisted, not derivable on demand: the unfiltered headers are
discarded at parse time, and `populated_headers` holds a different subset
(billing period, payment provider, manage URL). Upstream regenerates its
equivalent dynamically via `ProfileParser.profileOverrideHelper(profile:)` and
drops the column in its own v6 — that approach cannot be lifted here without
first persisting something else to regenerate from.

- **Enforced by:** *nothing yet.* An end-to-end assertion that an
  `allowedOverrideConfigs` header survives parse → persist → `fullOptionsOverrided`
  would close it. `profile_parser_test.dart` covers the parsing half only.
- **Rejected upstream commits:** `e6822e2c` (drops the column), `30f30f5d`
  (replaces the stored value with dynamic generation)

### <a id="invite-code-display-only"></a>The invite code is display data, kept in its own store

The middleware sends the referral code and link as two headers,
`subscription-referral-code` and `subscription-referral-link`, on a
subscription config, both or neither.

**Where it's read and kept:**
- It's read only from the response headers of a fetched config. Never from the body, an account verdict, the covert 404, a failure, or the standby precache.
- It's reported after that config is written.
- It's kept in SharedPreferences (`referral_state`), keyed by profile and account. It is never kept in `populatedHeaders`: every config replaces that wholesale, so the first config without the pair would wipe it.

**When it shows and hides** (the MW's C3):
- One config without the pair keeps it.
- Two configs in a row without it hide it.

**What it never affects:** config rebuilds, leases, the hub fingerprint and URL rotation.

**Logging:** no log line carries the code or the link; the app logs only whether it was sent.

- **Enforced by:**
  - `test/design/design_invariants_test.dart`: "the invite code is display data".
  - `test/features/referral/`.
  - `test/features/profile/data/profile_parser_fallback_test.dart`: "invite code".

### <a id="drift-schema-numbering"></a>Drift schema numbers are append-only; upstream's numbering is discarded

This fork is at `schemaVersion => 10` and owns `from5To6`…`from9To10` plus
`lib/core/db/schemas/drift_schema_v6..v10.json`. Upstream is at 5 and its next
bump will be 6 — a different v6 from this one, while **shipped installs are
pinned to this fork's v6 on disk with no way to tell them apart**.

Therefore any upstream schema commit is **always `ADAPT`, never `TAKE`**:

1. Read upstream's step body; extract the intent (which column or table).
2. Do **not** touch `from5To6`…`from9To10` or `drift_schema_v6..v10.json`. They
   describe installs that already exist.
3. Add the intent as a new `from10To11`, using this fork's `_columnExists()`
   guard idiom (`lib/core/db/db.dart`) — upstream's step will not have it, and the
   guard is what makes the migration re-runnable after a partial upgrade.
4. Bump `schemaVersion => 11`.
5. Regenerate `db.steps.dart`, `drift_schema_v11.json` and
   `test/drift/db/generated/schema_v11.dart`.
6. Add the new import to `test/drift/db/migration_test.dart` — the version loop
   is automatic but the import list is manual, so a version omitted there is
   silently untested.

Never renumber. If upstream's v6 does something this fork already did under a
different number, the disposition is `ALREADY` — but record it, because
upstream's v7, v8 … will keep colliding for the life of the fork.

---

## Core boundary

### <a id="never-edit-singbox"></a>`hiddify-core/hiddify-sing-box/` is never edited

It is an imported upstream dependency, consumed as a nested submodule plus a Go
`replace` directive. Editing it would force maintaining a **third** fork. All core
changes live in `hiddify-core/v2/**`.

Confirmed clean as of campaign 2026-08: the gitlink is byte-identical at the
merge base and at `custom-main`.

### <a id="no-v2ray-parser"></a>V2Ray-format subscription content must not parse

Fork commit `9a5601d "Remove Ray2Sing"` deleted the
`ray2sing.Ray2SingboxOptions` branch from `parseConfigContent`, along with the
`ray2sing` submodule and its `go.mod` entry. That removal took the xray-core code
path out of the client; this fork only consumes configs the middleware issues,
reached through a `rayn://import/<token>` subscription URL.

Restoring the parser is the easy-looking way to "fix" upstream's
`TestAddByContent`, which is why the intent is pinned separately and offline.

- **Enforced by:** `v2/config/design_invariants_test.go` ·
  `TestV2RayFormatIsNotParsed`
- **See also:** K2 in `BASELINE.md`

### <a id="no-xray"></a>The xray core is removed

### <a id="warp-removed"></a>WARP is removed

Note upstream converged on this independently (`a447f038`), which *reduces*
future divergence.

---

## Product scope

These exist because upstream keeps building in directions this product does
not go. Without them the same commits get re-triaged every campaign, and
"we don't do that" lives only in someone's memory.

### <a id="no-clash-format"></a>Clash-format subscriptions are never served

The middleware issues sing-box JSON. Nothing in the product produces or consumes
a Clash config, so the Clash parsing path is unexercised surface, not a feature.
Upstream actively maintains it (clash2singbox), and adopting those changes would
mean carrying a parser for a format we never emit.

*Enforced by:* nothing automatic — this is a middleware contract. If the MW ever
serves Clash, this invariant is what has to be revisited first.

### <a id="no-lan-sharing"></a>LAN sharing is not a product feature

`allow-connection-from-lan` ships false and there is no UI to change it. Upstream
adds supporting RPCs (GetLANIP); they have no call site here.

*Enforced by:* the absence of the settings surface. A new RPC alone cannot expose
it, but a UI addition would need this row revisited.

### <a id="linux-port-plan"></a><a id="no-linux-release"></a>Linux is a planned release, behind its own port plan

Reversed 2026-11-08. This was `#no-linux-release`, on the grounds that no Linux
release was planned; the owner now plans one. Linux is still not shipped, and
three things stand between this tree and a first release:

- The `linux-*-prepare` targets in the `Makefile` download Hiddify's prebuilt core
  (see [never-adopt-prebuilt-core-url](#never-adopt-prebuilt-core-url)). They have
  to build ours instead.
- Opening the tunnel needs a privileged helper, and there is none. Upstream's root
  service (`b4908265`, `225378d3`, `8e854547`) is rejected as written: it writes
  the plaintext config to a temp file, against
  [config-encrypted-at-rest](#config-encrypted-at-rest). The helper is designed in
  the Linux port plan.
- `linux/packaging/` still carries Hiddify's names. The `.deb` config installs as
  package `hiddify` and removes Hiddify's user data on uninstall.

Upstream's Linux packaging and safety fixes are now in scope.

*Enforced by:* nothing yet; the port plan owns it.

### <a id="mas-app-extension-only"></a>macOS ships through the Mac App Store, as an app extension

The Mac client is a sandboxed app and a Network Extension app extension, sharing
the iOS Swift code and selling through StoreKit. Upstream also builds a system
extension, Developer ID signing, notarization and a root background service, all
for direct-download builds. Those have no place here and are rejected against this
anchor; fixes that apply to an App Store build are taken.

*Enforced by:* the retired `macos-release` target, and group *Apple builds cannot
fetch upstream prebuilt cores* in `test/design/design_invariants_test.dart`.

### <a id="no-chains"></a>No chained outbounds

Upstream v5 can put WARP, Psiphon or another proxy in front of or behind the chosen
one ("extra security" and "unblocker"). The middleware decides the whole path here,
hub then exit, and a client-added hop would send users' traffic through a provider
they never agreed to.

*Enforced by:* the absence of the options in `v2/config`. Removing the WARP code
([warp-removed](#warp-removed)) does not cover a chain of two ordinary outbounds.

### <a id="fork-owns-its-dependency-set"></a>The fork owns its own dependency set

Upstream's periodic "update dependencies / remove unused packages" sweeps are
computed against upstream's import graph, which is not ours: we deleted large
subsystems and added `crypto`, `pointycastle`, `flutter_secure_storage` and
`pigeon`. Adopting a sweep wholesale can remove something load-bearing here or
force codegen we did not choose — the protobuf-5 case additionally regenerates
the gRPC bindings, where a silent wire mismatch fails only at runtime.

*Enforced by:* `flutter pub get` + build; and for protobuf, the rule that
generated files are regenerated, never cherry-picked.
