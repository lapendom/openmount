// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI
import Foundation

/// Test-only SwiftUI view introspection via Mirror reflection. Traverses
/// the value tree of a rendered view body (SwiftUI views are values), so
/// it works with the direct-swiftc harness: no Xcode, no third-party
/// dependencies. Asserts only on public SwiftUI types.
///
/// Mechanics verified against the macOS 13 layout (2026-12-02 spikes):
/// - VStack/HStack/ZStack wrap content in Tree<Layout, Content> + TupleView
/// - Text.storage -> anyTextStorage -> LocalizedTextStorage.key (key string
///   + FormatArgument array for interpolation)
/// - Button.action is a ButtonAction struct wrapping a `closure` child that
///   casts to () -> Void and is safe to invoke from @MainActor tests
/// - ForEach exposes `data` and `content` children that cast to concrete
///   types when the caller parameterizes the generic call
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
            // Keep descending: the arguments array lives in this struct.
        }
        if typeName == "FormatArgument" {
            // FormatArgument boxes the interpolated value (possibly as an
            // enum case wrapping a tuple). Deep-search for the first
            // scalar and stringify it.
            if let scalar = firstScalar(in: value) {
                arguments.append(scalar)
            }
            return
        }
        for child in mirror.children {
            extract(from: child.value, depth: depth + 1, key: &key, arguments: &arguments)
        }
    }

    /// First scalar found in the value's subtree (Int64 is how SwiftUI
    /// boxes integer interpolation arguments).
    private static func firstScalar(in value: Any) -> String? {
        if let i = value as? Int { return String(i) }
        if let i = value as? Int64 { return String(i) }
        if let i = value as? Int32 { return String(i) }
        if let u = value as? UInt { return String(u) }
        if let s = value as? String { return s }
        if let d = value as? Double { return String(d) }
        if let f = value as? Float { return String(f) }
        if let b = value as? Bool { return String(b) }
        let mirror = Mirror(reflecting: value)
        for child in mirror.children {
            if let s = firstScalar(in: child.value) { return s }
        }
        return nil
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

        /// Invokes the button action (app actions are main-actor; tests
        /// construct views on the main actor).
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
                        // SwiftUI types the closure @MainActor () -> (); the
                        // plain cast can fail on that, so try the isolated
                        // type too (spike-verified both paths).
                        action = (inner.value as? @MainActor () -> Void) as? () -> Void
                        if action == nil {
                            action = inner.value as? () -> Void
                        }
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

    /// SF Symbol names of every Image in the tree. The symbol name is the
    /// first String under the Image's internal storage.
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
            // The label Text can live under differently-named children
            // depending on the SwiftUI version; take the first Text found
            // under this node.
            let labelTexts = texts(in: value)
            results.append(labelTexts.first ?? "")
        }
        for child in mirror.children {
            collectProgress(child.value, into: &results)
        }
    }

    // MARK: - ForEach rows

    /// Extracts every ForEach row by invoking its content closure. Data,
    /// ID, and Content must be concrete at the call site (for example
    /// ForEach<[String], String, Text> for a simple text row list).
    static func forEachRows<Data: RandomAccessCollection, ID: Hashable, Content>(
        in view: Any,
        data: Data.Type,
        id: ID.Type,
        as content: Content.Type
    ) -> [Any] {
        let forEachViews = findAll(view, of: ForEach<Data, ID, Content>.self)
        var rows: [Any] = []
        for forEach in forEachViews {
            let mirror = Mirror(reflecting: forEach)
            var data: Data?
            var content: ((Data.Element) -> Content)?
            for child in mirror.children {
                if child.label == "data", let d = child.value as? Data {
                    data = d
                }
                if child.label == "content", let c = child.value as? (Data.Element) -> Content {
                    content = c
                }
            }
            guard let data, let content else { continue }
            for element in data {
                rows.append(content(element))
            }
        }
        return rows
    }

    /// ForEach rows whose content is a single Text, rendered to strings
    /// (convenience over forEachRows). The collection type must be
    /// concrete at the call site; the ID is Data.Element (the
    /// `id: \.self` form).
    static func forEachTextRows<Data: RandomAccessCollection>(
        in view: Any,
        elements: Data.Type
    ) -> [String] where Data.Element: Hashable {
        let rows = forEachRows(in: view, data: Data.self, id: Data.Element.self, as: Text.self)
        return rows.compactMap { row in
            (row as? Text).map(textString)
        }
    }
}
