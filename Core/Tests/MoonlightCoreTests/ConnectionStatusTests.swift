import Foundation
import Testing
@testable import MoonlightCore

/// The one vocabulary both surfaces map into: the host browser's ``HostStatus``
/// and the stream window's ``StreamPhase`` each become a ``ConnectionStatus``,
/// and each status carries the same words and actions wherever it is shown.
@Suite struct ConnectionStatusTests {

    private func serverInfo(sessionActive: Bool) -> ServerInfo {
        ServerInfo(state: "SUNSHINE_SERVER_FREE", appVersion: "7.1.431.0",
                   gfeVersion: nil, pairStatus: 1, sessionActive: sessionActive,
                   serverCodecModeSupport: 0)
    }

    // MARK: - Host mapping

    /// A paired, answering, idle host is ready.
    @Test func onlinePairedIdleIsReady() {
        let status = ConnectionStatus.host(.online(serverInfo(sessionActive: false)), isPaired: true)
        #expect(status == .ready)
        #expect(status.shortLabel == "Ready")
        #expect(status.indicator == .ready)
    }

    /// A paired host with a desktop session reads as busy, not ready.
    @Test func onlinePairedRunningIsBusy() {
        let status = ConnectionStatus.host(.online(serverInfo(sessionActive: true)), isPaired: true)
        #expect(status == .busy)
        #expect(status.shortLabel == "In a session")
        #expect(status.indicator == .busy)
    }

    /// A host answers the same whether or not this client paired with it; the
    /// pair state is what separates ready from not paired.
    @Test func onlineUnpairedIsUnpaired() {
        let status = ConnectionStatus.host(.online(serverInfo(sessionActive: false)), isPaired: false)
        #expect(status == .unpaired)
        #expect(status.shortLabel == "Not paired")
        #expect(status.indicator == .warning)
    }

    /// An unreachable host is offline, and it keeps the reason so the detail
    /// pane can say what to check.
    @Test func unreachableIsOfflineWithReason() {
        let reason = "gamepc did not answer at 192.168.1.43 on port 47989."
        let status = ConnectionStatus.host(.unreachable(reason), isPaired: true)
        #expect(status == .offline(reason: reason))
        #expect(status.shortLabel == "Offline")
        #expect(status.detail == reason)
        #expect(status.indicator == .offline)
    }

    /// Checking and unknown both read as idle on the dot, with their own words.
    @Test func checkingAndUnknownAreIdle() {
        #expect(ConnectionStatus.host(.checking, isPaired: true) == .checking)
        #expect(ConnectionStatus.host(.checking, isPaired: true).shortLabel == "Checking")
        #expect(ConnectionStatus.host(.unknown, isPaired: true) == .unknown)
        #expect(ConnectionStatus.host(.unknown, isPaired: true).shortLabel == "Not checked yet")
        #expect(ConnectionStatus.host(.checking, isPaired: true).indicator == .idle)
        #expect(ConnectionStatus.host(.unknown, isPaired: true).indicator == .idle)
    }

    // MARK: - Stream mapping

    /// The first connect is `connecting`; the same phase after a frame has
    /// streamed is `reconnecting`. `hasStreamed` is the only difference.
    @Test func connectingBecomesReconnectingOnceStreamed() {
        let fresh = ConnectionStatus.stream(.connecting("Connecting to gamepc"), hasStreamed: false)
        #expect(fresh == .connecting(stage: "Connecting to gamepc"))

        let again = ConnectionStatus.stream(.connecting("Reconnecting to gamepc"), hasStreamed: true)
        #expect(again == .reconnecting(stage: "Reconnecting to gamepc"))
    }

    /// Both in-progress states show a spinner and offer only a cancel.
    @Test func connectingStatesShowSpinnerAndCancel() {
        let connecting = ConnectionStatus.connecting(stage: "Starting Helldivers 2")
        #expect(connecting.isInProgress)
        #expect(connecting.symbolName == nil)
        #expect(connecting.actions == [.cancel])

        let reconnecting = ConnectionStatus.reconnecting(stage: "Reconnecting to gamepc")
        #expect(reconnecting.isInProgress)
        #expect(reconnecting.actions == [.cancel])
    }

    /// A running stream says nothing: no spinner, no glyph, no action.
    @Test func streamingIsSilent() {
        let status = ConnectionStatus.stream(.streaming, hasStreamed: true)
        #expect(status == .streaming)
        #expect(!status.isInProgress)
        #expect(status.actions.isEmpty)
    }

    /// A running stream whose host has gone quiet says so, with the spinner a
    /// state that is still working gets. No action: the core is still retrying,
    /// and leaving or reconnecting is what the ended pane is for.
    @Test func aSilentHostInterruptsARunningStream() {
        let status = ConnectionStatus.stream(.streaming, hasStreamed: true, isInterrupted: true)
        #expect(status == .interrupted)
        #expect(status.title == "Connection interrupted")
        #expect(status.shortLabel == "Interrupted")
        #expect(status.isInProgress)
        #expect(status.symbolName == nil)
        #expect(status.actions.isEmpty)
        #expect(!status.isActionable)
    }

    /// The interruption only speaks for a running stream. A connect that stalls
    /// keeps its stage on screen, and an ended session keeps its own words and
    /// its reconnect offer, whether or not the host was still quiet when it
    /// ended.
    @Test func anInterruptionNeverOverridesConnectingOrEnded() {
        let connecting = ConnectionStatus.stream(.connecting("Connecting to gamepc"),
                                                 hasStreamed: false, isInterrupted: true)
        #expect(connecting == .connecting(stage: "Connecting to gamepc"))

        let ending = StreamEnding(title: "The stream stopped",
                                  message: "gamepc stopped responding.",
                                  canReconnect: true, isFailure: true)
        let ended = ConnectionStatus.stream(.ended(ending), hasStreamed: true, isInterrupted: true)
        #expect(ended.actions == [.done, .reconnect])
    }

    /// A clean end (the host closed the session) maps to `ended`, keeps its
    /// title and reason, and offers Reconnect since the app is still up.
    @Test func gracefulEndMapsToEndedWithReconnect() {
        let ending = StreamEnding(title: "The stream ended",
                                  message: "gamepc closed the session.",
                                  canReconnect: true, isFailure: false)
        let status = ConnectionStatus.stream(.ended(ending), hasStreamed: true)
        #expect(status == .ended(title: "The stream ended",
                                 detail: "gamepc closed the session.",
                                 canReconnect: true))
        #expect(status.symbolName == "bolt.horizontal.circle")
        #expect(status.actions == [.done, .reconnect])
        #expect(status.isActionable)
    }

    /// A broken stream maps to `failed`, which carries the warning glyph rather
    /// than the clean-end one. The two are told apart by `isFailure`, not by the
    /// text.
    @Test func errorEndMapsToFailedWithWarningGlyph() {
        let ending = StreamEnding(title: "The stream stopped",
                                  message: "gamepc stopped responding.",
                                  canReconnect: true, isFailure: true)
        let status = ConnectionStatus.stream(.ended(ending), hasStreamed: true)
        #expect(status == .failed(title: "The stream stopped",
                                  detail: "gamepc stopped responding.",
                                  canReconnect: true))
        #expect(status.symbolName == "exclamationmark.triangle")
        #expect(status.actions == [.done, .reconnect])
    }

    /// When the host closed the app for good, there is nothing to reconnect to,
    /// so the only action is leaving.
    @Test func endWithoutReconnectOffersOnlyLeaving() {
        let ending = StreamEnding(title: "Stopped streaming Helldivers 2",
                                  message: "Helldivers 2 has been closed on gamepc.",
                                  canReconnect: false, isFailure: false)
        let status = ConnectionStatus.stream(.ended(ending), hasStreamed: true)
        #expect(status.actions == [.done])
    }

    /// An end the user asked for never derives a reconnect offer, even when
    /// the app is still up on the host and an unrequested end would offer one
    ///. The same ending without the flag keeps the offer, which is
    /// what a host-side login switch or a dropped connection relies on.
    @Test func aUserRequestedEndNeverOffersReconnect() {
        let ending = StreamEnding(title: "Stopped streaming Helldivers 2",
                                  message: "Helldivers 2 is still running on gamepc.",
                                  canReconnect: true, isFailure: false)

        let requested = ConnectionStatus.stream(.ended(ending), hasStreamed: true,
                                                userRequestedEnd: true)
        #expect(requested == .ended(title: "Stopped streaming Helldivers 2",
                                    detail: "Helldivers 2 is still running on gamepc.",
                                    canReconnect: false))
        #expect(requested.actions == [.done])

        let unrequested = ConnectionStatus.stream(.ended(ending), hasStreamed: true)
        #expect(unrequested.actions == [.done, .reconnect])
    }

    /// The strip applies to failures too: a teardown that errors after the
    /// user asked to leave is still an end the user asked for.
    @Test func aUserRequestedFailureIsNotReconnectableEither() {
        let ending = StreamEnding(title: "The stream stopped",
                                  message: "gamepc stopped responding.",
                                  canReconnect: true, isFailure: true)
        let status = ConnectionStatus.stream(.ended(ending), hasStreamed: true,
                                             userRequestedEnd: true)
        #expect(status == .failed(title: "The stream stopped",
                                  detail: "gamepc stopped responding.",
                                  canReconnect: false))
        #expect(status.actions == [.done])
    }

    /// `isEnded` is what keeps input guarding out of a dead session. The stream
    /// view is still mounted while the ended card is up, and the window
    /// configurator's deferred update runs `attach` again from there; without
    /// this the keyboard monitor came back after teardown had removed it and
    /// went on swallowing Escape over the host browser.
    @Test func endedIsTheOnlyPhaseThatReadsAsOver() {
        let ending = StreamEnding(title: "Stopped streaming Helldivers 2",
                                  message: "Helldivers 2 has been closed on gamepc.",
                                  canReconnect: false)
        #expect(StreamPhase.ended(ending).isEnded)
        #expect(!StreamPhase.streaming.isEnded)
        #expect(!StreamPhase.connecting("Starting").isEnded)
        // The two are not opposites: connecting is neither.
        #expect(!StreamPhase.connecting("Starting").isStreaming)
    }
}
