//
//  AskBarTests.swift
//  AskBarTests
//

import Testing
@testable import AskBar

@MainActor
struct AskBarModuleTests {
    @Test func moduleExposesAllProviders() {
        #expect(AIProvider.allCases.count == 7)
    }
}
