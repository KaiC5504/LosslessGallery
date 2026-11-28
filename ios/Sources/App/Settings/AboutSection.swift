import SwiftUI

/// Belongs inside a `List`: the onboarding warning, then version, build and licences.
struct AboutSection: View {
    var body: some View {
        Section("Vault") {
            Text(VaultWarning.text)
        }
        Section("About") {
            LabeledContent("Version", value: Self.infoValue("CFBundleShortVersionString"))
            LabeledContent("Build", value: Self.infoValue("CFBundleVersion"))
            NavigationLink("Licences") {
                LicencesView()
            }
        }
    }

    private static func infoValue(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "unknown"
    }
}

private struct LicencesView: View {
    var body: some View {
        List {
            Section {
                Text(Licences.grdb)
                    .font(.footnote)
                    .textSelection(.enabled)
            } header: {
                Text("GRDB.swift")
            } footer: {
                Text("MIT License. GRDB keeps the library index.")
            }
        }
        .navigationTitle("Licences")
    }
}

private enum Licences {
    // The licence requires this notice, word for word, in every copy.
    static let grdb = """
        Copyright (C) 2015-2025 Gwendal Roué

        Permission is hereby granted, free of charge, to any person obtaining a copy of this \
        software and associated documentation files (the "Software"), to deal in the Software \
        without restriction, including without limitation the rights to use, copy, modify, \
        merge, publish, distribute, sublicense, and/or sell copies of the Software, and to \
        permit persons to whom the Software is furnished to do so, subject to the following \
        conditions:

        The above copyright notice and this permission notice shall be included in all copies \
        or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, \
        INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A \
        PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT \
        HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF \
        CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR \
        THE USE OR OTHER DEALINGS IN THE SOFTWARE.
        """
}
