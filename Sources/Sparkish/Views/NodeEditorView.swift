import SparkishCore
import SwiftUI
import UniformTypeIdentifiers

/// Add or edit a Spark.
struct NodeEditorView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    private let original: SparkNode?
    @State private var name: String
    @State private var host: String
    @State private var user: String
    @State private var port: Int
    @State private var identityFile: String
    @State private var llmPort: Int
    @State private var test: TestState = .idle
    @State private var choosingKey = false

    enum TestState: Equatable {
        case idle, running
        case success(String)
        case failure(String)
    }

    init(node: SparkNode?) {
        original = node
        _name = State(initialValue: node?.name ?? "")
        _host = State(initialValue: node?.ssh.host ?? "")
        _user = State(initialValue: node?.ssh.user ?? "")
        _port = State(initialValue: node?.ssh.port ?? 22)
        _identityFile = State(initialValue: node?.ssh.identityFile ?? "")
        _llmPort = State(initialValue: node?.llmPort ?? 8000)
    }

    private var target: SSHTarget {
        SSHTarget(host: host.trimmingCharacters(in: .whitespaces), port: port,
                  user: user.trimmingCharacters(in: .whitespaces),
                  identityFile: identityFile.isEmpty ? nil : identityFile)
    }

    private var isValid: Bool { !host.trimmingCharacters(in: .whitespaces).isEmpty && (1...65535).contains(port) }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("spark-01"))
                    TextField("Host", text: $host, prompt: Text("spark-01.local, 100.64.0.5 or an ssh config alias"))
                    TextField("User", text: $user, prompt: Text("from ~/.ssh/config"))
                    TextField("SSH port", value: $port, format: .number.grouping(.never))
                    HStack {
                        TextField("Identity file", text: $identityFile, prompt: Text("default keys / agent"))
                        Button("Choose…") { choosingKey = true }
                    }
                } header: {
                    Text("SSH")
                } footer: {
                    Text("Sparkish uses your Mac's OpenSSH with key or agent authentication; ~/.ssh/config and Tailscale SSH apply.")
                        .foregroundStyle(.secondary)
                }

                Section("Model server") {
                    TextField("OpenAI-compatible API port", value: $llmPort, format: .number.grouping(.never))
                }

                Section {
                    HStack {
                        Button("Test Connection") { runTest() }
                            .disabled(!isValid || test == .running)
                        Spacer()
                        switch test {
                        case .idle: EmptyView()
                        case .running: ProgressView().controlSize(.small)
                        case let .success(message):
                            Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        case let .failure(message):
                            Label(message, systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                                .lineLimit(3)
                        }
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                if let original {
                    Button("Remove", role: .destructive) {
                        model.remove(original.id)
                        dismiss()
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(original == nil ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!isValid)
            }
            .padding()
        }
        .frame(width: 520)
        .fileImporter(isPresented: $choosingKey, allowedContentTypes: [.item]) { result in
            if case let .success(url) = result {
                identityFile = (url.path as NSString).abbreviatingWithTildeInPath
            }
        }
        .fileDialogDefaultDirectory(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh"))
        .fileDialogBrowserOptions(.includeHiddenFiles)
    }

    private func runTest() {
        test = .running
        let target = target
        Task {
            do {
                let result = try await SSH.run(target, "hostname; nvidia-smi --query-gpu=name --format=csv,noheader 2>/dev/null | head -1", timeout: 20).check()
                let lines = result.stdout.split(separator: "\n").map(String.init)
                let host = lines.first ?? "?"
                let gpu = lines.count > 1 ? " · \(lines[1])" : " · no NVIDIA GPU found"
                test = .success(host + gpu)
                if name.isEmpty { name = host }
            } catch {
                test = .failure(error.localizedDescription)
            }
        }
    }

    private func save() {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        var node = original ?? SparkNode(name: "", ssh: target)
        node.name = trimmedName.isEmpty ? target.host : trimmedName
        node.ssh = target
        node.llmPort = llmPort
        model.save(node)
        dismiss()
    }
}
