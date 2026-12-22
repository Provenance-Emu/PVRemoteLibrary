// Run with check-unmapped-system.sh against the macOS slices of the built frameworks.
import PVRemoteLibrary

let remote = LibraryGame(source: .local, sourceGameID: "unmapped", title: "Unknown platform", system: nil, platformName: "Unknown")
let catalogue = SourceCatalogue(source: .local, games: [remote], isReachable: true)
let rows = CombinedLibrary.merge(local: [], catalogues: [catalogue])
let sections = CombinedLibrary.sections(rows)
precondition(sections.count == 1)
precondition(sections[0].system == nil)
precondition(sections[0].games.map(\.id) == [remote.id])
