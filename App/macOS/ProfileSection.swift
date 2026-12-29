import KanonotanKit
import SwiftUI

/// The sets of settings of one model. What is changed below belongs to the one in use.
struct ProfileSection: View {
    @Environment(AppModel.self) private var app
    let id: String
    @State private var naming = false
    @State private var deleting = false
    @State private var renaming = false
    @State private var name = ""

    var body: some View {
        let profiles = app.profiles(for: id)
        Section {
            if !profiles.isEmpty {
                Picker("Profile", selection: Binding { profiles.active } set: { app.useProfile($0, for: id) }) {
                    ProfileNames(names: profiles.names)
                }
            }
            HStack {
                Button("New Profile…") { (name, naming) = ("", true) }
                if let active = profiles.active {
                    Button("Rename…") { (name, renaming) = (active, true) }
                        .alert("Rename the profile “\(active)”", isPresented: $renaming) {
                            TextField("Name", text: $name)
                            Button("Rename") { app.renameProfile(name, for: id) }.disabled(profiles.usableForActive(name) == nil)
                            Button("Cancel", role: .cancel) {}
                        }
                    Spacer()
                    Button("Delete This Profile…", role: .destructive) { deleting = true }
                        .confirmationDialog("Delete the profile “\(active)”?", isPresented: $deleting) {
                            Button("Delete", role: .destructive) { app.removeProfile(for: id) }
                        } message: { Text("The model goes back to its usual settings.") }
                }
            }
            .alert("New Profile", isPresented: $naming) {
                TextField("Name", text: $name)
                Button("Create") { app.addProfile(name, for: id) }.disabled(profiles.usable(name) == nil)
                Button("Cancel", role: .cancel) {}
            } message: { Text("It starts as a copy of the settings in use now.") }
        } header: {
            Text("Settings")
        } footer: {
            Text("A profile is another set of settings for this model, for example one for agents and one for long documents.")
        }
    }
}

struct ProfileNames: View {
    let names: [String]

    var body: some View {
        Text("Usual").tag(String?.none)
        ForEach(names, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
    }
}
