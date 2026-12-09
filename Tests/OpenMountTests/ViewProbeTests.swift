// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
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
        let rows = ViewProbe.forEachTextRows(in: view.body, elements: [String].self)
        #expect(rows == ["row alpha", "row beta"])
    }
}
