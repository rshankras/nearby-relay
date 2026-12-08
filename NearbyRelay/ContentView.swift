import RelayCore
import SwiftUI

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var draft = ""
    @State private var showingLog = false
    @State private var showingSettings = false

    var body: some View {
        NavigationStack {
            Group {
                if model.started { feed } else { setup }
            }
            .navigationTitle("Nearby Relay")
            .toolbar {
                if model.started {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Settings", systemImage: "gearshape") { showingSettings = true }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Log", systemImage: "list.bullet.rectangle") { showingLog = true }
                    }
                }
            }
            .sheet(isPresented: $showingLog) { LogView(lines: model.logLines) }
            .sheet(isPresented: $showingSettings) { SettingsView(model: model) }
        }
    }

    private var setup: some View {
        Form {
            Section {
                TextField("Your name", text: $model.name)
                    .textInputAutocapitalization(.words)
            } footer: {
                Text("Shown on your posts and to phones in range.")
            }
            Section {
                ServerField(model: model)
            } footer: {
                Text("The address the feed server prints when you start it on the Mac. You can change it later in Settings.")
            }
            Button("Start") { Task { await model.start() } }
                .disabled(model.name.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private var feed: some View {
        List {
            Section {
                StatusLine(text: model.hasSignal ? "Online" : "Offline · posts wait on this phone",
                           systemImage: model.hasSignal ? "wifi" : "wifi.slash", on: model.hasSignal)
                StatusLine(text: nearbyText, systemImage: "dot.radiowaves.left.and.right",
                           on: !model.peopleInRange.isEmpty)
            }
            Section {
                TextField("Write a post", text: $draft, axis: .vertical)
                    .lineLimit(3...8)
                Button("Post") {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    draft = ""
                    Task { await model.post(text) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } footer: {
                Text("Your post is saved on this phone first. It is sent when you are online, or by a nearby phone that is.")
            }
            Section(model.waitingCount == 0 ? "Posts" : "Posts · \(model.waitingCount) waiting") {
                if model.messages.isEmpty {
                    Text("No posts yet. Write one above; it is kept even when you are offline.")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.messages) { stored in
                    PostRow(stored: stored)
                }
            }
        }
    }

    private var nearbyText: String {
        let people = model.peopleInRange
        return people.isEmpty ? "No phones nearby" : "Nearby: " + people.joined(separator: ", ")
    }
}

private struct StatusLine: View {
    let text: String
    let systemImage: String
    let on: Bool

    var body: some View {
        Label {
            Text(text).foregroundStyle(on ? .primary : .secondary)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(on ? Color.green : Color.secondary)
        }
    }
}

private struct PostRow: View {
    let stored: StoredMessage

    private var mine: Bool { stored.origin == .local }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(stored.message.body)
            Label(status, systemImage: icon)
                .font(.footnote.weight(.medium))
                .foregroundStyle(color)
            Text(byline).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var byline: String {
        let created = stored.message.createdAt
        let time = Calendar.current.isDateInToday(created)
            ? created.formatted(date: .omitted, time: .shortened)
            : created.formatted(date: .abbreviated, time: .shortened)
        return mine ? "You · \(time)" : "\(stored.message.senderName) · \(time) · signature checked"
    }

    private var status: String {
        if let millis = stored.publishedAtMillis {
            let time = Date(timeIntervalSince1970: Double(millis) / 1_000).formatted(date: .omitted, time: .shortened)
            return mine ? "Published · \(time)" : "Published for \(stored.message.senderName) · \(time)"
        }
        if let reporter = stored.publishReportedBy {
            return mine ? "Published by \(reporter)'s phone · checking" : "Published, says \(reporter)'s phone"
        }
        if !mine { return "Carrying for \(stored.message.senderName) · waiting to send" }
        let carriers = stored.deliveredTo.count
        return carriers == 0
            ? "Waiting to send"
            : "Waiting to send · also on \(carriers) nearby phone\(carriers == 1 ? "" : "s")"
    }

    private var icon: String {
        if stored.isPublished { return "checkmark.circle.fill" }
        return stored.publishReportedBy == nil ? "clock" : "checkmark.circle"
    }

    private var color: Color {
        if stored.isPublished { return .green }
        return stored.publishReportedBy == nil ? .orange : .accentColor
    }
}

private struct ServerField: View {
    @Bindable var model: AppModel

    var body: some View {
        TextField("Feed server, for example my-mac.local:8080", text: $model.serverAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
    }
}

private struct SettingsView: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ServerField(model: model)
                } header: {
                    Text("Feed server")
                } footer: {
                    Text("Posts are sent here when there is signal. Leave it empty and posts simply wait.")
                }
                Section("This phone") {
                    LabeledContent("Name", value: model.name)
                    LabeledContent("Key", value: String(model.myKeyHex.prefix(8)))
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                Button("Done") {
                    dismiss()
                    Task { await model.serverAddressEdited() }
                }
            }
        }
    }
}

private struct LogView: View {
    let lines: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced())
            }
            .navigationTitle("Log")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
