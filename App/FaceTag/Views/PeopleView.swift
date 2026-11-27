import EnrollmentKit
import SwiftUI

/// Enrolled people, with per-person delete and wipe-all, both behind Face ID / passcode.
struct PeopleView: View {
    @Environment(AppModel.self) private var model
    @State private var people: [EnrolledPerson] = []
    @State private var message: String?
    @State private var confirmingWipe = false

    var body: some View {
        NavigationStack {
            List {
                if people.isEmpty {
                    Text("Nobody enrolled yet.")
                }
                ForEach(people) { person in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.identity.displayName).font(.headline)
                        Text("\(person.embeddings.count) templates · enrolled \(person.enrolledAt.formatted(date: .abbreviated, time: .omitted))")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("Consent: \(person.consent.typedName), \(person.consent.consentedAt.formatted(date: .abbreviated, time: .shortened)), statement v\(person.consent.statementVersion)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            Task { await delete(person) }
                        }
                    }
                }
                if !people.isEmpty {
                    Section {
                        Button("Wipe all", role: .destructive) { confirmingWipe = true }
                    } footer: {
                        Text("Deletes every person, their face templates and the whole consent log from this iPhone.")
                    }
                }
                if let message {
                    Section { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("People")
            .task { load() }
            .refreshable { load() }
            .confirmationDialog("Wipe everyone?", isPresented: $confirmingWipe, titleVisibility: .visible) {
                Button("Wipe all", role: .destructive) { Task { await wipeAll() } }
            } message: {
                Text("This can't be undone.")
            }
        }
    }

    private func load() {
        do {
            people = try model.enrollmentStore.allPeople()
        } catch {
            message = String(describing: error)
        }
    }

    private func delete(_ person: EnrolledPerson) async {
        do {
            try await model.ownerAuthenticator.authenticate(reason: "Delete \(person.identity.displayName) from FaceTag")
            try model.enrollmentStore.delete(personID: person.id)
            model.refreshTemplates()
            message = "Deleted \(person.identity.displayName)."
        } catch {
            message = String(describing: error)
        }
        load()
    }

    private func wipeAll() async {
        do {
            try await model.ownerAuthenticator.authenticate(reason: "Wipe every enrolled person from FaceTag")
            try model.enrollmentStore.wipeAll()
            model.refreshTemplates()
            message = "Wiped. Nobody is enrolled."
        } catch {
            message = String(describing: error)
        }
        load()
    }
}
