#!/usr/bin/env bash
# Phase 6 build checks for a Swift Export migration. Prints PASS/FAIL/WARN per check and RESULT=PASS|FAIL.
# Exit code: 0 if every check passed, 1 otherwise, 2 on usage errors. bash 3.2 / BSD tools.
#
# Usage:
#   verify.sh --project <App.xcodeproj> --scheme <Scheme> --shared-dir <shared module dir> --scratch <dir>
#             [--destination '<xcodebuild -destination>'] [--basename <old framework baseName>]
#             [--targets 'TargetA,TargetB'] [--configuration Debug] [--workspace <App.xcworkspace>]
#             [--integration xcode|spm] [--pbxproj-only] [--repo-root <dir>] [--kotlin-platforms ios,macos]
#             [--export-dir <EXPORT_DIR>] [--compose-resources]
#
#   --shared-dir   dir of <SHARED_MODULE> (where build/xcode-frameworks of the old ObjC framework lived)
#   --basename     <BASENAME>; default: last path component of --shared-dir
#   --targets      <APP_TARGETS> to check in project.pbxproj; default: the scheme's targets (shared scheme
#                  file), else the target named like the scheme. Other targets are listed as INFO only.
#   --destination  default: a booted iPhone simulator, else the first available one
#   --integration  spm = swiftPackageIntegration() (no Run Script; skips the embedSwiftExportForXcode log check)
#   --pbxproj-only only the project.pbxproj + build-file checks (no build, nothing removed); never a Phase 6 PASS
#   --repo-root    where to look for a deprecated swiftExport { } block (must not exist; build files, buildSrc, build-logic);
#                  default: the git top level of --project, else the parent of --shared-dir
#   --kotlin-platforms  Apple platforms Kotlin builds (deployment targets are enforced only for these); default:
#                  from the Apple targets named in <shared-dir>/build.gradle(.kts), else ios,macos,tvos,watchos
#                  (targets set in a convention plugin aren't seen here: pass preflight's KOTLIN_APPLE_PLATFORMS)
#   --export-dir   <EXPORT_DIR> (module with xcodeIntegration()); default: <repo-root>/ios-export if it has Swift
#                  Export output, else --shared-dir. Used for the fatalError() stub check.
#   --compose-resources  check the Compose Multiplatform resources in the .app even if no composeResources dir
#                  is found under the repo (detected automatically otherwise)
#
# What it does: rm -rf <shared-dir>/build/xcode-frameworks; clean xcodebuild with a fresh derivedData under
# <SCRATCH>/verify-dd; checks the exit code, the log (embedSwiftExportForXcode ran, embedAndSignAppleFrameworkForXcode
# did not, no Swift Export DSL diagnostics), project.pbxproj per target (leftovers, Run Script order, and
# sandboxing + deployment target in EVERY build configuration), no deprecated swiftExport { } block left in the
# repo, and prints an ANSI-stripped error summary plus the built .app path and bundle id. Test targets in --targets
# (unit-test / ui-testing) are compiled with `xcodebuild build-for-testing`. Compose resources (if the project has
# composeResources) must be in the built .app. Generated fatalError() stubs called from the app's Swift are WARNed.
# It does not run the app: do the Maestro check from SKILL.md Phase 6 afterwards.
# Never read stdin: a grep whose file list expands to nothing would otherwise wait forever.
exec </dev/null
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
PROJECT="" WORKSPACE="" SCHEME="" SHARED_DIR="" SCRATCH="" DEST="" BASENAME="" TARGETS="" CONFIG="Debug" INTEGRATION="xcode" BUILD=1 REPO="" KPLATS="" EXPORT_DIR="" COMPOSE=0

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --workspace) WORKSPACE="$2"; shift 2 ;;
    --scheme) SCHEME="$2"; shift 2 ;;
    --shared-dir) SHARED_DIR="$2"; shift 2 ;;
    --scratch) SCRATCH="$2"; shift 2 ;;
    --destination) DEST="$2"; shift 2 ;;
    --basename) BASENAME="$2"; shift 2 ;;
    --targets) TARGETS="$2"; shift 2 ;;
    --configuration) CONFIG="$2"; shift 2 ;;
    --integration) INTEGRATION="$2"; shift 2 ;;
    --pbxproj-only) BUILD=0; shift ;;
    --repo-root) REPO="$2"; shift 2 ;;
    --kotlin-platforms) KPLATS="$2"; shift 2 ;;
    --export-dir) EXPORT_DIR="$2"; shift 2 ;;
    --compose-resources) COMPOSE=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done
[ -n "$PROJECT" ] && [ -n "$SCHEME" ] && [ -n "$SHARED_DIR" ] && [ -n "$SCRATCH" ] || usage
PBX="$PROJECT/project.pbxproj"
[ -f "$PBX" ] || { echo "not found: $PBX" >&2; exit 2; }
[ -d "$SHARED_DIR" ] || { echo "not a directory: $SHARED_DIR" >&2; exit 2; }
[ -n "$BASENAME" ] || BASENAME="$(basename "$SHARED_DIR")"
mkdir -p "$SCRATCH" || exit 2
if [ -z "$REPO" ]; then
  REPO=$(git -C "$(dirname "$PROJECT")" rev-parse --show-toplevel 2>/dev/null) || REPO=""
  [ -n "$REPO" ] || REPO=$(cd "$SHARED_DIR/.." && pwd)
fi
# Apple platforms Kotlin builds: --kotlin-platforms (SKILL.md passes preflight's, which also reads convention
# plugins), else the shared module's build file, else enforce every platform
KPLATS_SRC="--kotlin-platforms"
if [ -z "$KPLATS" ]; then
  KPLATS_SRC="$SHARED_DIR/build.gradle(.kts)"
  KPLATS=$(for f in "$SHARED_DIR"/build.gradle.kts "$SHARED_DIR"/build.gradle; do [ -f "$f" ] && awk -f "$HERE/lib/strip-comments.awk" "$f"; done \
    | grep -oE '\b(ios|macos|tvos|watchos)(X64|Arm64|SimulatorArm64|DeviceArm64|Arm32)\b' \
    | sed -E 's/(X64|Arm64|SimulatorArm64|DeviceArm64|Arm32)$//' | sort -u | paste -sd, -)
fi

FAILS=0
pass() { printf 'PASS %s: %s\n' "$1" "$2"; }
fail() { printf 'FAIL %s: %s\n' "$1" "$2"; FAILS=$((FAILS + 1)); }
warn() { printf 'WARN %s: %s\n' "$1" "$2"; }
info() { printf 'INFO %s: %s\n' "$1" "$2"; }

# --- targets in scope -----------------------------------------------------------------------------
if [ -z "$TARGETS" ]; then
  SCHEME_FILE=$(find "$PROJECT" -name "$SCHEME.xcscheme" 2>/dev/null | head -n 1)
  if [ -n "$SCHEME_FILE" ]; then
    TARGETS=$(sed -n '/<BuildAction[[:space:]>]*$/,/<\/BuildAction>/p' "$SCHEME_FILE" | grep -o 'BlueprintName = "[^"]*"' \
      | sed 's/BlueprintName = "\(.*\)"/\1/' | grep -vE 'Tests$' | sort -u | paste -sd, -)
  fi
  [ -n "$TARGETS" ] || TARGETS="$SCHEME"
fi
info targets "checking $TARGETS (override with --targets)"
if [ -n "$KPLATS" ]; then info kotlin-platforms "$KPLATS (from $KPLATS_SRC)"
else info kotlin-platforms "no Apple targets in $KPLATS_SRC (convention plugin?): enforcing ios,macos,tvos,watchos; pass --kotlin-platforms (preflight KOTLIN_APPLE_PLATFORMS)"; fi

# --- destination ------------------------------------------------------------------------------------
if [ $BUILD -eq 1 ] && [ -z "$DEST" ]; then
  UDID=$(xcrun simctl list devices available 2>/dev/null | grep -E 'iPhone' | grep -E '\(Booted\)' | head -n 1 \
    | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
  [ -n "$UDID" ] || UDID=$(xcrun simctl list devices available 2>/dev/null | grep -E 'iPhone' | head -n 1 \
    | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
  [ -n "$UDID" ] || { echo "no available iPhone simulator; pass --destination" >&2; exit 2; }
  DEST="platform=iOS Simulator,id=$UDID"
fi
DD="$SCRATCH/verify-dd"; LOG="$SCRATCH/verify-build.log"; CLEAN="$SCRATCH/verify-build.clean.log"
if [ $BUILD -eq 1 ]; then
info destination "$DEST"

# --- 1. stale ObjC framework ---------------------------------------------------------------------------
STALE="$SHARED_DIR/build/xcode-frameworks"
if [ -e "$STALE" ]; then rm -rf "$STALE"; info stale-framework "removed $STALE"; else info stale-framework "none at $STALE"; fi

# --- 2. clean build ----------------------------------------------------------------------------------
rm -rf "$DD"
if [ -n "$WORKSPACE" ]; then SRC=(-workspace "$WORKSPACE"); else SRC=(-project "$PROJECT"); fi
echo "Building (log: $LOG) ..."
xcodebuild "${SRC[@]}" -scheme "$SCHEME" -configuration "$CONFIG" -destination "$DEST" \
  -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO clean build > "$LOG" 2>&1
RC=$?
sed $'s/\x1b\\[[0-9;]*[A-Za-z]//g' "$LOG" > "$CLEAN"
if [ $RC -eq 0 ]; then pass build "xcodebuild exit 0"; else fail build "xcodebuild exit $RC"; fi

# --- 3./4. which integration ran -------------------------------------------------------------------------
if [ "$INTEGRATION" = "spm" ]; then
  info log-swift-export "skipped (--integration spm)"
elif grep -q 'embedSwiftExportForXcode' "$CLEAN"; then
  pass log-swift-export "embedSwiftExportForXcode ran"
elif [ -n "$(find "$DD/Build/Products" -maxdepth 2 -name 'ExportedKotlinPackages.swiftmodule' 2>/dev/null | head -n 1)" ]; then
  # Gradle run quietly (-q / --quiet in the Run Script): no task names in the log, but the fresh derived data
  # holds Swift Export's output, so it ran in this build (the Run Script itself is checked per target below)
  pass log-swift-export "Swift Export output (ExportedKotlinPackages.swiftmodule) in the fresh derived data; task name not logged (quiet Gradle?)"
else
  fail log-swift-export "embedSwiftExportForXcode not in the build log and no Swift Export output in $DD (Run Script missing, not run, or build stopped earlier)"
fi
DSLDIAG=$(grep -E "DeprecatedSwiftExportDsl|ConflictingSwiftExportDsls|Deprecated 'swiftExport \{ \}' DSL|Both Swift Export DSLs are configured" "$CLEAN" | sort -u | head -n 3)
if [ -n "$DSLDIAG" ]; then fail log-swift-export-dsl "KGP reports the deprecated swiftExport { } DSL (use only export { swift { } }; delete the old block):"; printf '%s\n' "$DSLDIAG" | sed 's/^/    /'
else pass log-swift-export-dsl "no DeprecatedSwiftExportDsl / ConflictingSwiftExportDsls in the log"; fi
if grep -q 'embedAndSignAppleFrameworkForXcode' "$CLEAN"; then
  fail log-no-objc-export "embedAndSignAppleFrameworkForXcode ran: an old Run Script phase is still active"
else
  pass log-no-objc-export "embedAndSignAppleFrameworkForXcode did not run"
fi
else
  info build "skipped (--pbxproj-only): this is not a Phase 6 PASS"
fi

# --- 5. project.pbxproj per target -------------------------------------------------------------------
in_scope() { case ",$TARGETS," in *",$1,"*) return 0 ;; esac; return 1; }
v_major() { printf '%s' "$1" | sed -E 's/[^0-9.].*$//; s/\..*$//'; }
SEEN="" BUNDLES="" TEST_TARGETS=""
# Apple's plist parser via a Swift script (lib/pbxproj.swift; module cache in TMPDIR, for sandboxed shells):
# one TSV record per target / package reference
PERR="$SCRATCH/verify-pbxproj.err"
if ! PBX_TSV=$(xcrun swift -module-cache-path "${TMPDIR:-/tmp}/kotlin-se-skill-swift-cache" "$HERE/lib/pbxproj.swift" "$PBX" 2>"$PERR"); then
  fail pbxproj-parse "$(grep -v '^[[:space:]]*$' "$PERR" | tail -n 1) — check the file with: plutil -lint \"$PBX\""
  PBX_TSV=""
fi
while IFS=$'\t' read -r kind name ptype plats dts tasks before fws fsp sb xc prods bid; do
  [ "$kind" = "TARGET" ] || continue
  leftovers=""
  case "$tasks" in *embedAndSign*|*syncFramework*) leftovers="$leftovers Run Script calls $tasks;" ;; esac
  case "$fsp" in *xcode-frameworks*) leftovers="$leftovers FRAMEWORK_SEARCH_PATHS has xcode-frameworks;" ;; esac
  case ",$fws," in *",$BASENAME,"*) leftovers="$leftovers OTHER_LDFLAGS has -framework $BASENAME;" ;; esac
  if ! in_scope "$name"; then
    [ -n "$leftovers" ] && info "pbxproj-$name" "not in scope, still on ObjC export:$leftovers (fine only if deliberately left out; report it)"
    continue
  fi
  SEEN="$SEEN,$name"; BUNDLES="$BUNDLES$name=$bid"$'\n'
  if [ -n "$leftovers" ]; then fail "pbxproj-$name" "leftovers:$leftovers"; else pass "pbxproj-$name" "no embedAndSign / xcode-frameworks / -framework $BASENAME"; fi
  # Test bundles (XCTest / UI tests) run inside their host app, whose Run Script already builds the Swift Export
  # module into BUILT_PRODUCTS_DIR: no Run Script phase of their own (only a hostless test target would need one).
  is_test=0; case "$ptype" in *unit-test*|*ui-testing*) is_test=1; TEST_TARGETS="$TEST_TARGETS$name"$'\n' ;; esac
  if [ "$INTEGRATION" != "spm" ] && [ $is_test -eq 1 ]; then
    case "$tasks" in
      *embedSwiftExportForXcode*) info "runscript-$name" "test target has its own $tasks phase; not needed when it has a host app (TEST_HOST) — the app's phase builds the module" ;;
      *) pass "runscript-$name" "test target: no Run Script needed (the host app builds the Swift Export module)" ;;
    esac
  elif [ "$INTEGRATION" != "spm" ]; then
    case "$tasks" in
      *embedSwiftExportForXcode*)
        if [ "$before" = "yes" ]; then pass "runscript-$name" "$tasks, before Compile Sources"
        else fail "runscript-$name" "$tasks runs after Compile Sources"; fi ;;
      *) fail "runscript-$name" "no Run Script phase calls embedSwiftExportForXcode" ;;
    esac
    # per configuration: "NO" when all agree, else e.g. "Debug:NO;Release:-" ("-" = not set)
    if [ "$sb" = "NO" ]; then pass "sandboxing-$name" "ENABLE_USER_SCRIPT_SANDBOXING = NO in every configuration"
    else fail "sandboxing-$name" "ENABLE_USER_SCRIPT_SANDBOXING = ${sb/#-/not set} (- = not set): write ENABLE_USER_SCRIPT_SANDBOXING = NO explicitly into every configuration (KGP fails the build when Xcode sandboxing is on)"; fi
  fi
  # deployment targets per platform and configuration: ios=18.0 or ios=Debug:18.0;Release:17.0
  ok=1; IFS=',' read -r -a dtl <<< "$dts"
  for d in "${dtl[@]}"; do
    p=${d%%=*}; min=18; [ "$p" = macos ] && min=15; [ "$p" = watchos ] && min=11
    # a platform the target supports but Kotlin doesn't build (e.g. macOS in SUPPORTED_PLATFORMS, no macos*() target);
    # Kotlin platforms unknown: those with a documented Swift Export minimum (so not visionOS)
    kp=${KPLATS:-ios,macos,tvos,watchos}
    case ",$kp," in *",$p,"*) ;; *) info "deployment-$name" "$p not enforced: Kotlin builds only $kp (--kotlin-platforms)"; continue ;; esac
    IFS=';' read -r -a cvl <<< "${d#*=}"
    for cv in "${cvl[@]}"; do
      case "$cv" in *:*) cn=${cv%%:*}; v=${cv#*:} ;; *) cn="all configurations"; v=$cv ;; esac
      maj=$(v_major "$v")
      if [ -z "$maj" ]; then warn "deployment-$name" "$p deployment target not set for $cn in the target or project (xcconfig? else the SDK default)"; [ $ok -eq 1 ] && ok=2
      elif [ "$maj" -lt "$min" ]; then fail "deployment-$name" "$p $cn: $v < $min.0"; ok=0; fi
    done
  done
  [ $ok -eq 1 ] && pass "deployment-$name" "$dts"
  [ "$xc" != "-" ] && warn "xcconfig-$name" "settings may be overridden in $xc — check it by hand"
done <<PBXTSV
$PBX_TSV
PBXTSV
IFS=',' read -r -a want <<< "$TARGETS"
for t in "${want[@]}"; do case "$SEEN," in *",$t,"*) ;; *) fail "pbxproj-$t" "target not found in $PBX" ;; esac; done

# --- 5b. no deprecated swiftExport { } block anywhere (module build files, buildSrc, build-logic) ---------------
OLD=$(find "$REPO" \( -name build -o -name .gradle -o -name .kotlin -o -name .git -o -name Pods -o -name DerivedData \
    -o -name .build -o -name node_modules -o -name xcuserdata \) -prune -o -type f \
    \( -name '*.gradle.kts' -o -name '*.gradle' -o \( -name '*.kt' \( -path '*/buildSrc/*' -o -path '*/build-logic/*' -o -path '*/convention-plugins/*' \) \) \) \
    -print0 2>/dev/null | xargs -0 grep -nE 'swiftExport *\{' /dev/null 2>/dev/null | awk -v r="$REPO/" 'index($0, r) == 1 { $0 = substr($0, length(r) + 1) } { print }')
if [ -n "$OLD" ]; then
  fail old-swift-export-dsl "deprecated swiftExport { } block found (use only export { swift { } }; delete the old block):"
  printf '%s\n' "$OLD" | head -n 10 | sed 's/^/    /'
else pass old-swift-export-dsl "no swiftExport { } block under $REPO"; fi

# --- 5c. test targets: compiled only by build-for-testing (a plain build doesn't compile them) ---------------------
if [ $BUILD -eq 1 ] && [ -n "$TEST_TARGETS" ]; then
  TLOG="$SCRATCH/verify-test-build.log"; TCLEAN="$SCRATCH/verify-test-build.clean.log"
  echo "Building test targets (build-for-testing, log: $TLOG) ..."
  xcodebuild "${SRC[@]}" -scheme "$SCHEME" -configuration "$CONFIG" -destination "$DEST" \
    -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO build-for-testing > "$TLOG" 2>&1
  TRC=$?
  sed $'s/\x1b\\[[0-9;]*[A-Za-z]//g' "$TLOG" > "$TCLEAN"
  if grep -qE 'not currently configured for the test action|has no test(s| action)' "$TCLEAN"; then
    printf '%s' "$TEST_TARGETS" | while IFS= read -r t; do [ -n "$t" ] && info "test-build-$t" "skipped: scheme $SCHEME has no test action (not compiled; say so in the report)"; done
  else
    TERRS=$(grep -E '^e: | error: |What went wrong' "$TCLEAN" | grep -vE '^ *export ' | sort -u | head -n 10)
    while IFS= read -r t; do
      [ -n "$t" ] || continue
      xt=$(find "$DD/Build/Products" -maxdepth 4 -name "$t.xctest" -type d 2>/dev/null | head -n 1)
      if [ $TRC -eq 0 ] && [ -n "$xt" ]; then pass "test-build-$t" "build-for-testing compiled $t ($(basename "$xt"))"
      elif [ $TRC -eq 0 ]; then warn "test-build-$t" "build-for-testing exit 0 but no $t.xctest (not in the $SCHEME test action, or another PRODUCT_NAME)"
      else fail "test-build-$t" "build-for-testing exit $TRC (log: $TCLEAN)"; [ -n "$TERRS" ] && printf '%s\n' "$TERRS" | sed 's/^/    /'; TERRS=""
      fi
    done <<TESTS
$TEST_TARGETS
TESTS
  fi
fi

# --- 5d. Compose Multiplatform resources: the module behind the Run Script must sync them into the .app --------
if [ $COMPOSE -eq 0 ] && [ -n "$(find "$REPO" \( -name build -o -name .gradle -o -name .git -o -name Pods -o -name node_modules \) -prune -o -type d -name composeResources -path '*/src/*' -print 2>/dev/null | head -n 1)" ]; then COMPOSE=1; fi
if [ $BUILD -eq 1 ] && [ $COMPOSE -eq 1 ]; then
  APPS=$(find "$DD/Build/Products" -maxdepth 2 -name '*.app' -type d 2>/dev/null | grep -v -- '-Runner\.app$')
  SYNC=$(grep -oE '[A-Za-z0-9_:-]*ComposeResourcesForIos' "$CLEAN" | sort -u | head -n 3 | paste -sd, -)
  if [ -z "$APPS" ]; then fail compose-resources "no .app built, can't check compose-resources/"
  else
    while IFS= read -r app; do
      [ -n "$app" ] || continue
      if [ -d "$app/compose-resources" ]; then pass compose-resources "$(basename "$app")/compose-resources present${SYNC:+ (synced by $SYNC)}"
      else fail compose-resources "$(basename "$app") has no compose-resources/ (${SYNC:-no *ComposeResourcesForIos task ran}): apply the Compose plugin + Compose compiler plugin in <EXPORT_MODULE> (gradle-and-xcode.md, Compose resources); else MissingResourceException at runtime"; fi
    done <<APPLIST
$APPS
APPLIST
  fi
fi

# --- 5e. generated fatalError() stubs (hidden / unsupported types) that the app's Swift calls ---------------------
if [ -z "$EXPORT_DIR" ]; then
  if [ -d "$REPO/ios-export/build/SwiftExport" ]; then EXPORT_DIR="$REPO/ios-export"; else EXPORT_DIR="$SHARED_DIR"; fi
fi
if [ -d "$EXPORT_DIR/build/SwiftExport" ]; then
  STUBN=$("$HERE/find-generated-swift.sh" --stubs "$EXPORT_DIR" 2>/dev/null \
    | sed -nE 's/^[^:]+:[0-9]+: .*(func|var|let) +`?([A-Za-z_][A-Za-z0-9_]*).*/\2/p' \
    | grep -vxE '.{0,2}|_.*|description|debugDescription|hash|hashValue|toString|equals|invoke|get|set|copy|value|values|name|body|id|key|type|data|size|count|first|last|isEmpty|items|list|map|state|content|text|title' | sort -u)
  if [ -n "$STUBN" ]; then
    APPSRC=$(find "$(dirname "$PROJECT")" \( -name build -o -name DerivedData -o -name .build -o -name Pods -o -name '*.xcodeproj' -o -name '*.xcworkspace' \) -prune -o -type f -name '*.swift' -print 2>/dev/null)
    ALT=$(printf '%s\n' "$STUBN" | paste -sd'|' -)
    HITS=""
    # uses only: `.name` member access or a `name(` call; not comments, not Swift declarations of the same name
    [ -n "$APPSRC" ] && HITS=$(printf '%s\n' "$APPSRC" | tr '\n' '\000' | xargs -0 grep -nE "\\.($ALT)\\b|(^|[^A-Za-z0-9_.])($ALT)\\(" /dev/null 2>/dev/null \
      | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' | grep -vE "(func|var|let|case|class|struct|enum|protocol)[[:space:]]+($ALT)\\b" | head -n 20)
    if [ -n "$HITS" ]; then
      printf '%s\n' "$HITS" | while IFS= read -r h; do
        f=${h%%:*}; r=${h#*:}; ln=${r%%:*}; code=${r#*:}
        n=$(printf '%s\n' "$code" | grep -oE "\\.($ALT)\\b|(^|[^A-Za-z0-9_.])($ALT)\\(" | head -n 1 | tr -d '.(' | tr -cd 'A-Za-z0-9_')
        warn stub-called "$n ${f#"$REPO"/}:$ln — a generated declaration named $n has a fatalError() body (find-generated-swift.sh --stubs $EXPORT_DIR); traps if this call reaches it"
      done
    else pass stub-called "no generated fatalError() stub name is used in the app's Swift ($(printf '%s\n' "$STUBN" | wc -l | tr -d ' ') stub names)"; fi
  else info stub-called "no fatalError() stubs in the generated Swift"; fi
else info stub-called "no Swift Export output in $EXPORT_DIR (pass --export-dir)"; fi

# --- 6. errors / suspicious warnings -------------------------------------------------------------------
if [ $BUILD -eq 1 ]; then
ERRS=$(grep -E '^e: | error: |^error: |What went wrong|BUILD FAILED|\*\* BUILD FAILED' "$CLEAN" | grep -vE '^ *export ' | sort -u)
NERR=0; [ -n "$ERRS" ] && NERR=$(printf '%s\n' "$ERRS" | wc -l | tr -d ' ')
if [ "$NERR" -eq 0 ]; then pass errors "no error lines in the log"
else
  fail errors "$NERR distinct error lines; first ones (full context: grep -n -A6 'What went wrong\\| error: ' $CLEAN):"
  printf '%s\n' "$ERRS" | head -n 30 | sed 's/^/    /'
fi
CASTS=$(grep -E "cast from .* always fails" "$CLEAN" | sort -u | head -n 10)
[ -n "$CASTS" ] && { warn casts-always-fail "casts that always fail (runtime crashes / dead branches: real bugs, fix them):"; printf '%s\n' "$CASTS" | sed 's/^/    /'; }
NOEFF=$(grep -E "forced cast .* has no effect|conditional cast from .* always succeeds" "$CLEAN" | sort -u)
[ -n "$NOEFF" ] && info casts-no-effect "$(printf '%s\n' "$NOEFF" | wc -l | tr -d ' ') casts with no effect (expected with KMP-NativeCoroutines compatibility mode / typed flows; harmless)"
# what Phase 6 step 2 installs and launches
find "$DD/Build/Products" -maxdepth 2 -name '*.app' -type d 2>/dev/null | sort | while IFS= read -r app; do info app "$app"; done
fi
printf '%s' "$BUNDLES" | while IFS= read -r b; do [ -n "$b" ] && info "bundle-id-${b%%=*}" "${b#*=} (per configuration if they differ; launch the $CONFIG one)"; done

echo
if [ $FAILS -eq 0 ] && [ $BUILD -eq 0 ]; then echo "RESULT=PBXPROJ-PASS  (pbxproj checks only; run without --pbxproj-only for Phase 6)"; exit 0
elif [ $FAILS -eq 0 ]; then echo "RESULT=PASS  (next: run the app + Maestro flow, SKILL.md Phase 6)"; exit 0
elif [ $BUILD -eq 0 ]; then echo "RESULT=FAIL ($FAILS failed, pbxproj checks only)"; exit 1
else echo "RESULT=FAIL ($FAILS failed)  log: $CLEAN"; exit 1; fi
