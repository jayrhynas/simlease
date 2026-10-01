import AppKit
import SwiftUI
import SimLeaseCore

@main
struct SimLeaseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var board = LeaseBoard()
    @StateObject private var loginItem = LoginItem()

    var body: some Scene {
        MenuBarExtra {
            Text(board.rows.isEmpty ? "Leased — none" : "Leased (\(board.rows.count))")
            ForEach(board.rows) { row in
                Menu {
                    Button("Focus window") { board.focus(row) }
                    Button("Release lease") { board.release(row) }
                    Button("Copy UDID") { copy(row.id) }
                } label: {
                    Text(rowTitle(row))
                }
            }
            Divider()
            if board.free.isEmpty {
                Text("Available — none (the next claim creates one)")
            } else if board.free.count <= SimLeaseApp.inlineFreeLimit {
                Text("Available (\(board.free.count))")
                freeRows
            } else {
                // A Mac with every device type installed would flood the menu.
                Menu { freeRows } label: { Text("Available (\(board.free.count))") }
            }
            Divider()
            Button("Run GC") { board.runGC() }
            Button("Refresh") { board.refresh() }
            Divider()
            Toggle("Launch at Login", isOn: Binding(
                get: { loginItem.isEnabled },
                set: { loginItem.setEnabled($0) }
            ))
            .onAppear { loginItem.refresh() }
            Divider()
            Button("Quit SimLease") { NSApplication.shared.terminate(nil) }
        } label: {
            Image(systemName: "iphone.gen3")
        }
    }

    /// Free devices list inline up to here, then collapse into one submenu.
    static let inlineFreeLimit = 5

    @ViewBuilder var freeRows: some View {
        ForEach(Array(board.free.enumerated()), id: \.element.id) { index, row in
            Menu {
                if row.booted {
                    Button("Focus window") { board.focus(row) }
                    Button("Shut down") { board.shutdown(row) }
                } else {
                    Button("Boot") { board.boot(row) }
                }
                Button("Copy UDID") { copy(row.id) }
            } label: {
                Text(freeTitle(row, next: index == 0))
            }
        }
    }

    func rowTitle(_ row: BoardRow) -> String {
        let dot = row.booted ? "🟢" : "⚪️"
        let expired = row.expired ? " (expired)" : ""
        return "\(dot) \(row.lease.label) — \(row.lease.originalName)\(expired) · \(row.lease.agent)"
    }

    func freeTitle(_ row: FreeRow, next: Bool) -> String {
        let dot = row.booted ? "🟢" : "⚪️"
        let marker = next ? "  ← next claim" : ""
        return "\(dot) \(row.name) · \(row.runtime)\(marker)"
    }

    func copy(_ udid: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(udid, forType: .string)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}
