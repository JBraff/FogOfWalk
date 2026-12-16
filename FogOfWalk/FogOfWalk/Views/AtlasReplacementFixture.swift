#if DEBUG
import CoreData
import SwiftUI

/// The production stats sheet over two fictional cells in memory, in Alder and Cedar, with a
/// Settings tab that replaces them, so XCUITest can check the Atlas after a replacement.
/// Never compiled into Release builds.
struct AtlasReplacementFixture: View {
    static func isRequested(arguments: [String]) -> Bool {
        arguments.contains("-atlas-replacement-fixture")
    }

    /// Built once: SwiftUI may rebuild this view, and a second loaded model would make
    /// `VisitedCell`'s entity ambiguous.
    private static let store: ExplorationStore = {
        let container = NSPersistentContainer(name: "FogOfWalk")
        let desc = NSPersistentStoreDescription()
        desc.type = NSInMemoryStoreType
        container.persistentStoreDescriptions = [desc]
        container.loadPersistentStores { _, error in precondition(error == nil) }
        insertCell(locality: "Alder", x: 0, into: container.viewContext)
        insertCell(locality: "Cedar", x: 1, into: container.viewContext)
        let store = ExplorationStore(container: container)
        store.configure()
        return store
    }()
    private static let landmarkStore = LandmarkStore(container: store.container, defaults: nil)

    var body: some View {
        DiscoveryStatsView(onNavigate: { _ in }) {
            NavigationStack {
                Form {
                    Button("Replace With Fictional History") { Self.replaceHistory() }
                }
                .navigationTitle("Settings")
            }
        }
        .environment(Self.store)
        .environment(Self.landmarkStore)
    }

    /// Swaps Alder's cell for one in another town at the same count, as a backup replacement can.
    private static func replaceHistory() {
        let context = store.container.viewContext
        for cell in (try? context.fetch(VisitedCell.fetchRequest())) ?? [] {
            context.delete(cell)
        }
        insertCell(locality: "Birch", x: 0, into: context)
        insertCell(locality: "Cedar", x: 1, into: context)
        store.reloadAfterReplacement()
    }

    /// Saves loudly: a failed save would let the test check a state the app never reaches.
    private static func insertCell(locality: String, x: Int32, into context: NSManagedObjectContext) {
        let cell = VisitedCell(entity: NSEntityDescription.entity(forEntityName: "VisitedCell", in: context)!,
                               insertInto: context)
        cell.cellX = x
        cell.cellSizeMeters = kCellSizeMeters
        cell.firstVisited = Date()
        cell.lastVisited = Date()
        cell.daysVisited = 1
        cell.locality = locality
        try! context.save()
    }
}
#endif
