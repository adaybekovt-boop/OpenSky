import Foundation
import Testing
@testable import SkyDriveCore

private struct FakeMenu: MenuIndexSource {
    let entries: [String: [MenuEntry]]
    func menuEntries(bundleID: String) async -> [MenuEntry]? { entries[bundleID] }
}

/// A throw-away `.app` folder with an Info.plist and a dictionary, so the builder reads real files.
private func makeFakeApp(root: URL, name: String, bundle: String, sdef: String?, schemes: [String]) throws -> AppEntry {
    let app = root.appendingPathComponent("\(name).app", isDirectory: true)
    let res = app.appendingPathComponent("Contents/Resources", isDirectory: true)
    try FileManager.default.createDirectory(at: res, withIntermediateDirectories: true)
    var plist: [String: Any] = ["CFBundleIdentifier": bundle, "CFBundleName": name]
    if sdef != nil { plist["OSAScriptingDefinition"] = "\(name).sdef"; plist["NSAppleScriptEnabled"] = true }
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
    if let sdef { try sdef.write(to: res.appendingPathComponent("\(name).sdef"), atomically: true, encoding: .utf8) }
    return AppEntry(bundleID: bundle, englishName: name, localizedName: name, aliases: [name],
                    appURL: app, urlSchemes: schemes, hasScriptingDictionary: sdef != nil)
}

private let notesSdef = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE dictionary SYSTEM "file://localhost/System/Library/DTDs/sdef.dtd">
<dictionary title="Notes Terminology">
  <xi:include href="file:///System/Library/ScriptingDefinitions/CocoaStandard.sdef" xpointer="xpointer(/dictionary/suite)"/>
  <suite name="Notes Suite" code="Note">
    <class name="note" code="cnot" plural="notes"><property name="name" code="pnam" type="text"/></class>
    <class name="folder" code="cfol" plural="folders"/>
    <class name="account" code="cact"/>
    <command name="show" code="coresho"/>
  </suite>
</dictionary>
"""

@Suite("Setup: library from installed apps")
struct SetupGenerationTests {
    @Test("the dictionary reader finds classes, commands and the standard suite")
    func sdefParsing() throws {
        let s = try #require(SdefReader.parse(data: Data(notesSdef.utf8)))
        #expect(s.hasClass("note") && s.hasClass("folder") && !s.hasClass("document"))
        #expect(s.commands.contains("show"))
        #expect(s.includesCocoaStandard && s.canMake)
        #expect(s.suites == ["Notes Suite"])
    }

    @Test("dictionaries, URL schemes and menu items turn into commands that match phrases")
    func builderEndToEnd() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sd-setup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = try makeFakeApp(root: root, name: "Notes", bundle: "com.apple.Notes", sdef: notesSdef, schemes: ["notes"])
        let spotify = try makeFakeApp(root: root, name: "Spotify", bundle: "com.spotify.client", sdef: nil, schemes: ["spotify"])
        // declares no scheme ⇒ its deep link must not be generated
        let things = try makeFakeApp(root: root, name: "Things3", bundle: "com.culturedcode.ThingsMac", sdef: nil, schemes: [])
        let catalog = AppCatalog(entries: [notes, spotify, things])

        let menu = FakeMenu(entries: ["com.apple.Notes": [
            MenuEntry(path: ["Файл", "Новая папка"]), MenuEntry(path: ["Файл", "Закрепить заметку"]), MenuEntry(path: ["Правка", "Отменить"]),
        ]])
        let builder = SetupLibraryBuilder(catalog: catalog, deeplinks: SetupLibraryBuilder.loadDeeplinks(), menuSource: menu)
        let lib = await builder.build()

        let r = lib.report
        #expect(r.dictionariesParsed == 1)
        #expect(r.makeCommands == 2)               // note + folder (account is not in the spoken table)
        #expect(r.deeplinkCommands == 1)           // spotify only; things declares no scheme
        #expect(r.menuCommands == 1 && r.menuItemsIndexed == 3)
        #expect(lib.commands.allSatisfy { $0.needsApp != nil && $0.origin == "generated" })

        // the generated commands work through the normal library path
        let library = CommandLibrary(commands: lib.commands, tables: .empty, knownOps: OpRegistry.allKnownOps)
        #expect(library.issues.isEmpty, "\(library.issues)")
        let make = try #require(library.match("создай новую заметку в Notes", catalog: catalog))
        #expect(make.command.id == "gen.com.apple.Notes.make.note")
        let step = try #require(library.plan(for: make, inputText: "x", catalog: catalog).steps.first)
        guard case .op(let call) = step.action else { Issue.record("expected an op"); return }
        #expect(call.name == "app.make" && call.args["class"] == "note")

        let search = try #require(library.match("найди в спотифае Daft Punk", catalog: catalog))
        #expect(search.command.id == "gen.spotify.search")
        let plan = library.plan(for: search, inputText: "x", catalog: catalog)
        guard case .openURL(let url, let inApp) = plan.steps[0].action else { Issue.record("expected openURL"); return }
        #expect(url.absoluteString == "spotify:search:Daft%20Punk" && inApp?.bundleID == "com.spotify.client")

        let click = try #require(library.match("в Notes нажми закрепить заметку", catalog: catalog))
        #expect(click.command.id == "gen.com.apple.Notes.menu")
    }

    @Test("without Accessibility the menu part reports why it is empty")
    func menuUnavailable() async {
        let b = SetupLibraryBuilder(catalog: AppCatalog(entries: []), deeplinks: [], menuSource: FakeMenu(entries: [:]))
        let lib = await b.build()
        #expect(lib.report.menuCommands == 0)
        #expect(lib.report.menuStatus.contains("нет доступа"))
    }

    @Test("files land in the support folder and the library loads them as generated")
    func writeAndLoad() async throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("sd-support-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        let root = support.appendingPathComponent("apps")
        let notes = try makeFakeApp(root: root, name: "Notes", bundle: "com.apple.Notes", sdef: notesSdef, schemes: [])
        let b = SetupLibraryBuilder(catalog: AppCatalog(entries: [notes]), deeplinks: [])
        let lib = await b.build()
        let gen = try b.write(lib, supportDirectory: support)
        let files = try FileManager.default.contentsOfDirectory(atPath: gen.path)
        #expect(files == ["com.apple.Notes.json"])
        let knowledge = try Data(contentsOf: support.appendingPathComponent("cache/app-knowledge.json"))
        #expect(String(decoding: knowledge, as: UTF8.self).contains("note"))
        let decoded = try JSONDecoder().decode(CommandFile.self, from: Data(contentsOf: gen.appendingPathComponent("com.apple.Notes.json")))
        #expect(decoded.commands.count == 2)
    }
}
