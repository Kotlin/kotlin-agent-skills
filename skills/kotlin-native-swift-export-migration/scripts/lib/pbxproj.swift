// Reader for Xcode project.pbxproj files, parsed by Apple's own plist parser (old-style or XML). Read-only.
// Used by preflight.sh and verify.sh. Usage: xcrun swift pbxproj.swift path/to/project.pbxproj
// Exit 1 with a message on stderr if the file can't be parsed (check it with `plutil -lint <file>`).
// Output, one tab-separated record per line ("-" = not set):
//   TARGET  name  productType  platforms  deploymentTargets  gradleTasks  scriptBeforeSources
//           linkedFrameworks  frameworkSearchPaths  userScriptSandboxing  xcconfig  packageProducts  bundleId
//   PACKAGE kind(remote|local)  location
// platforms: ios,macos,tvos,watchos,visionos (from SUPPORTED_PLATFORMS, else SDKROOT; union of all configurations)
// Per-configuration settings (deploymentTargets per platform, userScriptSandboxing, bundleId): the target's value,
// else the project's value of the same configuration, else "-". One value if every configuration agrees
// (ios=18.0, NO), otherwise every configuration: ios=Debug:18.0;Release:17.0, Debug:NO;Release:-
// linkedFrameworks (-framework X, -lX) / frameworkSearchPaths: union of all configurations
// gradleTasks: Gradle task names in the target's Run Script phases (e.g. :common:embedAndSignAppleFrameworkForXcode)
// scriptBeforeSources: yes if the first Gradle Run Script phase comes before "Compile Sources"; "-" if no Gradle phase
// Dangling object references (e.g. a removed package still listed) are skipped, not fatal.
import Foundation

typealias Obj = [String: Any]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

guard CommandLine.arguments.count > 1 else { fail("usage: pbxproj.swift <project.pbxproj>") }
let path = CommandLine.arguments[1]
guard let root = NSDictionary(contentsOfFile: path) as? Obj else { fail("cannot parse \(path) as a property list") }
let objects = root["objects"] as? [String: Obj] ?? [:]

func obj(_ id: Any?) -> Obj { (id as? String).flatMap { objects[$0] } ?? [:] }
func isa(_ o: Obj) -> String? { o["isa"] as? String }
// referenced objects of an ID list, skipping dangling IDs
func list(_ o: Obj, _ key: String) -> [Obj] { (o[key] as? [Any] ?? []).map(obj).filter { isa($0) != nil } }
func text(_ v: Any) -> String { (v as? [Any])?.map { "\($0)" }.joined(separator: " ") ?? "\(v)" }
func uniq(_ xs: [String?]) -> [String] {
    var seen = Set<String>()
    return xs.compactMap { $0 }.filter { !$0.isEmpty && $0 != "-" && seen.insert($0).inserted }
}
func joinedOrDash(_ xs: [String?]) -> String { let u = uniq(xs); return u.isEmpty ? "-" : u.joined(separator: ",") }
func split(_ s: String, _ pattern: String) -> [String] { // keeps empty fields, like a regex split
    s.replacingOccurrences(of: pattern, with: "\u{0}", options: .regularExpression)
        .split(separator: "\u{0}", omittingEmptySubsequences: false).map(String.init)
}
func matches(_ s: String, _ pattern: String) -> [String] {
    let re = try! NSRegularExpression(pattern: pattern)
    return re.matches(in: s, range: NSRange(s.startIndex..., in: s)).map { String(s[Range($0.range, in: s)!]) }
}

let project = obj(root["rootObject"])
guard isa(project) == "PBXProject" else { fail("no PBXProject root object in \(path)") }
var projectConfigs: [String: Obj] = [:]
for c in list(obj(project["buildConfigurationList"]), "buildConfigurations") {
    if let name = c["name"] as? String { projectConfigs[name] = c }
}

func settings(_ c: Obj?) -> Obj { c?["buildSettings"] as? Obj ?? [:] }
func configs(_ t: Obj) -> [Obj] { list(obj(t["buildConfigurationList"]), "buildConfigurations") }
// (configuration name, value) for a setting: the target's value, else the project's value of that configuration
func values(_ t: Obj, _ key: String) -> [(String, String?)] {
    configs(t).map { c in
        let name = c["name"] as? String ?? "-"
        let v = settings(c)[key] ?? settings(projectConfigs[name])[key]
        return (name, v.map(text))
    }
}
func union(_ t: Obj, _ key: String) -> String { uniq(values(t, key).map { $0.1 }).joined(separator: " / ") }
func perConfig(_ t: Obj, _ key: String) -> String {
    let vs = values(t, key).map { ($0.0, ($0.1?.isEmpty ?? true) ? "-" : $0.1!) }
    if Set(vs.map { $0.1 }).count <= 1 { return vs.first.map { $0.1 == "-" ? "" : $0.1 } ?? "" }
    return vs.map { "\($0.0):\($0.1)" }.joined(separator: ";")
}
func orDash(_ s: String) -> String { s.isEmpty ? "-" : s }

let platforms = [("iphone", "ios", "IPHONEOS"), ("macosx", "macos", "MACOSX"), ("appletv", "tvos", "TVOS"),
                 ("watch", "watchos", "WATCHOS"), ("xr", "visionos", "XROS")]
var out: [String] = []
for t in list(project, "targets") {
    let sp = union(t, "SUPPORTED_PLATFORMS").isEmpty ? union(t, "SDKROOT") : union(t, "SUPPORTED_PLATFORMS")
    let plats = joinedOrDash(split(sp, "[ /]+").map { w in platforms.first { w.hasPrefix($0.0) }?.1 })
    let platList = plats.split(separator: ",").map(String.init)
    let deployment = orDash(platforms.filter { platList.contains($0.1) }
        .map { "\($0.1)=\(orDash(perConfig(t, $0.2 + "_DEPLOYMENT_TARGET")))" }.joined(separator: ","))

    let phases = list(t, "buildPhases")
    let sources = phases.firstIndex { isa($0) == "PBXSourcesBuildPhase" }
    let gradle = phases.enumerated().filter { _, p in
        isa(p) == "PBXShellScriptBuildPhase" && !matches(p["shellScript"] as? String ?? "", "gradlew|gradle ").isEmpty
    }
    let tasks = joinedOrDash(gradle.flatMap { _, p in
        matches(p["shellScript"] as? String ?? "", "(:[A-Za-z0-9_.-]+)+:[A-Za-z0-9_]+|[A-Za-z]+ForXcode|syncFramework|podInstall")
    })
    let before = gradle.first.map { first in sources.map { first.offset < $0 } ?? true ? "yes" : "no" } ?? "-"

    let ld = split(union(t, "OTHER_LDFLAGS").replacingOccurrences(of: "\"", with: ""), "[ /]+")
    let frameworks = ld.indices.dropLast().map { ld[$0] == "-framework" ? ld[$0 + 1] : nil }
        + ld.filter { !matches($0, "^-l[A-Za-z0-9_+.-]+$").isEmpty }
    let searchPaths = union(t, "FRAMEWORK_SEARCH_PATHS").replacingOccurrences(of: "\n", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let xcconfigs = configs(t).map { obj($0["baseConfigurationReference"])["path"] as? String }
    let products = list(t, "packageProductDependencies").map { $0["productName"] as? String }

    out.append(["TARGET", t["name"] as? String ?? "-", t["productType"] as? String ?? "-", plats, deployment, tasks,
                before, joinedOrDash(frameworks), orDash(searchPaths),
                orDash(perConfig(t, "ENABLE_USER_SCRIPT_SANDBOXING")), joinedOrDash(xcconfigs), joinedOrDash(products),
                orDash(perConfig(t, "PRODUCT_BUNDLE_IDENTIFIER"))].joined(separator: "\t"))
}
for r in list(project, "packageReferences") {
    if let url = r["repositoryURL"] as? String { out.append("PACKAGE\tremote\t\(url)") }
    else if let rel = r["relativePath"] as? String { out.append("PACKAGE\tlocal\t\(rel)") }
}
print(out.joined(separator: "\n"))
