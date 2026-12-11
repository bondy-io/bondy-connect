// THIS WAS BUILT BY CLAUDE OPUS and it is not verified.

module BootstrapDispatchConfigs {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"

  /// The shipped rules: `no_snapshot` is a success, an error drops the
  /// re-bootstrap flag, and the scheduler asks the head of the list.
  pure val Shipped = {
    noSnapshot: AsSuccess, keepFlagOnError: false, strategy: First,
    rotateAfterRefusal: false
  }

  /// `no_snapshot` is an error, and only an install drops the flag.
  pure val Fixed = {
    noSnapshot: AsError, keepFlagOnError: true, strategy: First,
    rotateAfterRefusal: false
  }

  /// `Fixed`, and every dispatch after a session that installed nothing
  /// starts after the peer that session asked.
  pure val FixedRotate = { ...Fixed, rotateAfterRefusal: true }
}

/// A live instance (Bondy's tables start `live`), two peers, one gap. Every
/// peer is in its start window at first.
module BootstrapDispatch_Shipped {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set(), StartLive = true,
    MaxGaps = 1, cfg = Shipped
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Shipped`, with the fixed rules.
module BootstrapDispatch_Fixed {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set(), StartLive = true,
    MaxGaps = 1, cfg = Fixed
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// A `pre_bootstrap` instance whose head peer has no projection.
module BootstrapDispatch_Shipped_NoProjection {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = false,
    MaxGaps = 1, cfg = Shipped
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Shipped_NoProjection`, with the fixed rules.
module BootstrapDispatch_Fixed_NoProjection {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = false,
    MaxGaps = 1, cfg = Fixed
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Fixed_NoProjection`, with `round_robin`.
module BootstrapDispatch_Fixed_NoProjection_RoundRobin {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = false,
    MaxGaps = 1, cfg = { ...Fixed, strategy: RoundRobin }
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// A live instance whose gap a peer with no projection may flag. Two peers,
/// one gap; `p1` can never serve.
module BootstrapDispatch_Shipped_Live_NoProjection {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = true,
    MaxGaps = 1, cfg = Shipped
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Shipped_Live_NoProjection`, with the fixed rules: the
/// flag `p1` raised is kept, and every dispatch asks `p1` again.
module BootstrapDispatch_Fixed_Live_NoProjection {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = true,
    MaxGaps = 1, cfg = Fixed
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Fixed_Live_NoProjection`, rotating after a refusal.
module BootstrapDispatch_FixedRotate_Live_NoProjection {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = true,
    MaxGaps = 1, cfg = FixedRotate
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// Three peers, two of which can never serve: the rotation has to reach the
/// last one.
module BootstrapDispatch_FixedRotate_Live_NoProjection3 {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2", "p3"], NoProjection = Set("p1", "p2"),
    StartLive = true, MaxGaps = 1, cfg = FixedRotate
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `round_robin` with the rotation configured: three peers, and only the
/// middle one can serve. Shifting the list the index points into after
/// each refusal never reached `p2`; `round_robin` ignores the refuser.
module BootstrapDispatch_FixedRotate_RoundRobin_NoProjection3 {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2", "p3"], NoProjection = Set("p1", "p3"),
    StartLive = false, MaxGaps = 1,
    cfg = { ...FixedRotate, strategy: RoundRobin }
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Fixed` (every peer can serve), rotating after a
/// refusal.
module BootstrapDispatch_FixedRotate {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set(), StartLive = true,
    MaxGaps = 1, cfg = FixedRotate
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}

/// `BootstrapDispatch_Fixed_NoProjection`, rotating after a refusal: a
/// `pre_bootstrap` instance, or a live one that owes an install, with no
/// flag.
module BootstrapDispatch_FixedRotate_NoProjection {
  import BootstrapDispatchTypes.* from "../specs/BootstrapDispatch"
  import BootstrapDispatchConfigs.*
  import BootstrapDispatch(
    PeerList = ["p1", "p2"], NoProjection = Set("p1"), StartLive = false,
    MaxGaps = 1, cfg = FixedRotate
  ).* from "../specs/BootstrapDispatch"
  val inv = requestKept
}
