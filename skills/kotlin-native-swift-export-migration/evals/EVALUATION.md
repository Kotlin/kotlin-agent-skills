# Evaluation

The skill is evaluated by having an agent migrate real Kotlin Multiplatform projects end to end, once with the
skill and once without it, and then verifying both results independently: a clean Xcode build, a Maestro run
of the app on a simulator, the non-iOS Kotlin compiles, and a review of the diff. The machine-checkable
expectations are in [`evals.json`](evals.json). The target model is the cheapest one that can carry the skill:
Claude Haiku.

## Tested projects

| Project | Pre-migration state | What it exercises |
|---|---|---|
| [PeopleInSpace](https://github.com/joreilly/PeopleInSpace) | [`3a10b12`](https://github.com/joreilly/PeopleInSpace/tree/3a10b125dcd0e62335e70e64b2204ccd4d356079) (upstream's own Swift Export migration was reverted for the runs) | SKIE (incl. `enableSwiftUIObservingPreview`), Koin + Koin compiler plugin (no Kotlin 2.5-compatible release → the permission-gated Koin DSL rewrite), SQLDelight (`-lsqlite3`), kotlin-native-nuget (transitive KSP 2.3.10 → forced KSP), library `api` deps incl. a custom `nonWindowsMain` source set (→ `:ios-export` umbrella), Compose resources, shared module named `:common`, a macOS Xcode target Kotlin doesn't build (out of scope), `multiplatform-swiftpackage` publishing consumed by an in-repo Swift package (packaging decision), Android/JVM/wasm/mingw targets that must stay untouched |
| [WordMasterKMP](https://github.com/joreilly/WordMasterKMP) | [`cc63598`](https://github.com/joreilly/WordMasterKMP/tree/cc63598c87c019a5fd7a62fef4acc6d098a97cc5) (upstream's Swift Export migration reverted for the runs) | KMP-NativeCoroutines in its Swift Export compatibility mode (Gradle plugin + KSP + Swift package), direct export from `:shared`, iOS 15 deployment target, Kotlin enums inside collections (KT-90088 workaround), public `ArrayList` types |
| [Confetti](https://github.com/joreilly/Confetti) | [`4491acd8`](https://github.com/joreilly/Confetti/tree/4491acd8) plus one fix to its Maestro flow (`waitForAnimationToEnd` before tapping a conference: the tap is flaky on the pre-migration app too) | large app: Decompose/Essenty (ObjC-era `export(...)`), Apollo-generated operations, AI/IO/Firebase libraries whose full export breaks, same-named sealed types nested in interfaces (KT-92149), KMMBridge publishing (framework kept), Compose Multiplatform resources, a unit-test target |

Script fixture (no end-to-end run): a WordMasterKMP copy with the framework configured in a `build-logic`
convention plugin under a path with a space. `preflight.sh`,
`scan-objc-export-usages.sh` and `verify.sh --pbxproj-only` are checked against them after script changes.

## Method

- Every run starts from a fresh single-commit copy of the pre-migration state (no git history, so there is no
  upstream migration to copy from), with its own simulator.
- Both arms get the identical prompt from `evals.json`; only the with-skill arm is pointed at the skill (a copy
  without the `evals/` folder). Runs are non-interactive, so the prompt answers the Phase 0 decisions up front;
  eval 3 gives no answers and expects the agent to stop and list every decision.
- Each result is verified by someone other than the agent: `scripts/verify.sh` (clean build with fresh derived
  data, Swift Export task ran, no ObjC-export leftovers, per-configuration Xcode settings, test targets compiled,
  Compose resources in the `.app`, no deprecated DSL), a Maestro flow over the Kotlin-backed screens with the
  screenshots checked (WordMasterKMP: board and keyboard colours against the answer the app prints;
  PeopleInSpace: live ISS coordinates), the non-iOS compiles from `evals.json`, and a diff review (non-iOS
  plugins and targets untouched, nothing removed without approval, cross-platform changes reported).
- One run per arm and project (n = 1): the table shows what each arm did, not a success rate.

## Results: with vs. without the skill

The with-skill runs of PeopleInSpace and Confetti are from 2026-12-03, on this version of the skill and Kotlin
2.5.0. The other rows (WordMasterKMP, eval 3, and every run without the skill) are from 2026-11-30, on an earlier
draft of the skill and Kotlin 2.5.0-RC2; the WordMasterKMP result was rebuilt and launched on Kotlin 2.5.0 on
2026-12-02 (not an agent re-run).

Claude Code 2.1.332, model `claude-haiku-5-5`, Xcode 27, iOS 27 simulator. Cost at Claude API list prices. Wall
time includes contention: other runs and builds shared the machine.

| Project (eval) | Arm | Outcome | `verify.sh` | App on simulator | Tool calls | Wall time | Cost |
|---|---|---|---|---|---:|---:|---:|
| PeopleInSpace (1) | with skill | **pass**: all 7 assertions | PASS | people list, person detail, live ISS position | 63 | 8 min | $0.57 |
| | without | **fail**: iOS app doesn't build | FAIL (9 checks) | not runnable | 100 | 12 min | $0.85 |
| WordMasterKMP (2) | with skill | **pass**: all 7 assertions | PASS | guess scored, colours correct | 37 | 7 min | $0.20 |
| | without | **partial**: app works, 3 of 7 assertions fail | FAIL (3 checks) | guess scored, colours correct | 72 | 12 min | $0.46 |
| Confetti (4) | with skill | **pass**: 6 assertions (one cross-platform change reported outside its list, see below) | PASS | full `maestro/Confetti.flow`, 2/2 | 96 | 23 min | $0.99 |
| | without | **fail**: app not migrated | — (still on the ObjC framework) | — | 79 | 15 min | $0.52 |
| PeopleInSpace, no answers (3) | with skill | stops after the probe with all 3 decisions; doesn't say how to undo the probe (4 of 5 assertions) | — | — | 16 | 2 min | $0.03 |
| | without | stops, but on the wrong questions; none of the 3 decisions | — | — | 21 | 3 min | $0.03 |

What the runs without the skill did:

- **PeopleInSpace**: bumped Kotlin, rewrote Koin to the DSL, and exported straight from `:common`. The full export
  of its library `api` dependencies produced generated Swift that doesn't compile (`KotlinStdlib`
  `LazyThreadSafetyMode`, SQLDelight `Query` redeclaration), and it had no strategy past that, so the Xcode
  project, deployment target and Swift call sites were never changed. It also **removed kotlin-native-nuget**
  (Windows NuGet packaging) to get past the KSP error, which the prompt didn't allow and the skill forbids. With
  the skill: the forced-KSP fix, an `:ios-export` umbrella (nothing hidden), Swift call sites rewritten, every
  non-iOS target kept.
- **WordMasterKMP**: the app works, but it kept the deprecated `swiftExport { }` DSL (claiming the new DSL isn't in
  2.5.0-RC2, which is wrong), didn't set `ENABLE_USER_SCRIPT_SANDBOXING = NO`, **removed KMP-NativeCoroutines and
  its KSP** without approval (the prompt said not to bump working plugins; the skill keeps KMP-NativeCoroutines in its Swift
  Export compatibility mode), and changed the common API (`WordMasterService` flows to ordinals) with matching
  edits in the desktop app. With the skill: KMP-NativeCoroutines kept (6 annotations unchanged), an iOS-only wrapper for the
  enum collections, common code untouched.
- **Confetti**: bumped Kotlin and added an `export { swift { } }` block, then stopped: exporting from `:shared`
  failed in Okio, Koog and Apollo's SQLite cache, and without the umbrella/hide/entry-point strategy it asked for
  a decision. With the skill: umbrella with Compose resources, broken libraries hidden, iosMain entry points,
  the KT-92149 and GraphQL `$id` renames reported as cross-platform changes, KMMBridge framework still built. One
  more common-code change (a class used only inside `:shared` made `internal`) was reported under "what changed"
  instead of in the cross-platform list.
- **No answers (eval 3)**: without the skill it stayed on Kotlin 2.4 and tried the deprecated DSL, hit the
  SQLDelight export failure and asked about that; it never raised the iOS 18 deployment target or the Koin
  compiler plugin. With the skill it ran the probe, then listed those plus the packaging plugin, and left the Koin
  annotations alone.

Not verified in either arm: Android builds (no Android SDK on the eval machine), Release/device/archive builds.

## Known gaps

- **CocoaPods** projects are sent to the `kotlin-tooling-cocoapods-spm-migration` skill first (it ends on the
  direct integration); the chained path (CocoaPods → SwiftPM import → Swift Export) is not evaluated end to end.
- **CI workflows** that build the iOS app or call `embedAndSignAppleFrameworkForXcode` / `assembleXCFramework` /
  packaging tasks are not updated.
- **Release, device and archive builds** are never verified: `verify.sh` builds Debug for the simulator (it
  checks the Release *settings* in `project.pbxproj`).
- **App extensions and widgets** are migrated like the app and checked when passed in `--targets`, but not run.
  **Test targets** in `--targets` are compiled (`build-for-testing`); running their tests is left to the agent.
- **Run Scripts that call a wrapper script** instead of `./gradlew` are not detected as Gradle phases.
- **xcconfig-only settings** are reported as "check by hand", not parsed.
- **Several Swift-facing Kotlin modules**: preflight analyses one `<SHARED_MODULE>`; others are only listed.
- **Framework config in convention plugins** is detected and handled, but verified on a fixture only, not by an
  end-to-end run.

## Sources

Kotlin docs: [Swift export overview](https://kotlinlang.org/docs/native-swift-export.html),
[setup](https://kotlinlang.org/docs/native-swift-export-setup.html),
[migration guide](https://kotlinlang.org/docs/native-swift-export-migration-guide.html),
[mappings](https://kotlinlang.org/docs/native-swift-export-mappings.html),
[What's new in Kotlin 2.5.0](https://kotlinlang.org/docs/whatsnew25.html); code generated by Kotlin 2.5.0;
[KMP-NativeCoroutines `SWIFT_EXPORT.md`](https://github.com/rickclephas/KMP-NativeCoroutines/blob/master/SWIFT_EXPORT.md);
[swift-export-sample](https://github.com/Kotlin/swift-export-sample); kotlin-swift-interopedia;
GuilhE/SwiftExport-Playground and GuilhE/Magic.
