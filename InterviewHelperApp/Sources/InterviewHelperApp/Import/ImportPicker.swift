import AppKit
import Foundation
import UniformTypeIdentifiers

enum MarkdownFileAdmission {
    static func isAllowedMarkdownURL(_ url: URL) -> Bool {
        guard url.isFileURL else {
            return false
        }
        return url.pathExtension.lowercased() == "md"
    }
}

@MainActor
protocol ImportPicker: AnyObject {
    func chooseMarkdown() async -> URL?
    func chooseCLI() async -> URL?
}

@MainActor
final class AppImportPicker: ImportPicker {
    init() {}

    func chooseMarkdown() async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Import Notes Markdown"
        panel.message = ImportDisclosure.message
        panel.prompt = "Import"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.resolvesAliases = true
        panel.allowedContentTypes = markdownContentTypes()

        guard let selected = await presentPanel(panel),
              MarkdownFileAdmission.isAllowedMarkdownURL(selected) else {
            return nil
        }
        return selected
    }

    func chooseCLI() async -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose agy CLI Executable"
        panel.message = "Select the official agy executable installed on this Mac."
        panel.prompt = "Choose"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.resolvesAliases = true
        panel.showsHiddenFiles = false

        return await presentPanel(panel)
    }

    private func presentPanel(_ panel: NSOpenPanel) async -> URL? {
        NSApp.activate(ignoringOtherApps: true)
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            panel.begin { modalResponse in
                continuation.resume(returning: modalResponse)
            }
        }
        guard response == .OK, panel.urls.count == 1, let url = panel.urls.first else {
            return nil
        }
        return url
    }

    private func markdownContentTypes() -> [UTType] {
        if let markdown = UTType(filenameExtension: "md") {
            return [markdown]
        }
        if let fallback = UTType(tag: "md", tagClass: .filenameExtension, conformingTo: .plainText) {
            return [fallback]
        }
        return []
    }
}
