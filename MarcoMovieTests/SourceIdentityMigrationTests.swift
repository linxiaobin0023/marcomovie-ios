import XCTest
@testable import MarcoMovie

/// 存量源重复 UUID / 同 siteKey 变体回归（2026-12-27 真机
/// 花卷|4K 无法选中）：上一批只修新导入合并 + 切换列表按 id
/// 去重藏行，存量 store.json 里的重复 id 没迁移，第二行被藏、
/// setCurrentSource(id:) 选到首行、reconcile 切回首个就绪源。
final class SourceIdentityMigrationTests: XCTestCase {

    private func deterministicUUIDs() -> () -> UUID {
        var counter = 0
        return {
            counter += 1
            return UUID(uuidString: String(
                format: "00000000-0000-0000-0000-%012d", counter))!
        }
    }

    /// 当前源指向重复组、首行不就绪、第二行（花卷4K）就绪：
    /// 就绪行保留原 UUID，当前源不被切回无关的首个就绪源。
    func testMigrationKeepsReadyDuplicateAsCurrent() {
        let dupId = UUID()
        let sub = UUID()
        let other = SourceConfig(name: "其它源", kind: .httpCms,
                                 api: "https://example.invalid/other")
        let pending = SourceConfig(id: dupId, name: "花卷", kind: .cspJar,
                                   api: "csp_HuaJuan", siteKey: "huajuan",
                                   subscriptionId: sub, enginePending: true)
        let huajuan4K = SourceConfig(id: dupId, name: "花卷4K", kind: .cspJar,
                                     api: "csp_HuaJuan4K", siteKey: "huajuan",
                                     subscriptionId: sub)
        let result = SourceIdentityMigration.normalize(
            sources: [other, pending, huajuan4K], currentId: dupId,
            makeUUID: deterministicUUIDs())
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.reassignedCount, 1)
        XCTAssertEqual(Set(result.sources.map(\.id)).count, 3)
        XCTAssertEqual(result.currentId, dupId)
        XCTAssertEqual(result.sources[2].id, dupId, "就绪的花卷4K 应保留原 UUID")
        XCTAssertNotEqual(result.sources[1].id, dupId)
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: result.sources,
                                        currentId: result.currentId)?.name,
            "花卷4K", "选中后不得被 reconcile 切回其它源")
    }

    /// 当前源不在重复组：首行保留原 id（收藏/历史引用不变），
    /// 第二行换新 id 且仍出现在切换候选里可点选。
    func testMigrationNonCurrentDuplicateKeepsFirstAndExposesSecond() {
        let dupId = UUID()
        let sub = UUID()
        let current = SourceConfig(name: "当前源", kind: .httpCms,
                                   api: "https://example.invalid/current")
        let first = SourceConfig(id: dupId, name: "花卷", kind: .cspJar,
                                 api: "csp_HuaJuan", siteKey: "huajuan",
                                 subscriptionId: sub)
        let second = SourceConfig(id: dupId, name: "花卷4K", kind: .cspJar,
                                  api: "csp_HuaJuan4K", siteKey: "huajuan",
                                  subscriptionId: sub)
        let result = SourceIdentityMigration.normalize(
            sources: [current, first, second], currentId: current.id,
            makeUUID: deterministicUUIDs())
        XCTAssertEqual(result.sources[1].id, dupId)
        XCTAssertNotEqual(result.sources[2].id, dupId)
        XCTAssertEqual(result.currentId, current.id)

        // 点选花卷4K：候选含该行，设为当前后 resolve 就是它。
        let candidates = SourceSwitcherPolicy.candidates(
            sources: result.sources, query: "花卷")
        XCTAssertEqual(candidates.map(\.name), ["花卷", "花卷4K"])
        let picked = candidates.first { $0.name == "花卷4K" }!
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: result.sources,
                                        currentId: picked.id)?.name,
            "花卷4K")
        // 迁移幂等：再跑一遍不改 id，选中保持。
        let again = SourceIdentityMigration.normalize(
            sources: result.sources, currentId: picked.id,
            makeUUID: deterministicUUIDs())
        XCTAssertFalse(again.changed)
        XCTAssertEqual(again.sources.map(\.id), result.sources.map(\.id))
    }

    /// 点选确切行（preferredIndex）：首行也就绪时，被点行保留
    /// 原 id、首行重分配，选中不被同 id 首行冒充。
    func testMigrationPreferredIndexKeepsTappedRow() {
        let dupId = UUID()
        let first = SourceConfig(id: dupId, name: "花卷", kind: .cspJar,
                                 api: "csp_HuaJuan", siteKey: "huajuan")
        let tapped = SourceConfig(id: dupId, name: "花卷4K", kind: .cspJar,
                                  api: "csp_HuaJuan4K", siteKey: "huajuan")
        XCTAssertTrue(SourceIdentityMigration.isSameEntry(tapped, tapped))
        XCTAssertFalse(SourceIdentityMigration.isSameEntry(first, tapped))
        let result = SourceIdentityMigration.normalize(
            sources: [first, tapped], currentId: dupId, preferredIndex: 1,
            makeUUID: deterministicUUIDs())
        XCTAssertEqual(result.sources[1].id, dupId)
        XCTAssertNotEqual(result.sources[0].id, dupId)
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: result.sources,
                                        currentId: dupId)?.name,
            "花卷4K")
    }

    func testMigrationNoDuplicatesUnchanged() {
        let a = SourceConfig(name: "甲", kind: .httpCms,
                             api: "https://example.invalid/a")
        let b = SourceConfig(name: "乙", kind: .httpCms,
                             api: "https://example.invalid/b")
        let result = SourceIdentityMigration.normalize(
            sources: [a, b], currentId: b.id, makeUUID: deterministicUUIDs())
        XCTAssertFalse(result.changed)
        XCTAssertEqual(result.sources.map(\.id), [a.id, b.id])
        XCTAssertEqual(result.currentId, b.id)
    }

    /// 全链：存量重复 id 迁移 → 点选花卷4K → 订阅刷新（同
    /// siteKey 两变体）后仍是花卷4K 且 id 不变、enabled 保留。
    func testPickHuajuanVariantSurvivesSubscriptionRefresh() {
        let dupId = UUID()
        let sub = UUID()
        var storedFirst = SourceConfig(id: dupId, name: "花卷", kind: .cspJar,
                                       api: "csp_HuaJuan", siteKey: "huajuan",
                                       subscriptionId: sub)
        storedFirst.enabled = false
        let stored4K = SourceConfig(id: dupId, name: "花卷4K", kind: .cspJar,
                                    api: "csp_HuaJuan4K", siteKey: "huajuan",
                                    subscriptionId: sub)
        let migrated = SourceIdentityMigration.normalize(
            sources: [storedFirst, stored4K], currentId: nil,
            makeUUID: deterministicUUIDs()).sources
        let picked = migrated.first { $0.name == "花卷4K" }!
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: migrated,
                                        currentId: picked.id)?.name,
            "花卷4K")

        // 刷新：解析层给出同 key 两变体（全新 UUID）。
        let fresh = [
            SourceConfig(name: "花卷", kind: .cspJar, api: "csp_HuaJuan",
                         siteKey: "huajuan", subscriptionId: sub),
            SourceConfig(name: "花卷4K", kind: .cspJar, api: "csp_HuaJuan4K",
                         siteKey: "huajuan", subscriptionId: sub),
        ]
        let merged = SubscriptionImporter.merge(existing: migrated,
                                                subscriptionId: sub,
                                                newSites: fresh)
        XCTAssertEqual(merged.map(\.name), ["花卷", "花卷4K"],
                       "同 siteKey 变体刷新后不得消失")
        XCTAssertEqual(Set(merged.map(\.id)).count, 2, "变体 id 不得复用")
        XCTAssertEqual(merged.first { $0.name == "花卷4K" }?.id, picked.id,
                       "当前源 id 刷新后保持")
        XCTAssertEqual(merged.first { $0.name == "花卷" }?.enabled, false,
                       "各变体 enabled 分别保留")
        XCTAssertEqual(
            CurrentSourcePolicy.resolve(sources: merged,
                                        currentId: picked.id)?.name,
            "花卷4K", "刷新后选中保持")
    }

    /// 合并：完全重复行折叠，同 key 不同变体保留且 id 唯一。
    func testMergeCollapsesExactDuplicateButKeepsVariants() {
        let sub = UUID()
        let variant = SourceConfig(name: "花卷4K", kind: .cspJar,
                                   api: "csp_HuaJuan4K", siteKey: "huajuan",
                                   subscriptionId: sub)
        let merged = SubscriptionImporter.merge(
            existing: [], subscriptionId: sub,
            newSites: [
                SourceConfig(name: "花卷", kind: .cspJar, api: "csp_HuaJuan",
                             siteKey: "huajuan", subscriptionId: sub),
                variant, variant,
            ])
        XCTAssertEqual(merged.map(\.name), ["花卷", "花卷4K"])
        XCTAssertEqual(Set(merged.map(\.id)).count, 2)
    }

    func testIsSameContentMatchesAcrossReassignedUUID() {
        let sub = UUID()
        let first = SourceConfig(id: UUID(), name: "花卷4K", kind: .cspJar,
                                 api: "csp_HuaJuan4K", siteKey: "huajuan",
                                 subscriptionId: sub)
        var reassigned = first
        reassigned.id = UUID()
        let otherVariant = SourceConfig(id: first.id, name: "花卷", kind: .cspJar,
                                        api: "csp_HuaJuan", siteKey: "huajuan",
                                        subscriptionId: sub)
        XCTAssertTrue(SourceIdentityMigration.isSameContent(first, reassigned))
        XCTAssertFalse(SourceIdentityMigration.isSameContent(first, otherVariant))
    }
}
