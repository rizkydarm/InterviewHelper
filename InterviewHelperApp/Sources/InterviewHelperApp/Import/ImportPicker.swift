import AppKit
import Foundation
import UniformTypeIdentifiers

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

        return await presentPanel(panel)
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
        guard response == .OK else {
            return nil
        }
        return panel.url
    }

    private func markdownContentTypes() -> [UTType] {
        var types: [UTType] = []
        if let markdown = UTType(filenameExtension: "md") {
            types.append(markdown)
        }
        if !types.contains(.plainText) {
            types.append(.plainText)
        }
        return types
    }
}
