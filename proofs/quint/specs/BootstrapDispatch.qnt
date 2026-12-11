// THIS WAS BUILT BY CLAUDE OPUS and it is not verified.

module BootstrapDispatchTypes {
  /// What the requester makes of a `no_snapshot` reply to
  /// `get_catalogue_snapshot_init`.
  type NoSnapshotRule =
    // `bondy_oplog_sync_session:do_bootstrap_snapshot/6`: run a plain pull
    // and exit `normal`, which the scheduler reads as a success
    | AsSuccess
    // exit with an error, as for `{error, {tables_not_registered, _}}`
    | AsError

  /// How the scheduler picks the peer of a bootstrap dispatch
  /// (`bootstrap_peer_strategy`).
  type Strategy =
    // the head of the candidate list (the default)
    | First
    // a per-instance index advanced on every dispatch
    | RoundRobin

  type Cfg = {
    noSnapshot: NoSnapshotRule,
    // a session that ends with an error other than `busy` keeps the
    // re-bootstrap flag; off, the `'DOWN'` handler deletes it
    // (`bondy_oplog_sync_scheduler`, `handle_info/2`)
    keepFlagOnError: bool,
    strategy: Strategy,
    // a session that ends without an install records the peer it asked,
    // and under `First` the next dispatch asks the candidate after that
    // peer, wrapping, whatever the instance needs the bootstrap for;
    // `RoundRobin` ignores it; off, `First` asks the head
    rotateAfterRefusal: bool,
  }

  type Lifecycle = PreBootstrap | Live

  /// The reply of a peer to `get_catalogue_snapshot_init`.
  type Reply = Snapshot | Busy | NotReady | NoSnapshot
}

/// Does every instance that needs a catalogue bootstrap eventually get one?
///
/// One instance on the requesting node, and the peers that can answer its
/// bootstrap. The instance needs a bootstrap in two cases:
///
///   - it is `pre_bootstrap`: a persistent instance opened without a flag
///     file and without `seed => true`. Its applier does not drain until
///     `finalize_catalogue_bootstrap/4` marks it `live`.
///   - it is `live` and holds a standing gap that only an install repairs:
///     a peer compacted history this replica never received. A live round
///     detects the gap (`frontier_gap` twice, `peer_pages_unavailable`,
///     `root_unservable_behind` three times, abstracted to one `detect`)
///     and flags a re-bootstrap (`?REBOOTSTRAP_TAB`).
///
/// The scheduler dispatches one bootstrap session at a time. The session's
/// `init` request gets one of four replies:
///
///   - `Snapshot`: the session installs, finalizes and exits `normal`. The
///     instance is `live` and holds no gap; the flag is deleted.
///   - `Busy`: the peer serves its limit. The session exits with
///     `{bootstrap_catalogue_failed, busy}`; the flag is kept.
///   - `NotReady`: an error such as `tables_not_registered` or
///     `refold_owed`. The session exits with an error.
///   - `NoSnapshot`: no applier or fused instance serves the peer's
///     projection, or its founding shard has no high-water mark.
///
/// A peer in `NoProjection` answers `NoSnapshot` forever: a bare
/// `bondy_oplog` instance with no projection. A peer not yet `up` answers
/// `NoSnapshot`: the window in which its tables have registered but its
/// projection target has not. Any other peer answers `Snapshot`, `Busy` or
/// `NotReady`.
///
/// Backoff only delays a dispatch, so the model leaves it out.
///
/// `requestKept`: a re-bootstrap that was asked for stays asked for until
/// an install.
///
/// `live`: under fairness, the instance ends `live` with no gap, and stays
/// so.
module BootstrapDispatch {
  import BootstrapDispatchTypes.*

  const PeerList: List[str]
  const NoProjection: Set[str]
  const StartLive: bool
  const MaxGaps: int
  const cfg: Cfg

  pure val Peers: Set[str] = PeerList.indices().map(i => PeerList[i])

  assume peersDistinct = PeerList.length() == Peers.size()
  assume noProjectionArePeers = NoProjection.subseteq(Peers)

  type Flag = NoFlag | Flagged(str)

  /// The peer whose session last ended without an install, since the last
  /// install (`rotateAfterRefusal` only).
  type Refuser = NoRefuser | RefusedBy(str)

  type Session = Idle | Running(str)

  // ===========================================================================
  // Functional layer
  // ===========================================================================

  /// `l` starting at the element after `q`, wrapping; `l` itself when `q`
  /// is not in it.
  pure def rotatedAfter(l: List[str], q: str): List[str] = {
    val n = l.length()
    val is = range(0, n).select(j => l[j] == q)
    if (is.length() == 0) l
    else l.slice(is[0] + 1, n).concat(l.slice(0, is[0] + 1))
  }

  /// The peers offered to a dispatch: the flagging peer first, then the
  /// rest in list order (`maybe_dispatch_rebootstrap/3`).
  pure def candidates(f: Flag): List[str] = match f {
    | NoFlag => PeerList
    | Flagged(p) => [p].concat(PeerList.select(q => q != p))
  }

  /// `First` takes the head of the candidates, or after a refusal the
  /// candidate after the peer that refused (`pick_bootstrap_peer/3`).
  /// `RoundRobin` indexes the candidates and ignores the refuser.
  pure def pick(f: Flag, x: Refuser, rr: int): str = {
    val c = candidates(f)
    match cfg.strategy {
      | First => match x {
        | NoRefuser => c[0]
        | RefusedBy(q) => rotatedAfter(c, q)[0]
      }
      | RoundRobin => c[rr % c.length()]
    }
  }

  /// The replies `p` may give.
  pure def replies(p: str, up: Set[str]): Set[Reply] =
    if (NoProjection.contains(p) or not(up.contains(p))) Set(NoSnapshot)
    else Set(Snapshot, Busy, NotReady)

  /// The session ends with an error, as the scheduler sees it.
  pure def isError(r: Reply): bool = or {
    r == NotReady,
    r == NoSnapshot and cfg.noSnapshot == AsError,
  }

  /// The flag after a session that did not install.
  pure def flagAfter(f: Flag, r: Reply): Flag =
    if (r == Busy) f
    else if (isError(r) and cfg.keepFlagOnError) f
    else NoFlag

  /// The refuser after a session that asked `p` and did not install.
  pure def refuserAfter(x: Refuser, p: str): Refuser =
    if (cfg.rotateAfterRefusal) RefusedBy(p) else x

  // ===========================================================================
  // State machine
  // ===========================================================================

  var lifecycle: Lifecycle
  var flag: Flag
  var session: Session
  var gap: bool
  var gapsLeft: int
  var up: Set[str]
  var rr: int
  var refuser: Refuser
  /// A re-bootstrap was flagged since the last install.
  var requested: bool

  action init = all {
    lifecycle' = if (StartLive) Live else PreBootstrap,
    flag' = NoFlag,
    session' = Idle,
    gap' = false,
    gapsLeft' = MaxGaps,
    up' = Set(),
    rr' = 0,
    refuser' = NoRefuser,
    requested' = false,
  }

  /// A dispatch: the instance is `pre_bootstrap`, or flagged.
  action dispatch = all {
    session == Idle,
    lifecycle == PreBootstrap or flag != NoFlag,
    session' = Running(pick(flag, refuser, rr)),
    rr' = (rr + 1) % PeerList.length(),
    lifecycle' = lifecycle, flag' = flag, gap' = gap, gapsLeft' = gapsLeft,
    up' = up, refuser' = refuser, requested' = requested,
  }

  def runningPeer(p: str): bool = session == Running(p)

  /// The peer serves its snapshot, and the session installs and finalizes.
  action install = all {
    Peers.exists(p => runningPeer(p) and replies(p, up).contains(Snapshot)),
    lifecycle' = Live,
    gap' = false,
    flag' = NoFlag,
    session' = Idle,
    requested' = false,
    refuser' = NoRefuser,
    gapsLeft' = gapsLeft, up' = up, rr' = rr,
  }

  /// The peer gives a reply other than `Snapshot`.
  action refuse(p: str, r: Reply): bool = all {
    runningPeer(p),
    r != Snapshot,
    replies(p, up).contains(r),
    flag' = flagAfter(flag, r),
    refuser' = refuserAfter(refuser, p),
    session' = Idle,
    lifecycle' = lifecycle, gap' = gap, gapsLeft' = gapsLeft, up' = up,
    rr' = rr, requested' = requested,
  }

  action refuseAny = {
    nondet p = Peers.oneOf()
    nondet r = Set(Busy, NotReady, NoSnapshot).oneOf()
    refuse(p, r)
  }

  /// A peer compacts history this live replica never received.
  action compact = all {
    lifecycle == Live,
    not(gap),
    gapsLeft > 0,
    gap' = true,
    gapsLeft' = gapsLeft - 1,
    lifecycle' = lifecycle, flag' = flag, session' = session, up' = up,
    rr' = rr, refuser' = refuser, requested' = requested,
  }

  /// A live round against `p` detects the gap and flags a re-bootstrap.
  /// No live round runs while a bootstrap is in flight.
  action detect(p: str): bool = all {
    lifecycle == Live,
    gap,
    flag == NoFlag,
    session == Idle,
    flag' = Flagged(p),
    requested' = true,
    lifecycle' = lifecycle, session' = session, gap' = gap,
    gapsLeft' = gapsLeft, up' = up, rr' = rr, refuser' = refuser,
  }

  action detectAny = {
    nondet p = Peers.oneOf()
    detect(p)
  }

  /// `p`'s projection target registers.
  action peerUp(p: str): bool = all {
    not(up.contains(p)),
    up' = up.union(Set(p)),
    lifecycle' = lifecycle, flag' = flag, session' = session, gap' = gap,
    gapsLeft' = gapsLeft, rr' = rr, refuser' = refuser,
    requested' = requested,
  }

  action peerUpAny = {
    nondet p = Peers.oneOf()
    peerUp(p)
  }

  action step = any {
    dispatch,
    install,
    refuseAny,
    compact,
    detectAny,
    peerUpAny,
  }

  // ===========================================================================
  // Properties
  // ===========================================================================

  val vars = (lifecycle, flag, session, gap, gapsLeft, up, rr, refuser, requested)

  /// A re-bootstrap that was asked for is still asked for, until an
  /// install.
  val requestKept = requested implies flag != NoFlag

  val converged = lifecycle == Live and not(gap)

  temporal eventuallyConverged = eventually(always(converged))

  /// The scheduler ticks, sessions end, live rounds run and peers come up.
  /// A peer that can serve and is asked infinitely often serves at some
  /// point: the fairness on `install` is strong, since `refuse` is enabled
  /// whenever `install` is.
  temporal fairness = and {
    weakFair(dispatch, vars),
    weakFair(refuseAny, vars),
    strongFair(install, vars),
    weakFair(detectAny, vars),
    weakFair(peerUpAny, vars),
  }

  temporal live = fairness implies eventuallyConverged

  /// Non-vacuity probe for `live`: a counterexample is a behaviour that
  /// satisfies `fairness`. Expected to be violated wherever `live` holds.
  temporal noFairRun = fairness implies false
}
