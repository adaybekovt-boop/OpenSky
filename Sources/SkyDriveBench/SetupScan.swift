import AppKit
import Foundation
import SkyDriveCore

/// `SkyDriveBench setup-scan [--out DIR] [--menus]` — builds the app-specific part of the library on this Mac.
enum SetupScan {
    static func run(args: [String]) async {
        func arg(_ f: String) -> String? { if let i = args.firstIndex(of: f), i + 1 < args.count { return args[i + 1] }; return nil }
        let catalog = AppScanner().scan()
        let builder = SetupLibraryBuilder(catalog: catalog, menuSource: args.contains("--menus") ? AXMenuIndexSource() : nil)
        let started = Date()
        let lib = await builder.build()
        let ms = Date().timeIntervalSince(started) * 1000
        let r = lib.report
        print("Приложений: \(r.appsScanned) · со схемами URL: \(r.appsWithSchemes) · со словарём скриптов: \(r.appsWithDictionary) (прочитано \(r.dictionariesParsed))")
        print("Сгенерировано команд: \(r.totalCommands) = создать в приложении \(r.makeCommands) + ссылки приложений \(r.deeplinkCommands) + пункты меню \(r.menuCommands)")
        print("Меню: \(r.menuStatus) · пунктов \(r.menuItemsIndexed)")
        print(String(format: "Время: %.0f мс", ms))
        for n in r.notes { print("  · \(n)") }
        for (bundle, cmds) in lib.files.sorted(by: { $0.key < $1.key }) { print("  \(bundle): " + cmds.map(\.id).joined(separator: ", ")) }
        if let out = arg("--out") {
            do { let dir = try builder.write(lib, supportDirectory: URL(fileURLWithPath: out)); print("Записано: \(dir.path)") } catch { print("Не записалось: \(error)") }
        } else if args.contains("--write") {
            do { let dir = try builder.write(lib); print("Записано: \(dir.path)") } catch { print("Не записалось: \(error)") }
        }
    }
}
