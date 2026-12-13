import Foundation
import Testing
@testable import VaultCore

private struct DeterministicRNG: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func makeCredential(
    urls: [String],
    username: String,
    password: String,
    passwordMillis: UInt64,
    deleted: Bool = false
) -> Credential {
    let stamp = Stamp(millis: passwordMillis, counter: 0, node: UUID())
    var c = Credential(
        id: UUID(),
        draft: CredentialDraft(title: "Test", urls: urls, username: username, password: password),
        stamp: stamp
    )
    if deleted {
        c.markDeleted(stamp: Stamp(millis: passwordMillis + 1000, counter: 0, node: UUID()))
    }
    return c
}

@Suite struct UnusedCredentialRegistryTests {
    @Test func normalizesDomainsAndUsernamesConsistently() {
        let a = UnusedCredentialKey(domain: "https://www.Example.COM/login?next=/", username: "  Alice@Example.COM ")
        let b = UnusedCredentialKey(domain: "www.example.com.", username: "alice@example.com")
        let c = UnusedCredentialKey(domain: "  EXAMPLE.COM  ", username: "ALICE@EXAMPLE.COM")
        #expect(a != nil)
        #expect(a == b)
        #expect(b == c)
        #expect(a?.domain == "example.com")
        #expect(a?.username == "alice@example.com")

        let sub = UnusedCredentialKey(domain: "sub.Example.com", username: "alice@example.com")
        #expect(sub?.domain == "sub.example.com")
        #expect(sub != a)

        // Empty usernames are permitted because password identities may carry an empty user string.
        let emptyUser = UnusedCredentialKey(domain: "example.com", username: "   ")
        #expect(emptyUser?.username == "")
    }

    @Test func rejectsEmptyInvalidAndOversizedInputs() {
        #expect(UnusedCredentialKey(domain: "", username: "alice") == nil)
        #expect(UnusedCredentialKey(domain: "   ", username: "alice") == nil)
        #expect(UnusedCredentialKey(domain: ".", username: "alice") == nil)
        #expect(UnusedCredentialKey(domain: "https://www..", username: "alice") == nil)
        #expect(UnusedCredentialKey(domain: "ftp://example.com", username: "alice") == nil)
        #expect(UnusedCredentialKey(domain: "has space.example.com", username: "alice") == nil)

        let overDomainLimit = String(repeating: "a", count: UnusedCredentialRegistry.maxDomainLength + 1)
        #expect(UnusedCredentialKey(domain: overDomainLimit, username: "alice") == nil)

        let overHostLimit = String(repeating: "a", count: UnusedCredentialRegistry.maxHostLength + 1)
        #expect(UnusedCredentialKey(domain: overHostLimit, username: "alice") == nil)

        let overUsernameLimit = String(repeating: "u", count: UnusedCredentialRegistry.maxUsernameLength + 1)
        #expect(UnusedCredentialKey(domain: "example.com", username: overUsernameLimit) == nil)

        var registry = UnusedCredentialRegistry()
        let recordedOverDomain = registry.recordUnused(domain: overDomainLimit, username: "alice")
        let recordedOverUser = registry.recordUnused(domain: "example.com", username: overUsernameLimit)
        #expect(!recordedOverDomain)
        #expect(!recordedOverUser)
        #expect(registry.isEmpty)
    }

    @Test func suppressesUntilPasswordUpdatesAndAutoRestores() {
        let createdAt = Date(timeIntervalSince1970: 1_000)
        let reportedAt = Date(timeIntervalSince1970: 2_000)
        let updatedAt = Date(timeIntervalSince1970: 3_000)

        var registry = UnusedCredentialRegistry()
        #expect(!registry.isSuppressed(domain: "example.com", username: "alice", passwordModifiedAt: createdAt))

        let recorded = registry.recordUnused(domain: "https://www.EXAMPLE.com/signin", username: "Alice", at: reportedAt)
        #expect(recorded)
        #expect(registry.isSuppressed(domain: "example.com", username: "alice", passwordModifiedAt: createdAt))
        #expect(registry.isSuppressed(domain: "example.com", username: "ALICE", passwordModifiedAt: reportedAt))
        // Password modified strictly after suppression auto-restores QuickType.
        #expect(!registry.isSuppressed(domain: "example.com", username: "alice", passwordModifiedAt: updatedAt))
        // Unrelated username or subdomain is unaffected.
        #expect(!registry.isSuppressed(domain: "example.com", username: "bob", passwordModifiedAt: createdAt))
        #expect(!registry.isSuppressed(domain: "sub.example.com", username: "alice", passwordModifiedAt: createdAt))
    }

    @Test func enforcesFIFOCapOf500Entries() {
        var registry = UnusedCredentialRegistry()
        let base = Date(timeIntervalSince1970: 10_000)
        for i in 0..<505 {
            let ok = registry.recordUnused(
                domain: "site-\(i).example.com",
                username: "user\(i)",
                at: base.addingTimeInterval(Double(i))
            )
            #expect(ok)
        }
        #expect(registry.count == UnusedCredentialRegistry.maxEntries)

        let beforeBase = base.addingTimeInterval(-10)
        // Oldest 5 entries (0..<5) must be evicted FIFO.
        for i in 0..<5 {
            #expect(!registry.isSuppressed(domain: "site-\(i).example.com", username: "user\(i)", passwordModifiedAt: beforeBase))
        }
        // Newest 500 entries (5..<505) must remain suppressed.
        for i in 5..<505 {
            #expect(registry.isSuppressed(domain: "site-\(i).example.com", username: "user\(i)", passwordModifiedAt: beforeBase))
        }
    }

    @Test func prunesAutoRestoredEntriesSafely() {
        let reportedAt = Date(timeIntervalSince1970: 2_000)
        var registry = UnusedCredentialRegistry()
        registry.recordUnused(domain: "example.com", username: "alice", at: reportedAt)
        registry.recordUnused(domain: "other.com", username: "bob", at: reportedAt)
        registry.recordUnused(domain: "deleted.com", username: "carol", at: reportedAt)

        // Still older than reportedAt -> nothing pruned.
        let olderCred = makeCredential(urls: ["https://www.example.com"], username: "Alice", password: "old",
                                       passwordMillis: 1_500_000)
        let untouchedCred = makeCredential(urls: ["https://other.com"], username: "bob", password: "same",
                                           passwordMillis: 2_000_000)
        let deletedCred = makeCredential(urls: ["https://deleted.com"], username: "carol", password: "gone",
                                         passwordMillis: 5_000_000, deleted: true)
        let prunedBefore = registry.pruneAutoRestored(for: [olderCred, untouchedCred, deletedCred])
        #expect(!prunedBefore)
        #expect(registry.count == 3)

        // Duplicate live credential with a newer password alongside the older one -> must NOT prune yet so
        // the older un-updated credential stays suppressed while the newer one is offered.
        let newerCred = makeCredential(urls: ["https://example.com"], username: "alice", password: "new",
                                       passwordMillis: 3_000_000)
        let prunedWithDuplicate = registry.pruneAutoRestored(for: [olderCred, newerCred, untouchedCred])
        #expect(!prunedWithDuplicate)
        #expect(registry.count == 3)

        // Once only the updated credential remains, the entry is pruned.
        let prunedAfter = registry.pruneAutoRestored(for: [newerCred, untouchedCred])
        #expect(prunedAfter)
        #expect(registry.count == 2)
        #expect(!registry.isSuppressed(domain: "example.com", username: "alice",
                                       passwordModifiedAt: Date(timeIntervalSince1970: 1_000)))
        #expect(registry.isSuppressed(domain: "other.com", username: "bob",
                                      passwordModifiedAt: Date(timeIntervalSince1970: 1_000)))
    }

    @Test func codableRoundTripPreservesEntries() throws {
        var registry = UnusedCredentialRegistry()
        registry.recordUnused(domain: "https://example.com/login", username: "Alice",
                              at: Date(timeIntervalSince1970: 1_700_000_000))
        registry.recordUnused(domain: "sub.example.org", username: "bob",
                              at: Date(timeIntervalSince1970: 1_700_000_500))

        let data = try JSONEncoder().encode(registry)
        let decoded = try JSONDecoder().decode(UnusedCredentialRegistry.self, from: data)
        #expect(decoded == registry)
    }
}

@Suite struct PasswordRulesHardeningTests {
    @Test func clampsHugeMinLengthToPreventOOM() throws {
        let rules = PasswordRules(parsing: "required: lower; required: digit; minlength: 999999999;")
        #expect(rules.minLength == PasswordRules.maxGeneratedLength)
        let options = rules.options()
        #expect(options.length == PasswordRules.maxGeneratedLength)

        var rng = DeterministicRNG(state: 11)
        let password = try PasswordGenerator.password(options, using: &rng)
        #expect(password.count == PasswordRules.maxGeneratedLength)
        #expect(password.contains { $0.isLowercase })
        #expect(password.contains { $0.isNumber })

        // Overflowing integer literal is also clamped safely instead of OOMing or failing.
        let overflowRules = PasswordRules(parsing: "minlength: 999999999999999999999999999999;")
        #expect(overflowRules.minLength == PasswordRules.maxGeneratedLength)
        #expect(overflowRules.options().length == PasswordRules.maxGeneratedLength)

        // Direct PasswordGenerator call above maxLength throws .invalidLength rather than allocating.
        #expect(throws: PasswordGenerator.Failure.invalidLength) {
            try PasswordGenerator.password(PasswordOptions(length: 999_999_999))
        }
    }

    @Test func rejectsRulesExceeding4096Bytes() {
        let oversized = "required: digit; " + String(repeating: "a", count: PasswordRules.maxRulesLength)
        #expect(oversized.utf8.count > PasswordRules.maxRulesLength)

        let parsed = PasswordRules(parsing: oversized)
        #expect(parsed.required.isEmpty)
        #expect(parsed.allowed.isEmpty)
        #expect(parsed.minLength == nil)

        // Oversized primary without fallback returns nil; with valid fallback uses fallback.
        #expect(PasswordRules.resolvedOptions(primary: oversized, fallback: nil) == nil)
        let fallbackOptions = PasswordRules.resolvedOptions(primary: oversized,
                                                            fallback: "required: digit; minlength: 14;")
        #expect(fallbackOptions?.length == 20)
        #expect(fallbackOptions?.required == [PasswordCharacters.digits])
    }

    @Test func unclosedCustomClassBacktracksWithoutBreakingValidCustomClasses() throws {
        // Unclosed `[` followed by `;` must not swallow trailing required/minlength rules.
        let semi = PasswordRules(parsing: "allowed: [abc; required: digit; minlength: 16;")
        #expect(semi.allowed.isEmpty)
        #expect(semi.required == [PasswordCharacters.digits])
        #expect(semi.minLength == 16)

        // Unclosed `[` followed by `,` skips only the malformed token and keeps subsequent values.
        let comma = PasswordRules(parsing: "allowed: [abc, digit; minlength: 14;")
        #expect(Set(comma.allowed) == Set(PasswordCharacters.digits))
        #expect(comma.minLength == 14)

        // Unclosed `[` at EOF terminates cleanly.
        let eof = PasswordRules(parsing: "required: lower; allowed: [unclosed")
        #expect(eof.required == [PasswordCharacters.lower])
        #expect(eof.allowed.isEmpty)

        // Closed custom classes containing `;` and escaped `]]` remain 100% intact.
        #expect(Set(PasswordRules(parsing: "allowed: [a;b], digit").allowed) == Set("a;b0123456789"))
        #expect(Set(PasswordRules(parsing: "allowed: [-a]]").allowed) == Set("-a]"))
        #expect(PasswordRules(parsing: "allowed: [é ]").allowed.isEmpty)
    }

    @Test func returnsNilOnImpossibleRules() {
        // More required sets than maxlength.
        let tooShort = "required: lower; required: upper; required: digit; required: special; maxlength: 3;"
        #expect(PasswordRules.resolvedOptions(primary: tooShort) == nil)

        // Single-character pool with max-consecutive smaller than length.
        let impossibleRun = "required: [a]; minlength: 5; max-consecutive: 2;"
        #expect(PasswordRules.resolvedOptions(primary: impossibleRun) == nil)

        // More required clauses than maxGeneratedLength (128).
        let tooManyRequired = String(repeating: "required: lower; ", count: PasswordRules.maxGeneratedLength + 2)
        #expect(tooManyRequired.utf8.count <= PasswordRules.maxRulesLength)
        #expect(PasswordRules.resolvedOptions(primary: tooManyRequired) == nil)

        // Programmatic invalid maxConsecutive.
        #expect(!PasswordRules.isSatisfiable(PasswordOptions(length: 8, required: [PasswordCharacters.lower],
                                                             maxConsecutive: 0)))
    }

    @Test func resolvesPrimaryThenQuirksThenNilForStandardFallback() {
        // Valid primary wins over quirks.
        let primaryWins = PasswordRules.resolvedOptions(
            primary: "required: upper; maxlength: 12;",
            fallback: "required: digit; maxlength: 8;"
        )
        #expect(primaryWins?.length == 12)
        #expect(primaryWins?.required == [PasswordCharacters.upper])

        // Empty or whitespace-only primary falls back to quirks.
        let emptyPrimary = PasswordRules.resolvedOptions(
            primary: "   \t\n ",
            fallback: "required: digit; maxlength: 10;"
        )
        #expect(emptyPrimary?.length == 10)
        #expect(emptyPrimary?.required == [PasswordCharacters.digits])
        #expect(PasswordRules.effectiveRuleText(primary: "  ", fallback: "required: digit;") == "required: digit;")

        // Impossible primary falls back to satisfiable quirks.
        let impossiblePrimary = PasswordRules.resolvedOptions(
            primary: "required: lower; required: upper; required: digit; required: special; maxlength: 2;",
            fallback: "required: digit; maxlength: 12;"
        )
        #expect(impossiblePrimary?.length == 12)
        #expect(impossiblePrimary?.required == [PasswordCharacters.digits])

        // Absent / whitespace-only primary and quirks yield nil so callers fall back to standard suggestions.
        #expect(PasswordRules.resolvedOptions(primary: nil, fallback: nil) == nil)
        #expect(PasswordRules.resolvedOptions(primary: "   ", fallback: "") == nil)
        #expect(PasswordRules.effectiveRuleText(primary: " ", fallback: "\n") == nil)
    }
}
