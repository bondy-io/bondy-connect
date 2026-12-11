// THIS WAS BUILT BY CLAUDE OPUS and it is not verified.

/// A live instance flags a re-bootstrap. The peer it asks is still in its
/// start window and answers `no_snapshot`; the session runs a plain pull and
/// exits `normal`, and the flag is gone with the gap still open. A peer that
/// answers `NotReady` (`tables_not_registered`) drops it the same way.
module BootstrapDispatch_Shipped_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set(), StartLive = true,
    MaxGaps = 1, cfg = Shipped
  ).* from "../specs/BootstrapDispatch"

  run noSnapshotDropsFlagTest =
    init
      .then(compact)
      .then(detect("p1"))
      .then(dispatch)
      .expect(session == Running("p1"))
      .then(refuse("p1", NoSnapshot))
      .expect(not(requestKept) and gap and flag == NoFlag)

  run notReadyDropsFlagTest =
    init
      .then(peerUp("p1"))
      .then(compact)
      .then(detect("p1"))
      .then(dispatch)
      .then(refuse("p1", NotReady))
      .expect(not(requestKept) and gap)

  /// `busy` is the one refusal that keeps the flag.
  run busyKeepsFlagTest =
    init
      .then(peerUp("p1"))
      .then(compact)
      .then(detect("p1"))
      .then(dispatch)
      .then(refuse("p1", Busy))
      .expect(requestKept and flag == Flagged("p1"))
}

/// Under the fixed rules the flag survives every refusal, and the install
/// that follows repairs the gap.
module BootstrapDispatch_Fixed_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set(), StartLive = true,
    MaxGaps = 1, cfg = Fixed
  ).* from "../specs/BootstrapDispatch"

  run flagSurvivesUntilInstallTest =
    init
      .then(compact)
      .then(detect("p1"))
      .then(dispatch)
      .then(refuse("p1", NoSnapshot))
      .expect(requestKept and flag == Flagged("p1"))
      .then(peerUp("p1"))
      .then(dispatch)
      .then(refuse("p1", NotReady))
      .expect(requestKept)
      .then(dispatch)
      .then(install)
      .expect(converged and not(requested) and flag == NoFlag)
}

/// A `pre_bootstrap` instance whose head peer has no projection: under
/// `first` every dispatch asks that peer, which can never serve, whatever
/// the requester makes of its reply.
module BootstrapDispatch_Shipped_NoProjection_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = false,
    MaxGaps = 1, cfg = Shipped
  ).* from "../specs/BootstrapDispatch"

  run headPeerNeverServesTest =
    init
      .then(peerUp("p1"))
      .then(peerUp("p2"))
      .then(dispatch)
      .expect(session == Running("p1") and not(replies("p1", up).contains(Snapshot)))
}

/// A live instance whose gap `p1` flagged, `p1` having no projection: under
/// the fixed rules the flag is kept and every dispatch asks `p1` again.
module BootstrapDispatch_Fixed_Live_NoProjection_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = true,
    MaxGaps = 1, cfg = Fixed
  ).* from "../specs/BootstrapDispatch"

  run flaggedPeerAskedAgainTest =
    init
      .then(peerUp("p1"))
      .then(peerUp("p2"))
      .then(compact)
      .then(detect("p1"))
      .then(dispatch)
      .then(refuse("p1", NoSnapshot))
      .expect(flag == Flagged("p1"))
      .then(dispatch)
      .expect(session == Running("p1"))
}

/// Rotating after a refusal: the next dispatch asks the peer after the one
/// that refused, wrapping, and the flag is kept until the install.
module BootstrapDispatch_FixedRotate_Live_NoProjection3_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2", "p3"], NoProjection = Set("p1", "p2"),
    StartLive = true, MaxGaps = 1, cfg = FixedRotate
  ).* from "../specs/BootstrapDispatch"

  /// Candidates for a flag raised by `p2`: `p2`, `p1`, `p3`. Each refusal
  /// starts the next dispatch after the refusing peer in that list.
  run rotationReachesTheServingPeerTest =
    init
      .then(peerUp("p3"))
      .then(compact)
      .then(detect("p2"))
      .then(dispatch)
      .expect(session == Running("p2"))
      .then(refuse("p2", NoSnapshot))
      .expect(requestKept and flag == Flagged("p2") and refuser == RefusedBy("p2"))
      .then(dispatch)
      .expect(session == Running("p1"))
      .then(refuse("p1", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p3"))
      .then(refuse("p3", Busy))
      .then(dispatch)
      .expect(session == Running("p2"))
      .then(refuse("p2", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p1"))
      .then(refuse("p1", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p3"))
      .then(install)
      .expect(converged and not(requested) and flag == NoFlag and refuser == NoRefuser)
}

/// A `pre_bootstrap` instance, standing also for a live one that owes an
/// install: no flag, and its head peer has no projection. After the head
/// refuses, the next dispatch asks the other peer.
module BootstrapDispatch_FixedRotate_NoProjection_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = false,
    MaxGaps = 1, cfg = FixedRotate
  ).* from "../specs/BootstrapDispatch"

  run headRefusesThenOtherServesTest =
    init
      .then(peerUp("p2"))
      .then(dispatch)
      .expect(session == Running("p1"))
      .then(refuse("p1", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p2"))
      .then(install)
      .expect(converged)
}

/// `round_robin` with the rotation configured: three peers, only the middle
/// one serves. The index advances once per dispatch and ignores the refuser,
/// so the dispatches ask `p1`, `p2`, `p3` in turn.
module BootstrapDispatch_FixedRotate_RoundRobin_NoProjection3_test {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.* from "../configs/BootstrapDispatch.configs"
  import BootstrapDispatch(
    PeerList = ["p1", "p2", "p3"], NoProjection = Set("p1", "p3"),
    StartLive = false, MaxGaps = 1,
    cfg = { ...FixedRotate, strategy: RoundRobin }
  ).* from "../specs/BootstrapDispatch"

  run roundRobinReachesTheMiddlePeerTest =
    init
      .then(dispatch)
      .expect(session == Running("p1"))
      .then(refuse("p1", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p2"))
      .then(refuse("p2", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p3"))
      .then(refuse("p3", NoSnapshot))
      .then(peerUp("p2"))
      .then(dispatch)
      .expect(session == Running("p1"))
      .then(refuse("p1", NoSnapshot))
      .then(dispatch)
      .expect(session == Running("p2"))
      .then(install)
      .expect(converged and refuser == NoRefuser)
}
