import Foundation
import MouthtypeTestSupport
import Testing
import MouthtypeCore
@testable import MouthtypeMac

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    func hit() { lock.lock(); value += 1; lock.unlock() }
}

@MainActor @Suite struct AchievementModelTests {
    private let zone = TimeZone(secondsFromGMT: 0)!
    private let now = Date(timeIntervalSince1970: 1_792_300_000)

    private func isolated() -> UserDefaults {
        let name = TestDefaults.name("mouthtype-achievement-model")
        let defaults = TestDefaults.suite(name)!
        return defaults
    }

    private func snapshot(words: Int = 1_200, takes: Int = 4) -> StatsSnapshot {
        StatsSnapshot(
            report: StatsReport(
                wordsToday: 0, wordsThisWeek: 0, wordsAllTime: words, dictationCount: takes, averageWPM: nil, bestWPM: nil,
                currentStreakDays: 0, longestStreakDays: 1, biggestDay: nil, longestDictation: nil, minutesSaved: 0, typingWPM: 40,
                firstDay: "2026-10-01"),
            records: ArcadeRecords(), daily: [])
    }

    private func refresh(_ model: AchievementModel, _ snapshot: StatsSnapshot, counter: CallCounter, revision: Int = 0) async {
        await model.refresh(snapshot: snapshot, now: now, timeZone: zone, revision: revision) { _ in
            counter.hit()
            return AchievementExtras(days: [.init(day: "2026-10-01", takes: 4, words: 1_200)])
        }
    }

    @Test func refreshEarnsRecordsAndStaysIdempotent() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(), counter: counter)
        #expect(model.entries.count == AchievementCatalog.all.count)
        #expect(model.entries.first { $0.id == "four_figures" }?.state == .earned(day: "2026-10-01"))
        // The first run is the backfill: nothing is new.
        #expect(model.entries.allSatisfy { !$0.isNew })
        let stored = AchievementStore(defaults: defaults).earned
        await refresh(model, snapshot(), counter: counter)
        #expect(AchievementStore(defaults: defaults).earned == stored)
        // Same take count, same counters: the second read is skipped.
        #expect(counter.count == 1)
    }

    @Test func extrasAreReReadWhenTheTakeCountOrACounterChanges() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(takes: 4), counter: counter)
        await refresh(model, snapshot(takes: 4), counter: counter)
        #expect(counter.count == 1)
        await refresh(model, snapshot(takes: 5), counter: counter)
        #expect(counter.count == 2)
        AchievementStore(defaults: defaults).increment(.voiceEdits, day: "2026-10-01")
        await refresh(model, snapshot(takes: 5), counter: counter)
        #expect(counter.count == 3)
        AchievementStore(defaults: defaults).increment(.transforms, day: "2026-10-01")
        await refresh(model, snapshot(takes: 5), counter: counter)
        #expect(counter.count == 4)
        // Switching off and on drops the cache.
        model.setEnabled(false)
        model.setEnabled(true)
        await refresh(model, snapshot(takes: 5), counter: counter)
        #expect(counter.count == 5)
    }

    @Test func aStoreWriteWithTheSameTakeCountInvalidatesTheCache() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(), counter: counter, revision: 3)
        await refresh(model, snapshot(), counter: counter, revision: 3)
        #expect(counter.count == 1)
        await refresh(model, snapshot(), counter: counter, revision: 4)
        #expect(counter.count == 2)
    }

    @Test func aCachedReadStillPicksUpTheCurrentCounters() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(), counter: counter)
        let store = AchievementStore(defaults: defaults)
        #expect(store.counters.voiceEdits == 0)
        store.increment(.voiceEdits, day: "2026-10-01")
        await refresh(model, snapshot(), counter: counter)
        #expect(model.entries.first { $0.id == "four_figures" }?.state == .earned(day: "2026-10-01"))
    }

    @Test func expandingThenCollapsingClearsNewWithoutLeavingTheScreen() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(words: 0, takes: 0), counter: counter)
        await refresh(model, snapshot(), counter: counter)
        model.setShelfHidden(true)
        #expect(model.hasNew)
        model.setShelfHidden(false)
        #expect(!AchievementStore(defaults: defaults).seen.contains("four_figures"), "expanding alone shows nothing")
        model.shelfShown()
        // Seen once on screen, and the tiles still wear NEW while they are there.
        #expect(AchievementStore(defaults: defaults).seen.contains("four_figures"))
        #expect(model.hasNew)
        model.setShelfHidden(true)
        #expect(!model.hasNew)
        model.shelfSeen()
        #expect(!model.hasNew)
    }

    @Test func shelfShownOnAnExpandedShelfRecordsSeenAndAHiddenOneDoesNot() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(words: 0, takes: 0), counter: counter)
        await refresh(model, snapshot(), counter: counter)
        model.setShelfHidden(true)
        model.shelfShown()
        #expect(!AchievementStore(defaults: defaults).seen.contains("four_figures"))
        model.setShelfHidden(false)
        model.shelfShown()
        #expect(AchievementStore(defaults: defaults).seen.contains("four_figures") && model.hasNew)
    }

    @Test func newStaysOnACollapsedShelfUntilSeenExpanded() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(words: 0, takes: 0), counter: counter)
        await refresh(model, snapshot(), counter: counter)
        #expect(model.hasNew)
        model.setShelfHidden(true)
        model.shelfSeen()
        #expect(model.hasNew)
        #expect(!AchievementStore(defaults: defaults).seen.contains("four_figures"))
        model.setShelfHidden(false)
        model.shelfSeen()
        #expect(!model.hasNew)
        #expect(AchievementStore(defaults: defaults).seen.contains("four_figures"))
    }

    @Test func switchedOffMeansNoWorkAndNoShelf() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(), counter: counter)
        #expect(!model.entries.isEmpty)
        model.setEnabled(false)
        #expect(model.entries.isEmpty && !model.isEnabled)
        await refresh(model, snapshot(), counter: counter)
        #expect(counter.count == 1 && model.entries.isEmpty)
        // Nothing earned is taken back by switching off and on.
        model.setEnabled(true)
        await refresh(model, snapshot(words: 0, takes: 0), counter: counter)
        #expect(model.entries.first { $0.id == "four_figures" }?.state == .earned(day: "2026-10-01"))
        #expect(AchievementModel(defaults: defaults).isEnabled)
    }

    @Test func aFreshModelOnDefaultsThatSaidOffStaysOff() async {
        let defaults = isolated()
        AchievementStore(defaults: defaults).setEnabled(false)
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(), counter: counter)
        #expect(!model.isEnabled && counter.count == 0 && model.entries.isEmpty)
    }

    @Test func theHideChoicePersists() {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        #expect(!model.isShelfHidden)
        model.setShelfHidden(true)
        #expect(AchievementModel(defaults: defaults).isShelfHidden)
    }

    @Test func earnsAfterTheBackfillAreNewUntilTheShelfLeavesTheScreen() async {
        let defaults = isolated()
        let model = AchievementModel(defaults: defaults)
        let counter = CallCounter()
        await refresh(model, snapshot(words: 0, takes: 0), counter: counter)
        await refresh(model, snapshot(), counter: counter)
        #expect(model.entries.first { $0.id == "four_figures" }?.isNew == true)
        model.shelfSeen()
        #expect(model.entries.allSatisfy { !$0.isNew })
        #expect(AchievementStore(defaults: defaults).seen.contains("four_figures"))
    }

    // MARK: Tiles

    @Test func tileLabelsGiveNameTierCopyAndDateOrProgress() {
        let earned = AchievementShelfEntry(
            id: "four_figures", tier: .bronze, name: "Four Figures", copy: "1,000 words and your keyboard didn't feel a thing.",
            state: .earned(day: "2026-10-12"), isApproximate: false, isNew: false)
        #expect(
            AchievementTile.accessibilityLabel(AchievementTrophy(level: earned), today: "2026-11-02")
                == "Four Figures, bronze, earned oct 12. 1,000 words and your keyboard didn't feel a thing.")
        var before = earned
        before.isApproximate = true
        before.state = .earned(day: nil)
        before.isNew = true
        #expect(AchievementTile.accessibilityLabel(AchievementTrophy(level: before), today: "2026-11-02").hasPrefix("Four Figures, bronze, earned before trophies, new."))
        let locked = AchievementShelfEntry(
            id: "five_figures", tier: .silver, name: "Five Figures", copy: "x",
            state: .locked(AchievementProgress(current: 7_420, target: 10_000, line: "7,420 of 10,000 words")), isApproximate: false, isNew: false)
        #expect(AchievementTile.accessibilityLabel(AchievementTrophy(level: locked), today: "2026-11-02") == "Five Figures, silver, locked. 7,420 of 10,000 words")
        var hidden = locked
        hidden.state = .hidden
        let label = AchievementTile.accessibilityLabel(AchievementTrophy(level: hidden), today: "2026-11-02")
        #expect(label == "Hidden trophy, locked. Keep talking." && !label.contains("Five"))
        // The level is in the words, and a trophy with a level under way says what's next.
        let climbing = AchievementTrophy(level: earned, next: locked)
        #expect(AchievementTile.levelText(earned, today: "2026-11-02") == "Bronze · Oct 12")
        #expect(AchievementTile.levelText(before, today: "2026-11-02") == "Bronze")
        #expect(AchievementTile.nextLine(climbing) == "7,420 of 10,000 words")
        #expect(
            AchievementTile.accessibilityLabel(climbing, today: "2026-11-02").hasSuffix(" Next, Five Figures: 7,420 of 10,000 words"))
    }

    @Test func tilesFlowIntoAsManyColumnsAsFit() {
        // Six columns across the 800 pt page, fewer as it narrows.
        #expect(AchievementFlow.columns(for: 800) == 6)
        #expect(AchievementFlow.columns(for: 1_200) == 6)
        #expect(AchievementFlow.columns(for: 700) == 5)
        #expect(AchievementFlow.columns(for: 300) == 2)
        #expect(AchievementFlow.columns(for: 0) == 1)
    }
}

@Suite struct TrophyArtTests {
    @Test func everyGridIsWholeAndEveryCharacterHasAColor() throws {
        let metal = try #require(TrophyIcons.tiers["gold"]).keys
        for tier in AchievementTier.allCases where tier != .full { #expect(Set(TrophyIcons.tiers[tier.rawValue]!.keys) == Set(metal)) }
        for (name, icon) in TrophyIcons.icons {
            var grids: [([String], Set<Character>)] = [(icon.full, Set(icon.palette.keys)), (icon.locked, ["f", "d"])]
            if let rows = icon.metal { grids.append((rows, Set(metal))) }
            for (rows, colors) in grids {
                #expect(rows.count == 24 && rows.allSatisfy { $0.count == 24 }, "\(name)")
                #expect(Set(rows.joined()).subtracting(colors.union([".", "z"])).isEmpty, "\(name)")
            }
        }
    }

    @Test func everyTrophyHasArtAndTheLeveledOnesHaveMetal() throws {
        for definition in AchievementCatalog.all {
            let icon = try #require(AchievementSprites.icon(for: definition.id), "\(definition.id)")
            let levels = AchievementCatalog.all.filter { $0.trophy == definition.trophy }.count
            #expect((icon.metal != nil) == (levels > 1), "\(definition.id)")
        }
        #expect(AchievementSprites.icon(for: AchievementSprites.hiddenID) != nil)
        #expect(Set(AchievementSprites.iconKeys.values) == Set(TrophyIcons.icons.keys))
    }

    @Test func theLevelColoursTheIconAndTheRimIsDarkModeOnly() throws {
        let icon = try #require(AchievementSprites.icon(for: "four_figures"))
        #expect(AchievementSprites.icon(for: "seven_figures")?.full == icon.full)
        for dark in [false, true] {
            let faces = AchievementTier.allCases.map { TrophyArt.canvas(spriteID: "four_figures", face: .earned($0), dark: dark) }
            let locked = TrophyArt.canvas(spriteID: "four_figures", face: .locked, dark: dark)
            #expect((faces + [locked]).allSatisfy { $0.width == 24 && $0.height == 24 && $0.image != nil })
            #expect(Set((faces + [locked]).map(\.bytes)).count == 5)
            // Nothing under the icon: only the grid's own pixels are painted, and the rim only in dark.
            for (face, rows) in [(faces[0], try #require(icon.metal)), (faces[3], icon.full), (locked, icon.locked)] {
                for (y, row) in rows.enumerated() {
                    for (x, character) in row.enumerated() {
                        let clear = character == "." || (character == "z" && !dark)
                        #expect((face.pixel(x, y) == nil) == clear, "\(x),\(y)")
                    }
                }
            }
        }
        let hidden = TrophyArt.canvas(spriteID: "night_owl", face: .hidden, dark: false)
        #expect(hidden.bytes == TrophyArt.canvas(spriteID: "filibuster", face: .hidden, dark: false).bytes)
        #expect(hidden.bytes != TrophyArt.canvas(spriteID: "night_owl", face: .locked, dark: false).bytes)
    }

    @Test func pixelBytesArePremultipliedRGBA() {
        var canvas = PixelCanvas(width: 2, height: 1)
        canvas.paint(0, 0, PixelColor(hex: 0xFFFFFF, alpha: 0.5))
        #expect(canvas.bytes == [128, 128, 128, 128, 0, 0, 0, 0])
        canvas.paint(0, 0, PixelColor(hex: 0x000000, alpha: 1))
        #expect(canvas.bytes[0] == 0 && canvas.bytes[3] == 255)
    }
}
