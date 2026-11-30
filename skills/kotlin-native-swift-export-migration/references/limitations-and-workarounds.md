# Limitations and workarounds (Kotlin 2.5.0+)

Scope: by-design limits of Swift Export and how to work around them. Version-specific error texts (library
export failures, plugin incompatibilities, compiler defects) are in `known-issues.md`.

Swift Export is Beta. Official limitations: kotlinlang.org/docs/native-swift-export-setup.html#current-limitations and the
"Adjust unsupported constructs" / "Troubleshooting" sections of kotlinlang.org/docs/native-swift-export-migration-guide.html. Re-check
items against the generated Swift of the Kotlin version in use. When something
is missing or broken: (1) find the declaration in `<EXPORT_DIR>/build/SwiftExport/<KOTLIN_TARGET>/files/<Module>/<Module>.{swift,kt}`,
(2) look for `@available(*, unavailable, message: ...)` / `fatalError()` / missing symbols, (3) reshape the
Kotlin API (preferred) or hide the declaration, (4) tell the user what was hidden/changed and why.

## Constructs that don't build

| Symptom | Cause | Workaround |
|---|---|---|
| `compileSwiftExportMainKotlin<Target>`: `e: .../SwiftExport/<KOTLIN_TARGET>/files/<Module>/<Module>.kt: ...` in **your own** module (e.g. `Argument type mismatch: actual type is 'MutableList<Any?>'`) | a declaration uses an unsupported construct, e.g. `MutableList<T>`/`MutableSet<T>`/`MutableMap<K,V>` parameters (mutable collection types are not supported) | change the parameter to read-only `List`/`Set`/`Map`; if the API must stay, hide it with `@HiddenFromObjC` (`kotlin.native.HiddenFromObjC`, opt-in `kotlin.experimental.ExperimentalObjCRefinement`) with a comment. Record the error for the report — worth filing at kotl.in/issue |
| same error with a generic element: `actual type is 'List<Box<Any?>>', but 'List<Box<Profile>>' was expected` | a collection parameter whose element (or value) type is a generic class with a concrete type argument | take `List<OwnType>` and map in Kotlin, or a non-generic wrapper type — `wrapping-generics.md` |

## Not exported / limited (no build error — the API is just missing or different)

Constructs with a Kotlin-side reshape are in the table of `kotlin-api-preparation.md` Step 3: default arguments,
parameters of generic classes, `inline reified`, `protected`, `@ShouldRefineInSwift`, mutable and custom
collections, NSObject-named properties, undeclared exceptions, NSObject subclasses, C types, names that clash with
Swift/SwiftUI types, flows created in Swift, opt-in APIs. Limits with nothing to reshape:

1. **Generics erased** — no Swift type parameters; cast results (`as!`). F-bounded / multi-bound generics not exported.
2. **Map/Set with interface-typed keys** — unavailable.
3. **`kotlin.Array`/primitive arrays** — not generic in Swift and not constructible from Swift (`init` traps);
   create on the Kotlin side or use `List`.
4. **Enum classes** lose Kotlin interface conformances in Swift; in sealed hierarchies they aren't `sealedType()` cases.
5. **Extensions in non-root packages** — static functions with receiver argument, not Swift extensions; extension
   operators are plain functions.
6. **Companion blocks/static extensions (new Kotlin feature)**, `Enum.values()` — not exported (`allCases` works).
7. **No completion-handler variants** of suspend functions.
8. **Hand-written cinterop klib types** are not exported (SwiftPM-import cinterops are).
9. Swift **structs/enums can't conform** to Kotlin interfaces (protocols require `KotlinBase`).
10. **No compiler-argument API in the Swift Export DSL** — set options in the module-level `compilerOptions {}`.
11. **Swift package integration**: `swiftPMDependencies` imports are not supported in Kotlin 2.5.0 (newer versions:
    check the setup page's known issues).

## Runtime traps to test for

| Symptom (console) | Cause | Fix |
|---|---|---|
| `Fatal error: Cannot invoke the inherited implementation of abstract member '...': a Swift subclass must override it` | Swift subclass of a Kotlin abstract class misses an override (compiles fine) | implement every abstract member |
| `... is an abstract class and cannot be instantiated directly` | `AbstractBase()` called | instantiate a subclass |
| `Could not cast value of type 'Swift.Double' to 'Swift.Int'` | Swift integer literal passed to a Kotlin `Any`/`T` parameter becomes `Double` | pass `Int32(x)`; cast back to `Int32` |
| `Could not cast value of type ... to ...` after `as!` on erased generics | wrong assumption about the erased type | use `as?` and inspect; check the Kotlin type (`Int` is `Int32`, `Long` is `Int64`) |
| Kotlin `kotlin.Exception` uncaught / app terminates | exception from non-`@Throws` function | add `@Throws(...)` in Kotlin, handle `catch` in Swift |
| `CancellationError` thrown from `for try await` / `try await` | the Swift Task was cancelled (view disappeared) | `catch is CancellationError {}` — normal |
| `Fatal error` in a user-module function/property that mentions a type of a `HIDDEN` dependency | such declarations are generated as `fatalError()` stubs | replace with a wrapper that doesn't expose the hidden type (`hiding-broken-dependencies.md` §4) |
| `missing sealedType for ...` | a subclass not covered by the generated enum | make the subclass public/exported or handle with casts |

## Obsolete workarounds you may find in older samples (don't copy them)

- `swiftExport { moduleName; flattenPackage; export(...) }` — the deprecated pre-2.5 DSL (error in Kotlin 2.5.20, removed in 2.6.0); don't write it: use `export { swift { } }`.
- `(nil as X?)!` placeholders / "Swift can't instantiate KotlinBase subclasses" — Swift classes can subclass
  `KotlinBase` (or an exported Kotlin `open class`, as in the docs) and be instantiated.
- `settings.put(SWIFT_EXPORT_COROUTINES_SUPPORT_TURNED_ON, "true")` — coroutine support is automatic.
- `flow._flow` — use `flow.wrapped` (or better, `asAsyncSequence()`).
- `-Xexport-kdoc` free compiler arg — not needed.
- Post-processing generated Swift in a Gradle `doLast` to delete duplicate stubs — hide the broken dependency
  (`SwiftExportVisibility.HIDDEN`) and wrap it, or fix the Kotlin side.
- Manual `OTHER_LDFLAGS = -l<Module>` — not needed (autolinked); only system libs may be needed.
