# Test Coverage Wave 0: Foundation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build the test foundation (coverage instrumentation + gate, ViewProbe inspector, system-binary seam, URLSession injection, fake-bin fixtures) that waves 1-3 build on, without changing app behavior.

**Architecture:** Direct `swiftc` harness stays canonical. A new production file `SystemBinaries.swift` carries injectable system-binary paths; `RcloneRCClient`/`DependencyManager` gain `URLSession` parameters defaulting to `.shared`; a test-only `ViewProbe.swift` does Mirror-based SwiftUI introspection; `test.sh` grows LLVM coverage instrumentation plus a ratcheting gate.

**Tech Stack:** Swift 5 (CLT toolchain), Swift Testing, XCTest-free, Mirror reflection, LLVM coverage (`llvm-profdata`/`llvm-cov`), shell fixtures.

**Spec:** `docs/superpowers/specs/2026-12-02-100pct-test-coverage-design.md`

**Verified by spikes (2026-12-02):** Mirror traversal of `VStack<TupleView<...>>` reaches `Text`/`Button`/`Toggle`/`Image`; `Button.action.closure` casts to `() -> Void` and invoking it mutates model state; `ForEach` `data`+`content` children cast to concrete types and rows render; `NSStatusItem`/`NSPopover`/`NSWorkspace` synthetic notifications all work headless in a CLI process.

**Harness invariants (critical for executors):**
1. New PRODUCTION source files go into `Sources/OpenMountCore/...` AND must be added to BOTH `scripts/build.sh` SOURCES and `scripts/test.sh` CORE_SOURCES lists.
2. New TEST-ONLY files go into `Tests/OpenMountTests/...` and must be added to `scripts/test.sh` TEST_SOURCES.
3. Tests compile into ONE module with the app: internal access just works; no imports of OpenMount needed.
4. Swift Testing runs tests in PARALLEL: never use mutable global state in tests.
5. Run the suite after every change: `./scripts/test.sh` (90 tests pass as baseline).
6. `swift test`/SwiftPM does NOT work locally: never add package dependencies.
7. Branch: `fix/v0.2.1-sweep`. Conventional commit prefixes. No em-dashes, no section signs, in code comments or commits.

---

### Task 1: Coverage instrumentation + ratcheting gate

**Files:**
- Modify: `scripts/test.sh`
- Create: `scripts/check-coverage.sh`
- Create: `scripts/coverage-exclusions.txt`
- Create: `scripts/coverage-threshold.txt`
- Modify: `Makefile` (add `test-coverage` target)

- [x] **Step 1.1: Add coverage flags and post-run report to test.sh**

In `scripts/test.sh`, add to the swiftc invocation (after `-Onone`):

```bash
    -profile-generate -profile-coverage-mapping \
```

After the final test binary run (`"$OUT/OpenMountTests"`), append:

```bash
    # Coverage: merge profile data, export lcov, run the gate.
    xcrun llvm-profdata merge -sparse "$OUT/default.profraw" -o "$OUT/coverage.profdata"
    xcrun llvm-cov export "$OUT/OpenMountTests" \
        -instr-profile="$OUT/coverage.profdata" \
        -format lcov Sources/OpenMountCore > "$OUT/coverage.lcov" 2>/dev/null
    scripts/check-coverage.sh "$OUT/coverage.lcov"
```

- [x] **Step 1.2: Write the gate script**

`scripts/check-coverage.sh`:

```bash
#!/bin/bash
# Ratcheting coverage gate for OpenMountCore. Fails if overall line
# coverage drops below scripts/coverage-threshold.txt (percent, integer).
# Wave 4 raises the threshold to 100; until then this ratchets so
# coverage can only go up. Lines listed in scripts/coverage-exclusions.txt
# count as covered.
set -euo pipefail
cd "$(dirname "$0")/.."

LCOV="${1:-build/tests/coverage.lcov}"
EXCLUSIONS="scripts/coverage-exclusions.txt"
THRESHOLD_FILE="scripts/coverage-threshold.txt"
THRESHOLD="$(cat "$THRESHOLD_FILE")"

# Exclusions: "path:start-end justification" lines.
declare -a EX_PATHS=()
declare -a EX_RANGES=()
if [ -f "$EXCLUSIONS" ]; then
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        case "$line" in \#*) continue;; esac
        path="$(echo "$line" | cut -d: -f1)"
        range="$(echo "$line" | cut -d' ' -f1 | cut -d: -f2)"
        EX_PATHS+=("$path")
        EX_RANGES+=("$range")
    done < "$EXCLUSIONS"
fi

is_excluded() {
    local file="$1" lineno="$2"
    for i in "${!EX_PATHS[@]}"; do
        if [ "${EX_PATHS[$i]}" == "$file" ]; then
            start="$(echo "${EX_RANGES[$i]}" | cut -d- -f1)"
            end="$(echo "${EX_RANGES[$i]}" | cut -d- -f2)"
            if [ "$lineno" -ge "$start" ] && [ "$lineno" -le "$end" ]; then
                return 0
            fi
        fi
    done
    return 1
}

total=0
covered=0
failures=0
current=""
while IFS= read -r line; do
    case "$line" in
        SF:*) current="${line#SF:}";;
        DA:*)
            lineno="${line#DA:}"; lineno="${lineno%%,*}"
            count="${line#DA:}"; count="${count#*,}"
            total=$((total+1))
            if [ "$count" -gt 0 ] || is_excluded "$current" "$lineno"; then
                covered=$((covered+1))
            else
                failures=$((failures+1))
                if [ "$failures" -le 20 ]; then
                    echo "UNCOVERED: $current:$lineno"
                fi
            fi
            ;;
    esac
done < "$LCOV"

if [ "$total" -eq 0 ]; then
    echo "check-coverage: no DA lines found in $LCOV" >&2
    exit 1
fi
percent=$(( covered * 10000 / total ))
echo "Coverage: $covered/$total lines ($(( percent / 100 )).$(( percent % 100 ))%) [threshold $THRESHOLD%]"

if [ "$percent" -lt "$(( THRESHOLD * 100 ))" ]; then
    echo "check-coverage: FAIL - below threshold ($failures uncovered lines)" >&2
    exit 1
fi
echo "check-coverage: OK"
```

`scripts/coverage-threshold.txt` initial content (measured baseline 2026-12-02):

```
12
```

`scripts/coverage-exclusions.txt` initial content:

```
# Lines excluded from the 100% requirement. Format: path:start-end justification
# Target: 0 entries. Hard cap: 50 lines. Every entry needs a reason.
```

- [x] **Step 1.3: Makefile target**

In `Makefile` after the `test:` target:

```make
test-coverage:
	./scripts/test.sh
	@xcrun llvm-cov report build/tests/OpenMountTests \
	    -instr-profile=build/tests/coverage.profdata Sources/OpenMountCore
```

- [x] **Step 1.4: Verify + commit**

Run: `chmod +x scripts/check-coverage.sh && ./scripts/test.sh`
Expected: 90 tests pass; final line `Coverage: ... 12.xx% [threshold 12%]` then `check-coverage: OK`.

Commit: `test: coverage instrumentation with ratcheting gate`

---

### Task 2: ViewProbe (test-only SwiftUI inspector)

**Files:**
- Create: `Tests/OpenMountTests/support/ViewProbe.swift`
- Create: `Tests/OpenMountTests/ViewProbeTests.swift`
- Modify: `scripts/test.sh` (add both to TEST_SOURCES)

- [x] **Step 2.1: Write failing tests**

`Tests/OpenMountTests/ViewProbeTests.swift` — a fixture view exercising Text (literal + interpolated), Button (label + action), Toggle, Image, ForEach rows, conditional content, re-render after model mutation:

```swift
import Testing
import SwiftUI
import Foundation

/// ViewProbe mechanics: text extraction (literal + interpolated), button
/// discovery + action invocation, toggle + image + progress presence,
/// ForEach row extraction, and re-render after model changes.
@Suite
struct ViewProbeTests {

    @MainActor
    final class ProbeModel: ObservableObject {
        @Published var flag = true
        @Published var names = ["alpha", "beta"]
    }

    struct ProbeView: View {
        @ObservedObject var model: ProbeModel

        var body: some View {
            VStack {
                Text("static label")
                Text("count \(model.names.count)")
                Button("do it") { model.flag.toggle() }
                if model.flag {
                    Text("conditional block")
                    Image(systemName: "externaldrive.fill")
                } else {
                    Text("after flip")
                }
                Toggle("switch", isOn: .constant(true))
                ProgressView("working")
                List {
                    ForEach(model.names, id: \.self) { name in
                        Text("row \(name)")
                    }
                }
            }
        }
    }

    @MainActor
    @Test func findsTextsIncludingInterpolation() {
        let model = ProbeModel()
        let texts = ViewProbe.texts(in: ProbeView(model: model).body)
        #expect(texts.contains("static label"))
        #expect(texts.contains("count 2"))
        #expect(texts.contains("conditional block"))
        #expect(!texts.contains("after flip"))
    }

    @MainActor
    @Test func invokesButtonActionAndSeesNewState() {
        let model = ProbeModel()
        let view = ProbeView(model: model)
        let button = ViewProbe.buttons(in: view.body).first
        #expect(button?.labelText == "do it")
        button?.tap()
        #expect(model.flag == false)
        #expect(ViewProbe.texts(in: view.body).contains("after flip"))
    }

    @MainActor
    @Test func findsToggleLabelAndImageSymbol() {
        let model = ProbeModel()
        let view = ProbeView(model: model)
        #expect(ViewProbe.toggleLabels(in: view.body) == ["switch"])
        #expect(ViewProbe.imageSymbols(in: view.body).contains("externaldrive.fill"))
    }

    @MainActor
    @Test func findsProgressViewAndForEachRows() {
        let model = ProbeModel()
        let view = ProbeView(model: model)
        #expect(ViewProbe.progressLabels(in: view.body).contains("working"))
        let rows = ViewProbe.forEachTextRows(in: view.body, elementType: String.self)
        #expect(rows == ["row alpha", "row beta"])
    }
}
```

- [x] **Step 2.2: Run tests to verify they fail**

Run: `./scripts/test.sh`
Expected: compile error (`cannot find 'ViewProbe' in scope`).

- [x] **Step 2.3: Implement ViewProbe**

`Tests/OpenMountTests/support/ViewProbe.swift` — complete implementation (spike-verified mechanics):

```swift
import SwiftUI
import Foundation

/// Test-only SwiftUI view introspection via Mirror reflection. Traverses
/// the value tree of a rendered view body (SwiftUI views are values), so
/// it works with the direct-swiftc harness: no Xcode, no third-party
/// dependencies. Asserts only on public SwiftUI types.
///
/// Mechanics verified against macOS 13 layout (2026-12-02 spikes):
/// - VStack/HStack/ZStack wrap content in Tree<Layout, Content> + TupleView
/// - Text.storage -> anyTextStorage -> LocalizedTextStorage.key (key string
///   + FormatArgument array for interpolation)
/// - Button.action is a ButtonAction struct wrapping a `closure` child that
///   casts to () -> Void and is safe to invoke on @MainActor tests
/// - ForEach exposes `data` and `content` children that cast to concrete
///   types when the caller parameterizes the extension
/// - Optional children appear as `.some` cases and descend naturally
enum ViewProbe {

    // MARK: - Generic traversal

    /// All descendants (including the root if it matches) of a concrete
    /// public SwiftUI type, found by downcast. Works for Text, Image,
    /// ProgressView, and any fully-concrete generic instantiation like
    /// Button<Text> or ForEach<[String], String, Text>.
    static func findAll<T>(_ view: Any, of type: T.Type) -> [T] {
        var results: [T] = []
        collect(view, into: &results, as: type)
        return results
    }

    private static func collect<T>(_ value: Any, into results: inout [T], as type: T.Type) {
        if let match = value as? T {
            results.append(match)
        }
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            // Do not descend into strings.
            let childName = String(describing: Swift.type(of: child.value))
            if childName.hasPrefix("String") || childName.hasPrefix("Optional<String") {
                continue
            }
            collect(child.value, into: &results, as: type)
        }
    }

    // MARK: - Text

    /// Every rendered text string, interpolation formatted (e.g. "count 2").
    static func texts(in view: Any) -> [String] {
        findAll(view, of: Text.self).map(textString)
    }

    /// The display string of a Text: its localized key with FormatArgument
    /// values substituted into %lld/%d/%ld/%@/%f slots.
    static func textString(_ text: Text) -> String {
        var key: String?
        var arguments: [String] = []
        extract(from: text, depth: 0, key: &key, arguments: &arguments)
        guard let key else { return "" }
        return format(key: key, arguments: arguments)
    }

    private static func extract(from value: Any, depth: Int, key: inout String?, arguments: inout [String]) {
        guard depth < 12 else { return }
        let mirror = Mirror(reflecting: value)
        let typeName = String(describing: Swift.type(of: value))
        if typeName == "LocalizedStringKey" {
            for child in mirror.children where child.label == "key" {
                if let s = child.value as? String { key = s }
            }
            return
        }
        if typeName == "FormatArgument" {
            // FormatArgument boxes a (value, ...) tuple; take the first element.
            for child in mirror.children {
                if child.label == "value" {
                    let inner = Mirror(reflecting: child.value)
                    if let first = inner.children.first {
                        arguments.append(stringValue(first.value))
                        return
                    }
                    arguments.append(stringValue(child.value))
                    return
                }
            }
            return
        }
        for child in mirror.children {
            extract(from: child.value, depth: depth + 1, key: &key, arguments: &arguments)
        }
    }

    private static func stringValue(_ value: Any) -> String {
        if let s = value as? String { return s }
        return String(describing: value)
    }

    private static func format(key: String, arguments: [String]) -> String {
        guard !arguments.isEmpty else { return key }
        var result = ""
        var rest = Substring(key)
        var index = 0
        while let percent = rest.firstIndex(of: "%") {
            result += rest[..<percent]
            let after = rest.index(after: percent)
            if after < rest.endIndex, rest[after] == "%" {
                result += "%"
                rest = rest[rest.index(after: after)...]
                continue
            }
            if index < arguments.count {
                result += arguments[index]
                index += 1
            }
            // Skip the format specifier characters.
            var skip = rest.index(after: percent)
            while skip < rest.endIndex, "lld@f.0123456789xXeEgGcCsSuU".contains(rest[skip]) {
                skip = rest.index(after: skip)
            }
            rest = rest[skip...]
        }
        result += rest
        return result
    }

    // MARK: - Buttons

    struct ProbedButton {
        let labelText: String?
        let action: (() -> Void)?

        /// Invokes the button action (main-actor in app code; ViewProbe
        /// tests construct views on the main actor).
        func tap() {
            action?()
        }
    }

    /// All buttons with their label text and invocable action, matched by
    /// type name so any Button<Label> instantiation is found.
    static func buttons(in view: Any) -> [ProbedButton] {
        var results: [ProbedButton] = []
        collectButtons(view, into: &results)
        return results
    }

    private static func collectButtons(_ value: Any, into results: inout [ProbedButton]) {
        let mirror = Mirror(reflecting: value)
        let typeName = String(describing: Swift.type(of: value))
        if typeName.hasPrefix("Button<") {
            var label: Any?
            var action: (() -> Void)?
            for child in mirror.children {
                if child.label == "label" { label = child.value }
                if child.label == "action" {
                    let actionMirror = Mirror(reflecting: child.value)
                    for inner in actionMirror.children where inner.label == "closure" {
                        action = inner.value as? () -> Void
                    }
                }
            }
            var labelText: String?
            if let label {
                if let text = label as? Text {
                    labelText = textString(text)
                } else {
                    labelText = texts(in: label).first
                }
            }
            results.append(ProbedButton(labelText: labelText, action: action))
        }
        for child in mirror.children {
            collectButtons(child.value, into: &results)
        }
    }

    // MARK: - Toggles

    /// Label text of every Toggle.
    static func toggleLabels(in view: Any) -> [String] {
        var results: [String] = []
        collectToggles(view, into: &results)
        return results
    }

    private static func collectToggles(_ value: Any, into results: inout [String]) {
        let mirror = Mirror(reflecting: value)
        let typeName = String(describing: Swift.type(of: value))
        if typeName.hasPrefix("Toggle<") {
            for child in mirror.children where child.label == "label" {
                if let text = child.value as? Text {
                    results.append(textString(text))
                } else {
                    if let first = texts(in: child.value).first {
                        results.append(first)
                    }
                }
            }
        }
        for child in mirror.children {
            collectToggles(child.value, into: &results)
        }
    }

    // MARK: - Images

    /// SF Symbol names of every Image(systemName:) in the tree. The symbol
    /// name is the first String under the Image's internal storage.
    static func imageSymbols(in view: Any) -> [String] {
        findAll(view, of: Image.self).compactMap { image in
            let mirror = Mirror(reflecting: image)
            for child in mirror.children {
                if let s = firstString(in: child.value) {
                    return s
                }
            }
            return nil
        }
    }

    private static func firstString(in value: Any) -> String? {
        if let s = value as? String { return s }
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            if let s = firstString(in: child.value) { return s }
        }
        return nil
    }

    // MARK: - ProgressView

    /// Label text of every ProgressView (no label becomes "").
    static func progressLabels(in view: Any) -> [String] {
        var results: [String] = []
        collectProgress(view, into: &results)
        return results
    }

    private static func collectProgress(_ value: Any, into results: inout [String]) {
        let mirror = Mirror(reflecting: value)
        let typeName = String(describing: Swift.type(of: value))
        if typeName.hasPrefix("ProgressView<") {
            var label = ""
            for child in mirror.children where child.label == "label" {
                let labelTexts = texts(in: child.value)
                label = labelTexts.first ?? ""
            }
            results.append(label)
        }
        for child in mirror.children {
            collectProgress(child.value, into: &results)
        }
    }

    // MARK: - ForEach rows

    /// Extracts ForEach rows where the row content is a single Text.
    /// Data and Content must be concrete at the call site
    /// (e.g. ForEach<[String], String, Text>).
    static func forEachTextRows<Data: RandomAccessCollection, Element>(
        in view: Any,
        elementType: Element.Type
    ) -> [String] where Element == Data.Element {
        let forEachViews = findAll(view, of: ForEach<Data, Element, Text>.self)
        var rows: [String] = []
        for forEach in forEachViews {
            let mirror = Mirror(reflecting: forEach)
            var data: Data?
            var content: ((Data.Element) -> Text)?
            for child in mirror.children {
                if child.label == "data", let d = child.value as? Data {
                    data = d
                }
                if child.label == "content", let c = child.value as? (Data.Element) -> Text {
                    content = c
                }
            }
            guard let data, let content else { continue }
            for element in data {
                rows.append(textString(content(element)))
            }
        }
        return rows
    }
}
```

- [x] **Step 2.4: Wire into test.sh and run**

Add to TEST_SOURCES in `scripts/test.sh` (before `scripts/test-runner/TestRunner.swift`):
```
    Tests/OpenMountTests/support/ViewProbe.swift
    Tests/OpenMountTests/ViewProbeTests.swift
```
Run: `./scripts/test.sh`
Expected: all pass (94 tests). If `imageSymbols` returns empty for `Image(systemName:)`, debug the Image storage layout with a walk-dump (see plan spike notes) and adjust `firstString` traversal.

- [x] **Step 2.5: Commit**

`git add Tests/OpenMountTests/support/ViewProbe.swift Tests/OpenMountTests/ViewProbeTests.swift scripts/test.sh`
Commit: `test: ViewProbe Mirror-based SwiftUI view inspector`

---

### Task 3: SystemBinaries seam

**Files:**
- Create: `Sources/OpenMountCore/Services/SystemBinaries.swift`
- Modify: `scripts/build.sh` and `scripts/test.sh` (add to source lists)
- Modify: every hardcoded system path call site in services

- [x] **Step 3.1: Create the path table**

```swift
import Foundation

/// Absolute paths of the system binaries OpenMount shells out to. The
/// defaults are the real system paths; tests inject a table pointing at
/// scripted fakes so no test can reach the real diskutil or /Volumes.
/// Per-instance injection (never a global) because Swift Testing runs
/// suites in parallel.
struct SystemBinaries: Equatable {
    var diskutil: String
    var pgrep: String
    var ps: String
    var xattr: String
    var unzip: String
    var brew: String
    var osascript: String

    /// The real system paths.
    static let live = SystemBinaries(
        diskutil: "/usr/sbin/diskutil",
        pgrep: "/usr/bin/pgrep",
        ps: "/bin/ps",
        xattr: "/usr/bin/xattr",
        unzip: "/usr/bin/unzip",
        brew: "/opt/homebrew/bin/brew",
        osascript: "/usr/bin/osascript"
    )
}
```

- [x] **Step 3.2: Route every hardcoded path through it**

Call-site inventory (grep each literal):
- `RcloneService`: `/usr/sbin/diskutil` in `unmountVolume`, plus the mount-table command if hardcoded. Add `let binaries: SystemBinaries` with init parameter defaulting to `.live`; use it at call sites.
- `OAuthService`: `/usr/bin/pgrep`, `/bin/ps` (orphan sweep), osascript (browser open) if present. Same pattern.
- `DependencyManager`: `/opt/homebrew/bin/brew` (and fallbacks), `/usr/bin/xattr`, `/usr/bin/unzip`. Same pattern.
- `PrivilegedRunner` if it hardcodes `/usr/bin/osascript`: take the path as a parameter.

No behavior change: the default table equals the current literals. Existing tests must stay green.

- [x] **Step 3.3: Verify + commit**

Run: `./scripts/test.sh`
Expected: all tests pass (no behavior change; coverage unchanged or up).

Commit: `refactor: SystemBinaries injectable path table for system executables`

---

### Task 4: URLSession injection

**Files:**
- Modify: `Sources/OpenMountCore/Services/RcloneService.swift` (RcloneRCClient)
- Modify: `Sources/OpenMountCore/Services/DependencyManager.swift`
- Create: `Tests/OpenMountTests/support/URLProtocolStub.swift`
- Modify: `scripts/test.sh`

- [x] **Step 4.1: RcloneRCClient session parameter**

```swift
struct RcloneRCClient {
    let port: Int
    let credentials: RCCredentials
    let session: URLSession

    init?(port: Int?, credentials: RCCredentials, session: URLSession = .shared) {
        guard let port else { return nil }
        self.port = port
        self.credentials = credentials
        self.session = session
    }
    // post() uses session.data(for:) instead of URLSession.shared.
}
```
Callers in MountManager pass nothing (default .shared) unless constructing for tests.

- [x] **Step 4.2: DependencyManager session parameter**

Add `private let session: URLSession` initialized in `init(session: URLSession = .shared)` (create the init if none), replace every `URLSession.shared.data` call with `session.data`.

- [x] **Step 4.3: URLProtocol test stub**

`Tests/OpenMountTests/support/URLProtocolStub.swift`:

```swift
import Foundation

/// URLProtocol-based HTTP stub: serves canned responses matched by URL
/// prefix. Tests build a URLSession whose configuration uses this
/// protocol, then inject that session into the service under test.
/// State is process-global: tests using it must set responses at the
/// start and clear them at the end (Swift Testing parallelism means
/// only one test at a time should drive a given prefix).
final class URLProtocolStub: URLProtocol {
    nonisolated(unsafe) static var responses: [String: (status: Int, body: String)] = [:]
    nonisolated(unsafe) static var requestedURLs: [String] = []

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url?.absoluteString ?? ""
        Self.requestedURLs.append(url)
        let match = Self.responses.first { url.hasPrefix($0.key) }
        guard let match else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: match.value.status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(match.value.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

enum StubbedSession {
    /// URLSession whose traffic is served entirely by URLProtocolStub.
    static func make() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [URLProtocolStub.self]
        return URLSession(configuration: config)
    }
}
```

Plus `Tests/OpenMountTests/URLProtocolStubTests.swift` smoke test: stub a URL, fetch it through `StubbedSession.make()`, assert body + recorded request (this keeps the stub file covered and proves the mechanism).

- [x] **Step 4.4: Verify + commit**

Run: `./scripts/test.sh` — all pass.
Commit: `refactor: URLSession injection for RC client and dependency downloads; URLProtocol stub`

---

### Task 5: Test fixtures (temp dirs + fake binaries)

**Files:**
- Create: `Tests/OpenMountTests/support/Fixtures.swift`
- Create: `Tests/OpenMountTests/FixturesTests.swift`
- Modify: `scripts/test.sh`

- [x] **Step 5.1: Fixtures helper**

```swift
import Foundation

/// Hermetic test fixtures: per-test temp directory trees and fake-binary
/// scripts. Everything lives under the system temp dir; tests never touch
/// the real /Volumes or system binaries (the injected SystemBinaries
/// table points here).
struct Fixtures {
    let root: URL

    init() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("om-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    var configStore: URL { root }

    /// Directory of fake executables for SystemBinaries injection.
    func fakeBinaries(_ scripts: [String: String]) -> SystemBinaries {
        let bin = root.appendingPathComponent("fake-bin")
        try? FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for (name, body) in scripts {
            let url = bin.appendingPathComponent(name)
            try? body.data(using: .utf8)?.write(to: url)
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return SystemBinaries(
            diskutil: bin.appendingPathComponent("diskutil").path,
            pgrep: bin.appendingPathComponent("pgrep").path,
            ps: bin.appendingPathComponent("ps").path,
            xattr: bin.appendingPathComponent("xattr").path,
            unzip: bin.appendingPathComponent("unzip").path,
            brew: bin.appendingPathComponent("brew").path,
            osascript: bin.appendingPathComponent("osascript").path
        )
    }

    /// Fake rclone: logs each invocation and prints the given stdout,
    /// exiting with the given code.
    func fakeRclone(stdout: [String], exitCode: Int32 = 0, sleepSeconds: Int = 0) -> URL {
        let url = root.appendingPathComponent("fake-rclone")
        let body = """
        #!/bin/bash
        echo "$@" >> "\(root.path)/rclone-calls.log"
        \(sleepSeconds > 0 ? "sleep \(sleepSeconds)" : "")
        \(stdout.map { #"echo "\#($0)""# }.joined(separator: "\n"))
        exit \(exitCode)
        """
        try? body.data(using: .utf8)?.write(to: url)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Recorded rclone invocation argument lines.
    func rcloneCalls() -> [String] {
        let log = root.appendingPathComponent("rclone-calls.log")
        guard let data = try? Data(contentsOf: log),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
```

- [x] **Step 5.2: Smoke test**

`Tests/OpenMountTests/FixturesTests.swift`: run the fake rclone through the REAL `Shell.run` and assert stdout + the invocation log; run a fake-binary script and assert output. Keeps Fixtures.swift covered and proves the mechanism.

- [x] **Step 5.3: Verify + commit**

Run: `./scripts/test.sh` — all pass.
Commit: `test: hermetic fixtures (temp trees, fake binaries) for service tests`

---

## Post-wave-0 checklist (before dispatching wave 1)

- [x] `./scripts/test.sh` green with coverage summary line
- [x] `make test-coverage` prints the per-file table
- [x] `scripts/coverage-threshold.txt` ratchet raised to the wave 0 exit number
- [x] No behavior change: `./scripts/build.sh release` compiles
- [x] All commits conventional, no em-dashes, no section signs

## Wave map (subsequent plans, one per wave, per the spec)

| Wave | Scope | Plan file |
|---|---|---|
| 1 | MountState, ProviderCatalog, Utilities, MountConfig, ConfigStore to 100% | DONE 2026-12-02: commits 4f9a814, 178234e, bb718fb, 1ebe887, cf511c9 (155 tests, 22.94% overall) |
| 2 | MountManager, RcloneService, OAuthService, DependencyManager, LoginItemManager, NetworkMonitor to 100% | DONE 2026-12-02 (waves 2a + 2b; one dead-code defect found and removed) |
| 3 | MenuBarView, AddConnectionView, OnboardingView, SettingsView, Components, MenuBarController | DONE 2026-12-04 (waves 3a + 3b; constructor-injection refactor) |
| 4 | Exclusion audit, threshold to 100, README, docs | DONE 2026-12-04: gate at 100.0%, 390 tests, 57 audited exclusion lines |

FINAL STATE 2026-12-04: 390 tests, 30 suites, 4,465/4,465 instrumented lines
(100.0%), gate threshold 100, suite ~62s. One production defect removed
(unreachable unmount escalation ladder), two UX gaps fixed (brewNotFound
failed-state surfacing, dead loginItem property), one test-infra defect
fixed (URLProtocolStub thread safety).
