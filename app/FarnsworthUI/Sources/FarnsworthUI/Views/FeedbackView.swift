import SwiftUI
import UniformTypeIdentifiers

/// Help > Send Feedback (GRE-580). Its own window, not a sheet on the mailbox, so it never takes the
/// mailbox window's keyboard: `MailboxKeyRouter` ignores other windows, and the mailbox menus reach only
/// the focused mailbox scene.
public struct FeedbackView: View {
    public static let windowID = "send-feedback"
    public static let minWidth: CGFloat = 460

    @Bindable var model: FeedbackModel
    var close: () -> Void
    @State private var choosingFile = false
    @State private var showPreview = true

    public init(model: FeedbackModel, close: @escaping () -> Void) {
        self.model = model
        self.close = close
    }

    public var body: some View {
        Group {
            if model.phase == .sent { sent } else { form }
        }
        .padding(20)
        .frame(minWidth: Self.minWidth, idealWidth: 500, alignment: .topLeading)
        .task {
            await model.refreshFacts()
            model.findCrash()   // on showing only, never inside Send
        }
    }

    private var sent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Thanks. Your report reached us.").font(.headline)
            HStack {
                Button("Send Another") { model.startAnother() }
                Spacer()
                Button("Close") { model.startAnother(); close() }
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var editable: Bool { model.phase != .sending }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
          // Fields lock while sending; the buttons do not, so Cancel can stop the send (review M8).
          VStack(alignment: .leading, spacing: 12) {
            field("What happened?", text: $model.what, height: 90)
            field("What did you expect?", text: $model.expected, height: 60)
            screenshotRow
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Include Farnsworth's log",
                       isOn: Binding(get: { model.includeLogs },
                                     set: { on in Task { await model.setIncludeLogs(on) } }))
                Text("Farnsworth's own lines from since it was last opened (at most the last hour), with anything private left out.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Only when there is one (2026-11-11): Farnsworth's newest crash report not yet sent.
            if let crash = model.crash {
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Include the crash report from \(crash.date.formatted(date: .abbreviated, time: .shortened))",
                           isOn: $model.includeCrash)
                    Text("Where Farnsworth stopped when it quit unexpectedly. It holds none of your mail.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Toggle("You may contact me about this", isOn: $model.mayContact)
            if model.mayContact {
                TextField("Your email address", text: $model.contact)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.emailAddress)
            }
            DisclosureGroup("What will be sent", isExpanded: $showPreview) {
                ScrollView {
                    Text(model.preview)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(8)
                }
                .frame(height: 150)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            }
          }
          .disabled(!editable)
            if model.tooLong {
                Text("Keep each answer under 5,000 characters.")
                    .font(.caption).foregroundStyle(.red)
            }
            if let message = model.failureMessage {
                Text(message)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                // While sending, Cancel stops the request and keeps the form; otherwise it empties and closes.
                Button("Cancel") {
                    if model.phase == .sending { model.cancelSend() } else { model.discard(); close() }
                }
                .keyboardShortcut(.cancelAction)
                // ⌘Return, never a bare Return: Return types a new line in the text boxes, and a
                // reflexive Return must not send (the GRE-575 ruling).
                Button { model.beginSend() } label: {
                    if model.phase == .sending {
                        HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Sending…") }
                    } else {
                        Text(model.failureMessage == nil ? "Send" : "Try Again")
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canSend)
            }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.png, .jpeg]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            model.attachFile(url)
        }
    }

    private func field(_ title: String, text: Binding<String>, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextEditor(text: text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: height)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                .accessibilityLabel(title)
        }
    }

    private var screenshotRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Screenshot")
                if let attached = model.screenshot {
                    if let image = NSImage(data: attached.shot.data) {
                        Image(nsImage: image).resizable().scaledToFit().frame(width: 40, height: 28)
                    }
                    Text(attached.name).lineLimit(1).truncationMode(.middle)
                    Button("Remove") { model.removeScreenshot() }
                } else {
                    Button("Choose…") { choosingFile = true }
                }
                Spacer(minLength: 0)
            }
            if let error = model.screenshotError {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            Text("A screenshot can show your mail. Crop it first if it does.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
