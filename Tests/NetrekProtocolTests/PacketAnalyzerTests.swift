//
//  PacketAnalyzerTests.swift
//  NetrekProtocolTests
//
//  Bytes in, universe out: PacketAnalyzer feeding its own Universe, and
//  reporting login progress to its delegate.
//

import XCTest
@testable import NetrekProtocol

final class RecordingAnalyzerDelegate: PacketAnalyzerDelegate {
    var gameState: GameState = .serverConnected
    var serverFeatures: [String] = []
    var states: [GameState] = []
    var receiveRequests = 0
    var outfitRefusals = 0
    var teamMasks: [UInt8] = []

    func newGameState(_ state: GameState) {
        states.append(state)
        gameState = state
    }
    func triggerReceive() { receiveRequests += 1 }
    func updateTeamEligibility(mask: UInt8) { teamMasks.append(mask) }
    func outfitRefused() { outfitRefusals += 1 }
}

final class PacketAnalyzerTests: XCTestCase {

    var universe: Universe!
    var delegate: RecordingAnalyzerDelegate!
    var analyzer: PacketAnalyzer!

    override func setUp() {
        super.setUp()
        universe = Universe()
        delegate = RecordingAnalyzerDelegate()
        analyzer = PacketAnalyzer(delegate: delegate, universe: universe)
    }

    override func tearDown() {
        analyzer = nil
        delegate = nil
        universe = nil
        super.tearDown()
    }

    private func drainMainQueue() {
        let expectation = XCTestExpectation(description: "main queue")
        DispatchQueue.main.async { expectation.fulfill() }
        wait(for: [expectation], timeout: 1.0)
    }

    func testAnalyzer_UsesTheUniverseItWasGiven() {
        XCTAssertTrue(analyzer.universe === universe)
        XCTAssertFalse(analyzer.universe === Universe.universe)
    }

    func testSpYou_SetsMeAndReportsSlotFound() {
        analyzer.analyze(incomingData: PacketBuilder.spYou(playerId: 7))
        drainMainQueue()

        XCTAssertEqual(universe.me, 7)
        XCTAssertEqual(delegate.states, [.serverSlotFound])
        XCTAssertGreaterThan(delegate.receiveRequests, 0, "Should ask for more bytes")
    }

    func testSpPickok_AcceptedAndRefused() {
        analyzer.analyze(incomingData: PacketBuilder.spPickok(state: 1))
        analyzer.analyze(incomingData: PacketBuilder.spPickok(state: 0))

        XCTAssertEqual(delegate.states, [.gameActive])
        XCTAssertEqual(delegate.outfitRefusals, 1)
    }

    func testSpLogin_AcceptedWhateverTheUnsetPadBytesHold() {
        // Vanilla servers 2.17 and 2.20 never set these two bytes, so any
        // pair can arrive, including 69 and 42.
        for (pad2, pad3) in [(0, 0), (133, 8), (78, 79), (69, 42)] as [(UInt8, UInt8)] {
            let delegate = RecordingAnalyzerDelegate()
            let analyzer = PacketAnalyzer(delegate: delegate, universe: Universe())
            analyzer.analyze(incomingData: PacketBuilder.spLogin(accept: 1, pad2: pad2, pad3: pad3))
            XCTAssertEqual(delegate.states, [.loginAccepted], "pad bytes \(pad2),\(pad3)")
        }
    }

    func testSpLogin_RefusedReportsNoServerOnce() {
        analyzer.analyze(incomingData: PacketBuilder.spLogin(accept: 0, pad2: 69, pad3: 42))
        XCTAssertEqual(delegate.states, [.noServerSelected])
    }

    func testSpPlayer_MovesThePlayerInGameCoordinates() {
        analyzer.analyze(incomingData: PacketBuilder.spPlayer(playerId: 3, speed: 6, positionX: 25000, positionY: 75000))
        drainMainQueue()

        let player = universe.players[3]
        XCTAssertEqual(player.positionX, 2500)
        XCTAssertEqual(player.positionY, 2500, "Netrek y points down, game y points up")
        XCTAssertEqual(player.speed, 6)
    }

    func testSpPlayer_PreservesPreviousHeadingAcrossUpdates() {
        analyzer.analyze(incomingData: PacketBuilder.spPlayer(playerId: 3, direction: 0))
        drainMainQueue()
        analyzer.analyze(incomingData: PacketBuilder.spPlayer(playerId: 3, direction: 96))
        drainMainQueue()

        let player = universe.players[3]
        XCTAssertEqual(player.prevDirection, Double.pi / 2, accuracy: 0.000001)
        XCTAssertEqual(player.direction, -Double.pi / 4, accuracy: 0.000001)
    }

    func testSplitPacket_IsKeptUntilTheRestArrives() {
        let packet = PacketBuilder.spPlayer(playerId: 2, positionX: 10000, positionY: 90000)
        analyzer.analyze(incomingData: packet.prefix(5))
        analyzer.analyze(incomingData: packet.suffix(from: 5))
        drainMainQueue()

        XCTAssertEqual(universe.players[2].positionX, 1000)
        XCTAssertEqual(universe.players[2].positionY, 1000)
    }

    func testMessage_GoesThroughTheTextFilter() {
        analyzer.analyze(incomingData: PacketBuilder.spMessage(message: "Romulus fired a phaser"))
        drainMainQueue()
        XCTAssertEqual(universe.lastMessage, "Rome fired a laser")
    }

    func testMessage_IdentityFilterKeepsClassicNames() {
        analyzer = PacketAnalyzer(delegate: delegate, universe: universe, textFilter: { $0 })
        analyzer.analyze(incomingData: PacketBuilder.spMessage(message: "Romulus fired a phaser"))
        drainMainQueue()
        XCTAssertEqual(universe.lastMessage, "Romulus fired a phaser")
    }

    func testSpMask_ReportsTeamEligibility() {
        var data = Data(count: 4)
        data[0] = 19
        data[1] = 0x05
        analyzer.analyze(incomingData: data)
        drainMainQueue()
        XCTAssertEqual(delegate.teamMasks, [0x05])
    }

    // MARK: - A torpedo fired in one read (NetrekProtocol #15, SSS-416)

    /// A server sends SP_TORP_INFO then SP_TORP in the same read when a
    /// torpedo is fired. Its first position must not be dropped.
    func testNewTorpedo_InOneRead_IsAtItsFirstPosition() {
        var read = PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 1)
        read.append(PacketBuilder.spTorp(torpedoId: 9, positionX: 50000, positionY: 50000))
        analyzer.analyze(incomingData: read)
        drainMainQueue()

        let torpedo = universe.torpedoes[9]
        XCTAssertEqual(torpedo.status, 1)
        XCTAssertEqual(torpedo.positionX, 5000)
        XCTAssertEqual(torpedo.positionY, 5000)
    }

    /// The same packets in two reads already worked; keep it that way.
    func testNewTorpedo_InTwoReads_IsAtItsFirstPosition() {
        analyzer.analyze(incomingData: PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 1))
        drainMainQueue()
        analyzer.analyze(incomingData: PacketBuilder.spTorp(torpedoId: 9, positionX: 50000, positionY: 50000))
        drainMainQueue()

        XCTAssertEqual(universe.torpedoes[9].positionX, 5000)
        XCTAssertEqual(universe.torpedoes[9].positionY, 5000)
    }

    /// A reused slot: the old torpedo died at (2000, 8000). The new one,
    /// fired in one read, must not be drawn there.
    func testReusedTorpedoSlot_InOneRead_LeavesTheOldPosition() {
        for packet in [PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 1),
                       PacketBuilder.spTorp(torpedoId: 9, positionX: 20000, positionY: 20000),
                       PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 0)] {
            analyzer.analyze(incomingData: packet)
            drainMainQueue()
        }
        XCTAssertEqual(universe.torpedoes[9].status, 0)
        XCTAssertEqual(universe.torpedoes[9].positionX, 2000)
        XCTAssertEqual(universe.torpedoes[9].positionY, 8000)

        var fired = PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 1)
        fired.append(PacketBuilder.spTorp(torpedoId: 9, positionX: 50000, positionY: 50000))
        analyzer.analyze(incomingData: fired)
        drainMainQueue()

        XCTAssertEqual(universe.torpedoes[9].positionX, 5000)
        XCTAssertEqual(universe.torpedoes[9].positionY, 5000)
        // No motion from the old torpedo's position either.
        XCTAssertEqual(universe.torpedoes[9].prevPositionX, 5000)
        XCTAssertEqual(universe.torpedoes[9].prevPositionY, 5000)
    }

    /// After its first position, a torpedo moves from one position to the next.
    func testTorpedo_SecondPosition_MovesFromTheFirst() {
        var read = PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 1)
        read.append(PacketBuilder.spTorp(torpedoId: 9, positionX: 50000, positionY: 50000))
        read.append(PacketBuilder.spTorp(torpedoId: 9, positionX: 50400, positionY: 50000))
        analyzer.analyze(incomingData: read)
        drainMainQueue()

        let torpedo = universe.torpedoes[9]
        XCTAssertEqual(torpedo.prevPositionX, 5000)
        XCTAssertEqual(torpedo.positionX, 5040)
    }

    /// A position for a slot whose torpedo is gone is still ignored.
    func testTorpedoPosition_ForAnInactiveSlot_IsIgnored() {
        analyzer.analyze(incomingData: PacketBuilder.spTorp(torpedoId: 9, positionX: 50000, positionY: 50000))
        drainMainQueue()

        XCTAssertEqual(universe.torpedoes[9].positionX, 0)
        XCTAssertEqual(universe.torpedoes[9].positionY, 0)
    }

    /// The "torpedo nearby" event is judged from the new torpedo's own
    /// position, not its slot's old one.
    func testNewTorpedo_InOneRead_NearMe_IsReportedNearby() {
        let events = RecordingEventDelegate()
        universe.eventDelegate = events
        defer { universe.eventDelegate = nil }
        universe.me = 0
        analyzer.analyze(incomingData: PacketBuilder.spPlayer(playerId: 0, positionX: 50000, positionY: 50000))
        drainMainQueue()

        var read = PacketBuilder.spTorpInfo(torpedoId: 9, war: 0x02, status: 1)
        read.append(PacketBuilder.spTorp(torpedoId: 9, positionX: 50500, positionY: 50000))
        analyzer.analyze(incomingData: read)
        drainMainQueue()

        XCTAssertEqual(events.torpedoes.map(\.0), [9])
        XCTAssertEqual(events.torpedoes.first?.1, 50)
    }
}
