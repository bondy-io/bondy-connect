%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_rbac_group).
-moduledoc """
Groups: the named roles a realm grants permissions to, and the inheritance
edges between them.

A group is a role. Permissions are granted to it rather than to each user, and a
group may name parent groups in its `groups` property, so a user's effective
permissions are the transitive closure over that graph. The graph must stay
acyclic — `topsort/1` is what establishes that — because `bondy_rbac` resolves
it eagerly when building an authorization context.

**A group does not know its members.** Membership is a relation of its own,
`security_group_members`, read and written through `bondy_rbac_user`; this
module owns the group's identity and its parent edges. `members/3` reads that
relation, and the group's own cell says nothing about who belongs to it.

Every realm has a synthetic `anonymous` group that is never stored. It heads
every listing and is returned by `lookup/2` without a read.

Every realm also has two built-in groups, `resource_owners` and
`api_clients`, the roles OAuth2 resource owners and API clients join. They are
never written. A group stored under either name, in the realm or in its
prototype, takes precedence, so the built-in behaves as a group inherited from a
prototype every realm has: the listings do not show it, and `update/3` and
`remove/3` act on a stored group only. `lookup/2` returns it unless the
prototype stores the name, and `resolve/3` says where a name resolves.

Start from `new/1` and `add/3` to define a group, `add_group/3` to add a parent
edge, and `members/3` to page through its members.

## Names are case-sensitive

Group names are stored casefolded and nothing here folds them for you. Pass
inputs through `normalise_name/1`, or a group written under one spelling will
not be found under another.

## Storage

Each group is one cell in the durable `security_groups` table, banded by realm
and keyed by name. Changing a group's parents changes what its members may do
without touching any grant, so both the local write path and the merge of a
peer's write invalidate this node's cached authorization contexts for the realm.
""".
-include_lib("bondy_wamp/include/bondy_wamp.hrl").
-include("bondy.hrl").
-include("bondy_db_tables.hrl").

-define(VALIDATOR, #{
    <<"name">> => #{
        alias => name,
        key => name,
        required => true,
        allow_null => false,
        allow_undefined => false,
        datatype => binary,
        validator => fun bondy_data_validators:strict_groupname/1
    },
    <<"groups">> => #{
        alias => groups,
        key => groups,
        allow_null => false,
        allow_undefined => false,
        required => true,
        default => [],
        datatype => {list, binary},
        validator => fun bondy_data_validators:groupnames/1
    },
    <<"meta">> => #{
        alias => meta,
        key => meta,
        allow_null => false,
        allow_undefined => false,
        required => true,
        datatype => map,
        default => #{}
    }
}).

-define(UPDATE_VALIDATOR, #{
    <<"groups">> => #{
        alias => groups,
        key => groups,
        allow_null => false,
        allow_undefined => false,
        required => false,
        datatype => {list, binary},
        validator => fun bondy_data_validators:groupnames/1
    },
    <<"meta">> => #{
        alias => meta,
        key => meta,
        allow_null => false,
        allow_undefined => false,
        required => false,
        datatype => map
    }
}).

-define(ANONYMOUS,
    type_and_version(#{
        name => anonymous,
        groups => [],
        meta => #{}
    })
).

%% The `meta` is the one 1.2.1's API Gateway wrote, kept byte for byte: a
%% member's metadata merges it (`bondy_rbac:do_get_metadata/3`).
-define(BUILT_IN_GROUPS, #{
    <<"resource_owners">> => #{
        name => <<"resource_owners">>,
        groups => [],
        meta => #{
            <<"description">> =>
                <<"A group of entities capable of granting access to a protected resource. When the resource owner is a person, it is referred to as an end-user.">>
        }
    },
    <<"api_clients">> => #{
        name => <<"api_clients">>,
        groups => [],
        meta => #{
            <<"description">> =>
                <<"A group of applications making protected resource requests through Bondy API Gateway by themselves or on behalf of a Resource Owner.">>
        }
    }
}).

-define(TYPE, group).
-define(VERSION, <<"1.1">>).

-type t() :: #{
    type := group,
    version := binary(),
    name := binary() | anonymous,
    groups := [binary()],
    meta => #{binary() => any()}
}.

-type external() :: t().
-type name() :: binary() | anonymous | all.
-type add_opts() :: #{
    %% `true` when applying declarative config (idempotent write, no lifecycle
    %% event) — see `bondy_realm:apply_config/0`.
    declarative => boolean(),
    actor_id => term(),
    if_exists => fail | update
}.
-type add_error() ::
    {no_such_realm, uri()}
    | reserved_name
    | already_exists.

-export_type([t/0]).
-export_type([external/0]).
-export_type([name/0]).

%% API
-export([add/2]).
-export([add/3]).
-export([add_group/3]).
%% Exported for the legacy-backup import translator (bondy_export): upgrades a
%% pre-v1.1 proplist group value (or passes a current map through).
-export([from_term/1]).
-export([add_groups/3]).
-export([exists/2]).
-export([fetch/2]).
-export([groups/1]).
-export([is_member/2]).
-export([list/1]).
-export([page/3]).
-export([page_fingerprint/1]).
-export([lookup/2]).
-export([lookup/3]).
-export([members/3]).
-export([meta/1]).
-export([name/1]).
-export([new/1]).
-export([normalise_name/1]).
-export([remove/2]).
-export([remove/3]).
-export([remove_all/2]).
-export([remove_group/3]).
-export([remove_groups/3]).
-export([resolve/3]).
-export([to_external/1]).
-export([topsort/1]).
-export([unknown/2]).
-export([update/3]).

%% =============================================================================
%% API
%% =============================================================================

-doc """
Returns a validated group built from `Data`.

`name` is required and must be a valid, non-reserved group name; `groups` — the
parent list — defaults to empty. Raises on invalid input. The result is not
persisted; pass it to `add/3`.
""".
-spec new(Data :: map()) -> Group :: t().

new(Data) ->
    type_and_version(maps_utils:validate(Data, ?VALIDATOR)).

-doc "Returns the group names the user's username.".
-spec name(t()) -> name().

name(#{name := Val}) -> Val.

-doc "Returns the group names the user `User` is member of.".
-spec groups(t()) -> [name()].

groups(#{groups := Val}) -> Val.

-doc """
Returns `true` if group `Group` is a member of the group named `Name`.
Otherwise returns `false`.
""".
-spec is_member(Name :: name(), Group :: t()) -> boolean().

is_member(Name0, #{type := ?TYPE, groups := Val}) ->
    Name = normalise_name(Name0),
    Name == all orelse lists:member(Name, Val).

-doc "Returns the metadata map associated with the group `Group`.".
-spec meta(Group :: t()) -> map().

meta(#{type := ?TYPE, meta := Val}) -> Val.

-doc """
Adds group `Group` to realm `RealmUri`. Equivalent to `add/3` with default
options.
""".
-spec add(uri(), t()) -> {ok, t()} | {error, any()}.

add(RealmUri, Group) ->
    add(RealmUri, Group, #{}).

-doc """
Adds a new group or updates an existing one.
This change is globally replicated.
""".
-spec add(RealmUri :: uri(), Group :: t(), Opts :: add_opts()) ->
    {ok, t()} | {error, add_error()}.

add(RealmUri, #{type := ?TYPE, name := Name} = Group, Opts) ->
    IfExists = maps:get(if_exists, Opts, fail),

    try
        %% A group needs its realm: one stored under a missing realm would be
        %% inherited by a realm created later with that URI
        %% (`bondy_rbac_SUITE:an_add_needs_its_realm`).
        bondy_realm:exists(RealmUri) orelse throw({no_such_realm, RealmUri}),
        do_add(RealmUri, Group, Opts)
    catch
        throw:already_exists when IfExists == update ->
            update(RealmUri, Name, Group);
        throw:already_exists ->
            {error, already_exists};
        throw:Reason ->
            {error, Reason}
    end.

-doc """
Name cannot be a reserved name. See `bondy_rbac:is_reserved_name/1`.
""".
-spec update(RealmUri :: uri(), Name :: binary(), Data :: map()) ->
    {ok, NewGroup :: t()} | {error, any()}.

update(RealmUri, Name, Data0) when is_binary(Name) ->
    %% TODO validate that we are not updating a prototype group, if so raise a
    %% {operation_not_allowed}
    try
        Data = maps_utils:validate(Data0, ?UPDATE_VALIDATOR),

        ok = not_reserved_name_check(Name),

        case do_get(RealmUri, Name) of
            undefined ->
                throw(unknown_group);
            Group ->
                NewGroup = maps:merge(from_term({Name, Group}), Data),

                %% Throws an exception if any group does not exist in RealmUri
                %% or in its prototype
                ok = group_exists_check(RealmUri, maps:get(groups, NewGroup)),

                ok = store(RealmUri, Name, NewGroup, #{}),
                {ok, NewGroup}
        end
    catch
        throw:Reason ->
            {error, Reason}
    end.

-doc """
Adds group named `Groupname` to groups `Groups` in realm with uri `RealmUri`.
""".
-spec add_group(
    RealmUri :: uri(),
    Groups :: all | t() | list(t()) | name() | list(name()),
    Groupname :: name()
) -> ok | {error, Reason :: any()}.

add_group(RealmUri, Groups, Groupname) ->
    add_groups(RealmUri, Groups, [Groupname]).

-doc """
Adds groups `Groupnames` to groups `Groups` in realm with uri `RealmUri`.

Returns `{error, unknown_group}` for a group the realm does not store, and the
refusal of `update/3` for a group whose new parents it refuses. Over a list of
groups, the list clause of `update_groups/4` updates them in order, so the
groups before the refused one stay updated.
""".
-spec add_groups(
    RealmUri :: uri(),
    Groups :: all | t() | list(t()) | name() | list(name()),
    Groupnames :: [name()]
) -> ok | {error, Reason :: any()}.

add_groups(RealmUri, Groups, Groupnames) ->
    Fun = fun(Current, ToAdd) ->
        sets:to_list(
            sets:union(
                sets:from_list(Current),
                sets:from_list(ToAdd)
            )
        )
    end,
    try
        update_groups(RealmUri, Groups, Groupnames, Fun)
    catch
        throw:Reason ->
            {error, Reason}
    end.

-doc """
Removes groups `Groupnames` from groups `Groups` in realm with uri `RealmUri`.
""".
-spec remove_group(
    RealmUri :: uri(),
    Groups :: all | t() | list(t()) | name() | list(name()),
    Groupname :: name()
) -> ok | {error, Reason :: any()}.

remove_group(RealmUri, Groups, Groupname) ->
    remove_groups(RealmUri, Groups, [Groupname]).

-doc """
Removes groups `Groupnames` from groups `Groups` in realm with uri `RealmUri`.

Answers as `add_groups/3` does.
""".
-spec remove_groups(
    RealmUri :: uri(),
    Groups :: all | t() | list(t()) | name() | list(name()),
    Groupnames :: [name()]
) -> ok | {error, Reason :: any()}.

remove_groups(RealmUri, Groups, Groupnames) ->
    Fun = fun(Current, ToRemove) ->
        Current -- ToRemove
    end,
    try
        update_groups(RealmUri, Groups, Groupnames, Fun)
    catch
        throw:Reason ->
            {error, Reason}
    end.

-doc """
Removes group `Name` from `RealmUri`. Equivalent to `remove/3` with default
options.
""".
-spec remove(uri(), binary() | map()) ->
    ok | {error, Reason :: any()}.

remove(RealmUri, Name) ->
    remove(RealmUri, Name, #{}).

-doc """
Removes group `Name` from `RealmUri`, together with everything that referred to
it: its grants, its members' memberships, and its appearance in any other
group's parent list.

The name becomes free, and nothing a later group of the same name inherits comes
from this one. Returns `{error, unknown_group}` for a group that does not exist
and `{error, reserved_name}` for a reserved one. Returns
the refusal of a member's or a child group's update when either cannot be
stored without the group, such as `{error, {no_such_groups, Names}}` when its
other groups `Names` no longer exist
(`bondy_rbac_SUITE:a_refused_parent_change_answers_an_error`); a member's
refusal is whatever `bondy_rbac_user:update/4` answers. The grants and the
members drained before the refusal stay removed.
""".
-spec remove(uri(), binary() | map(), map()) ->
    ok | {error, Reason :: any()}.

remove(RealmUri, #{type := ?TYPE, name := Name}, Opts) ->
    remove(RealmUri, Name, Opts);
remove(RealmUri, Name, _Opts) ->
    try
        ok = not_reserved_name_check(Name),
        ok = exists_check(RealmUri, Name),

        %% delete any associated grants, so if a group with the same name
        %% is added again, they don't pick up these grants
        ok = bondy_rbac:revoke_group(RealmUri, Name),

        %% Delete the group out of any user's or group's `groups` property.
        %% For USERS this drains the group's members via the `by_group`
        %% reverse index (O(members-of-G)) instead of scanning every user in
        %% the realm. For GROUPS (parent-of relationships) there is no reverse
        %% index, so it reads every group, and writes and announces only the
        %% groups whose parents, as `update/3` would store them, change
        %% (`update_groups/4`; `bondy_rbac_SUITE:
        %% deleting_a_group_writes_only_its_children`).
        ok = bondy_rbac_user:remove_group_from_members(RealmUri, Name),
        case remove_group(RealmUri, all, Name) of
            ok -> ok;
            {error, Refusal} -> throw(Refusal)
        end,

        ok = bondy_db:apply(table(), RealmUri, Name, clear),
        do_on_delete(RealmUri, Name)
    catch
        throw:Reason ->
            {error, Reason}
    end.

-doc """
Removes all groups that beloong to realm `RealmUri`.
If the option `dirty` is set to `true` this removes the groups directly from
store (triggering a broadcast to other Bondy nodes). If set to `false` (the
default) then for each group the function `remove/2` is called.

Use `dirty` with a value of `true` only when you are removing the realm
entirely.
""".
-spec remove_all(uri(), #{dirty => boolean()}) -> ok.

remove_all(RealmUri, Opts) ->
    Dirty = maps:get(dirty, Opts, false),
    Table = table(),
    %% Stream every group cell through a bounded keyset fold instead of
    %% materialising the whole realm. Deleting behind a forward keyset cursor is
    %% safe — cleared cells drop out of the next page.
    {ok, ok} = bondy_relation:fold(
        raw_relation(Table),
        RealmUri,
        fun({Name, _V}, ok) ->
            _ =
                case Dirty of
                    true ->
                        %% Realm teardown: clear the cell and fire the same
                        %% per-group delete event `remove/3` fires.
                        ok = bondy_db:apply(Table, RealmUri, Name, clear),
                        do_on_delete(RealmUri, Name);
                    false ->
                        remove(RealmUri, Name, Opts)
                end,
            ok
        end,
        ok
    ),
    ok.

-doc """
Returns group `Name` of realm `RealmUri`, or `{error, not_found}`.

Note the shape: the group is returned bare, not wrapped in an `ok` tuple. The
name `anonymous` resolves to the synthetic group every realm has, without a
read. `resource_owners` and `api_clients`, when the realm stores neither,
resolve to the built-in group, unless the realm's prototype stores the name:
then the answer is `{error, not_found}` and the caller reads the prototype, as
for any group the prototype defines. Only for those two names does this read
the realm record, to find the prototype; a URI with no realm has none.
""".
-spec lookup(uri(), list() | binary()) -> t() | {error, not_found}.

lookup(RealmUri, Name) ->
    do_lookup(
        RealmUri,
        fun() ->
            case bondy_realm:lookup(RealmUri) of
                {ok, Realm} -> bondy_realm:prototype_uri(Realm);
                {error, not_found} -> undefined
            end
        end,
        Name
    ).

-doc """
As `lookup/2`, for a caller that already holds the realm's prototype `ProtoUri`
(`undefined` when it has none), so the realm record is not read.
""".
-spec lookup(uri(), optional(uri()), list() | binary()) ->
    t() | {error, not_found}.

lookup(RealmUri, ProtoUri, Name) ->
    do_lookup(RealmUri, fun() -> ProtoUri end, Name).

-doc """
Says where group `Name` of realm `RealmUri`, whose prototype is `ProtoUri`
(`undefined` when it has none), resolves: `realm` for a group the realm stores
(and `anonymous`), `built_in` for `resource_owners` or `api_clients` when
neither the realm nor the prototype stores it, and `prototype` otherwise, where
the caller looks next as for any inherited group. Only for the two built-in
names is the prototype read.
""".
-spec resolve(uri(), optional(uri()), name()) -> realm | prototype | built_in.

resolve(RealmUri, ProtoUri, Name0) ->
    Name = normalise_name(Name0),
    case Name =:= anonymous orelse do_get(RealmUri, Name) =/= undefined of
        true -> realm;
        false -> resolve_unstored(ProtoUri, Name)
    end.

-doc """
Returns group `Name` of realm `RealmUri`, raising `not_found` when there is
none. The raising counterpart of `lookup/2`.
""".
-spec fetch(uri(), list() | binary()) -> t() | no_return().

fetch(RealmUri, Name) ->
    case lookup(RealmUri, Name) of
        {error, not_found} -> error(not_found);
        Group -> Group
    end.

-doc "Whether realm `RealmUri` has a group named `Name`.".
-spec exists(uri(), list() | binary()) -> boolean().

exists(RealmUri, Name) ->
    case lookup(RealmUri, Name) of
        {error, not_found} -> false;
        _ -> true
    end.

-doc """
Returns every group of `RealmUri`, in groupname order.

The synthetic `anonymous` group heads the list and is not stored, so a realm
that declares no groups still lists one. Groups inherited from the realm's
prototype are not included.
""".
-spec list(uri()) -> list(t()).

list(RealmUri) ->
    %% TODO We SHOULD list the realm's prototype groups as well (and
    %% potentially marking them with a flag)
    %%
    %% A bounded keyset fold streams the groups. The relation is `global`
    %% because the caller sees groupname order, and `bondy_relation:fold/4`
    %% follows the mode. The default `partition` mode would change that order.
    %% The cost is one read per shard per row.
    {ok, Acc} = bondy_relation:fold(
        relation(global),
        RealmUri,
        fun(Group, A) -> [Group | A] end,
        []
    ),
    [?ANONYMOUS | lists:reverse(Acc)].

-doc """
Returns one keyset page of the groups of `RealmUri`. `Cursor` is the `next` of
a prior page, decoded with `page_fingerprint/1`. It is `undefined` for the
first page.

The synthetic `anonymous` group is on the first page only, before the stored
groups, and it counts against `Limit`. The stored groups follow in storage
order within each shard, as `bondy_relation` pages them. For a cursor whose
position `page/3` does not mint, it returns `{error, stale | malformed}`.
""".
-spec page(
    RealmUri :: uri(),
    Limit :: pos_integer(),
    Cursor :: bondy_pagination:cursor() | undefined
) -> {ok, bondy_pagination:result_set()} | {error, term()}.

page(RealmUri, 1, undefined) ->
    %% `anonymous` fills the page. A read of one stored row tells whether a
    %% page follows, so `has_more` stays exact.
    case bondy_relation:list(relation(), RealmUri, #{limit => 1}) of
        {ok, #{values := []}} ->
            {ok, bondy_pagination:result([?ANONYMOUS], undefined)};
        {ok, #{values := [_]}} ->
            {ok,
                bondy_pagination:result(
                    [?ANONYMOUS], page_cursor(RealmUri, start)
                )};
        {error, _} = Error ->
            Error
    end;
page(RealmUri, Limit, undefined) when is_integer(Limit), Limit > 1 ->
    stored_page(RealmUri, Limit - 1, undefined, [?ANONYMOUS]);
page(RealmUri, Limit, Cursor) when is_integer(Limit), Limit > 0 ->
    %% The cursor of the stored relation travels as its wire text. So the
    %% decoder that checks every cursor checks this one too.
    case bondy_pagination:payload(Cursor) of
        start ->
            stored_page(RealmUri, Limit, undefined, []);
        {relation, Text} when is_binary(Text) ->
            Fingerprint = bondy_relation:fingerprint(relation(), RealmUri),
            case bondy_pagination:decode_cursor(Fingerprint, Text) of
                {ok, Resume} -> stored_page(RealmUri, Limit, Resume, []);
                {error, _} = Error -> Error
            end;
        Payload when Payload =/= start ->
            {error, malformed}
    end.

-doc """
Returns the fingerprint of every cursor that `page/3` mints for `RealmUri`.
The fingerprint covers the fingerprint of the stored relation. So a cursor of
another realm is `stale`, and so is a cursor minted before a re-shard of the
group table.
""".
-spec page_fingerprint(RealmUri :: uri()) -> binary().

page_fingerprint(RealmUri) ->
    bondy_pagination:source_fingerprint(
        {?MODULE, page, bondy_relation:fingerprint(relation(), RealmUri)}
    ).

-doc """
Lists the usernames of the members of group `Name` in realm `RealmUri`,
paginated — the reverse direction of the `member` relation.

Delegates to `bondy_rbac_user:list_members/3`, which reads the substrate
`by_group` index (bounded, realm-scoped) rather than scanning the realm's
users. `Opts` carries `limit` and `cursor`; returns `{Usernames,
Continuation}` (`Continuation` is `undefined` at the end). The read is
eventually-consistent with `user.groups`.
""".
-spec members(RealmUri :: uri(), Name :: name(), Opts :: map()) ->
    {[bondy_rbac_user:username()], Continuation :: binary() | undefined}.

members(RealmUri, Name, Opts) ->
    bondy_rbac_user:list_members(RealmUri, Name, Opts).

-doc "Returns the external representation of the Group.".
-spec to_external(Group :: t()) -> external().

to_external(#{type := ?TYPE, version := ?VERSION} = Group) ->
    Group.

-doc """
Takes a list of groupnames and returns any that can't be found on the realm
identified by `RealmUri` or in its prototype (if set).
""".
-spec unknown(RealmUri :: uri(), Names :: [binary()]) ->
    Unknown :: [binary()].

unknown(_, []) ->
    [];
unknown(RealmUri, Names) ->
    case do_unknown(RealmUri, Names) of
        [] ->
            [];
        Unknown ->
            case bondy_realm:prototype_uri(RealmUri) of
                undefined ->
                    Unknown;
                ProtoUri ->
                    %% Inheritance is only one level so we avoid recursion
                    do_unknown(ProtoUri, Unknown)
            end
    end.

-doc """
Creates a directed graph of the groups `Groups` by traversing the group
membership relationship and computes the topological ordering of the
groups if such ordering exists.  Otherwise returns `Groups` unmodified.
Fails with `{cycle, Path :: [name()]}` exception if the graph directed graph
has cycles of length two or more.

This function doesn't fetch the definition of the groups in each group
`groups` property.
""".
-spec topsort([t()]) -> [t()].

topsort(L) when length(L) =< 1 ->
    L;
topsort(Groups) ->
    Graph = digraph:new([acyclic]),

    try
        _ = precedence_graph(Groups, Graph),

        case digraph_utils:topsort(Graph) of
            false ->
                Groups;
            Vertices ->
                lists:reverse(
                    lists:foldl(
                        fun(V, Acc) ->
                            case digraph:vertex(Graph, V) of
                                {_, []} -> Acc;
                                {_, #{type := ?TYPE} = G} -> [G | Acc]
                            end
                        end,
                        [],
                        Vertices
                    )
                )
        end
    catch
        throw:{cycle, _} = Reason ->
            error(Reason)
    after
        digraph:delete(Graph)
    end.

-doc """
Returns `Term` in the form group names are stored in: casefolded, with the
reserved names `all` and `anonymous` as atoms whichever way they were written.

Every read and write path folds names this way, so a caller supplying a name
from outside Bondy should fold it here first. Raises `badarg` for anything that
is not a binary or a reserved name.
""".
-spec normalise_name(Term :: name()) -> name() | no_return().

normalise_name(all) ->
    all;
normalise_name(anonymous) ->
    anonymous;
normalise_name(<<"all">>) ->
    all;
normalise_name(<<"anonymous">>) ->
    anonymous;
normalise_name(Term) when is_binary(Term) ->
    string:casefold(Term);
normalise_name(_) ->
    error(badarg).

%% =============================================================================
%% PRIVATE
%% =============================================================================

%% @private
%% The published `security_groups` table handle, or an error when the catalogue
%% has not provisioned it yet.
table() ->
    case bondy_namespace_catalog:table(?BONDY_DB_GROUP_TAB) of
        undefined -> error(security_groups_table_unavailable);
        Table -> Table
    end.

%% @private
%% A page of stored groups after `Resume`, behind `Head`. The cursor of the
%% relation travels inside the cursor of this module. The cursor of this
%% module also says `start` when only `anonymous` has been sent.
stored_page(RealmUri, Limit, Resume, Head) ->
    Opts = #{limit => Limit, cursor => Resume},
    case bondy_relation:list(relation(), RealmUri, Opts) of
        {ok, #{values := Groups, next := undefined}} ->
            {ok, bondy_pagination:result(Head ++ Groups, undefined)};
        {ok, #{values := Groups, next := Next}} ->
            {ok,
                bondy_pagination:result(
                    Head ++ Groups,
                    page_cursor(
                        RealmUri,
                        {relation, bondy_pagination:encode_cursor(Next)}
                    )
                )};
        {error, _} = Error ->
            Error
    end.

%% @private
page_cursor(RealmUri, Payload) ->
    bondy_pagination:new_cursor(page_fingerprint(RealmUri), Payload).

%% @private
%% The `security_groups` table as a paginatable relation of group records.
relation() ->
    relation(partition).

%% @private
%% `Mode` fixes how a page (`list/3`) and a whole-relation stream (`fold/4`)
%% are assembled — see `bondy_relation`. `partition` reads each row once and
%% is not globally sorted; `global` scatter-merges for groupname order.
relation(Mode) ->
    bondy_relation:new(?BONDY_DB_GROUP_TAB, #{
        table => table(),
        decode => fun decode_group_row/1,
        mode => Mode
    }).

%% @private
decode_group_row({Name, V, _Hlc}) when is_map(V) ->
    {ok, from_term({Name, V})};
decode_group_row(_) ->
    skip.

%% @private
%% Every group cell as `{Name, RawValue}` — for whole-table maintenance
%% (`remove_all/2`) that works from the storage key.
raw_relation(Table) ->
    bondy_relation:new(?BONDY_DB_GROUP_TAB, #{
        table => Table,
        decode => fun decode_raw_row/1
    }).

%% @private
decode_raw_row({Name, V, _Hlc}) when is_map(V) ->
    {ok, {Name, V}};
decode_raw_row(_) ->
    skip.

%% @private
%% `ProtoFun` answers the prototype, read only for a built-in name the realm
%% does not store. A built-in name the prototype stores answers `not_found`, so
%% the callers read the prototype and a stored group wins over the built-in
%% (`bondy_rbac_SUITE:a_prototype_oauth2_group_wins`).
do_lookup(RealmUri, ProtoFun, Name0) ->
    Name = normalise_name(Name0),
    case Name == anonymous of
        true ->
            ?ANONYMOUS;
        false ->
            case do_get(RealmUri, Name) of
                undefined when is_map_key(Name, ?BUILT_IN_GROUPS) ->
                    case resolve_unstored(ProtoFun(), Name) of
                        built_in ->
                            type_and_version(maps:get(Name, ?BUILT_IN_GROUPS));
                        prototype ->
                            {error, not_found}
                    end;
                undefined ->
                    {error, not_found};
                Value ->
                    from_term({Name, Value})
            end
    end.

%% @private
%% Where a name the realm does not store resolves. The prototype is read only
%% for a built-in name.
resolve_unstored(ProtoUri, Name) when is_map_key(Name, ?BUILT_IN_GROUPS) ->
    case ProtoUri =/= undefined andalso do_get(ProtoUri, Name) =/= undefined of
        true -> prototype;
        false -> built_in
    end;
resolve_unstored(_, Name) when not is_map_key(Name, ?BUILT_IN_GROUPS) ->
    prototype.

%% @private
%% Reads a cell, returning the bare value, or `undefined` when the cell is
%% absent or cleared — the two are indistinguishable to callers by design.
do_get(RealmUri, Name) ->
    case bondy_db:read(table(), RealmUri, Name) of
        {ok, {Value, _Hlc}} -> Value;
        {error, not_found} -> undefined
    end.

%% @private
%% The group lifecycle events, published inline from the write and delete
%% chokepoints (`store/4`, `remove/3`, `remove_all/2`). A peer's merged write
%% does not reach here; the invalidation it needs is wired through the
%% merge-side reactor instead.
-spec do_on_update(uri(), name(), IsCreate :: boolean()) -> ok.

do_on_update(RealmUri, Name, true) ->
    bondy_event_manager:notify({[bondy, rbac, group, added], RealmUri, Name}),
    ok;
do_on_update(RealmUri, Name, false) ->
    bondy_event_manager:notify({[bondy, rbac, group, updated], RealmUri, Name}),
    ok.

-spec do_on_delete(uri(), name()) -> ok.

do_on_delete(RealmUri, Name) ->
    bondy_event_manager:notify({[bondy, rbac, group, deleted], RealmUri, Name}),
    ok.

%% @private
do_add(RealmUri, #{type := ?TYPE, name := Name} = Group, Opts) ->
    %% This should have been validated before but just to avoid any issues
    %% we do it again.
    ok = not_reserved_name_check(Name),
    ok = group_exists_check(RealmUri, maps:get(groups, Group)),

    %% We skip the existence check when applying declarative config (overwrite).
    Declarative = maps:get(declarative, Opts, false),
    Declarative == true orelse not_exists_check(RealmUri, Name),

    case store(RealmUri, Name, Group, Opts) of
        ok ->
            {ok, Group};
        Error ->
            Error
    end.

%% @private
store(RealmUri, Name, Group, #{declarative := true}) ->
    %% Declarative config apply: write WITHOUT firing the lifecycle event,
    %% and only when the value changes. Re-reading the same config on every
    %% boot must not re-stamp the group cell with a fresh HLC. The RBAC
    %% invalidation is not a lifecycle side-effect, so it runs here too; an
    %% unchanged config reconciles to no write.
    invalidate_rbac_on(
        bondy_db:reconcile(table(), RealmUri, Name, Group), RealmUri
    );
store(RealmUri, Name, Group, _) ->
    %% The previous value distinguishes a create from an update, which is the
    %% only difference between the two lifecycle events.
    Old = do_get(RealmUri, Name),
    ok = invalidate_rbac_on(
        bondy_db:apply(table(), RealmUri, Name, {set, Group}), RealmUri
    ),
    do_on_update(RealmUri, Name, Old == undefined).

%% @private
%% A group's `groups` property is its parent list — the role-inheritance edge —
%% and `bondy_rbac:get_context/2` bakes the grants that edge resolves to into
%% the cached context. So a group write changes what a live session is
%% authorized to do, exactly as a grant or membership write does, and gets the
%% same in-place re-evaluation (§9.5): no teardown, the next authorize re-walks
%% the group graph.
%%
%% Realm-wide and unconditional on a successful write. Narrowing it to "only
%% when the parents changed" would need an old/new comparison whose failure
%% mode is a missed revocation; over-invalidating costs one lazy rebuild. This
%% mirrors `bondy_rbac:invalidate_sessions_on/2`, which is deliberately
%% realm-wide for the same reason. Group DELETION is already covered — it goes
%% through `bondy_rbac:revoke_group/2`, which invalidates.
invalidate_rbac_on(ok, RealmUri) ->
    bondy_session_manager:invalidate_rbac_all(RealmUri);
invalidate_rbac_on(Other, _RealmUri) ->
    Other.

%% @private
-doc "Doesn't take into account realm inheritance.".
exists_check(RealmUri, Name) ->
    case do_get(RealmUri, Name) of
        undefined -> throw(unknown_group);
        _ -> ok
    end.

%% @private
-doc "Doesn't take into account realm inheritance".
not_exists_check(RealmUri, Name) ->
    case do_get(RealmUri, Name) of
        undefined -> ok;
        _ -> throw(already_exists)
    end.

%% @private
-doc "Takes into account realm inheritance".
group_exists_check(RealmUri, Groups) ->
    %% Takes into account realm inheritance as it uses unknown
    case unknown(RealmUri, Groups) of
        [] ->
            ok;
        Unknown ->
            throw({no_such_groups, Unknown})
    end.

%% @private
-doc "Takes into account realm inheritance".
do_unknown(RealmUri, Names) ->
    ordsets:fold(
        fun
            (all, Acc) ->
                Acc;
            (anonymous, Acc) ->
                Acc;
            (Name, Acc) when is_map_key(Name, ?BUILT_IN_GROUPS) ->
                Acc;
            (Name, Acc) ->
                case do_get(RealmUri, Name) of
                    undefined -> [Name | Acc];
                    _ -> Acc
                end
        end,
        [],
        ordsets:from_list(Names)
    ).

%% @private
not_reserved_name_check(Term) ->
    not bondy_rbac:is_reserved_name(Term) orelse throw(reserved_name),
    ok.

-doc """
Exported for legacy-backup import: upgrade a pre-v1.1 proplist group
value to the current map (or pass a current map through).
""".
from_term({Name, PList}) when is_list(PList) ->
    Group0 = maps:from_list(
        lists:keymap(fun erlang:binary_to_existing_atom/1, 1, PList)
    ),
    %% Prev to v1.1 we removed the name (key) from the payload (value).
    Group = maps:put(name, Name, Group0),
    type_and_version(Group);
from_term({_, #{type := ?TYPE, version := ?VERSION} = Group}) ->
    Group.

%% @private
type_and_version(Group) ->
    Group#{
        version => ?VERSION,
        type => group
    }.

%% @private
-spec update_groups(
    RealmUri :: uri(),
    Groups :: all | t() | list(t()) | name() | list(name()),
    Groupnames :: [name()],
    Fun :: fun((list(), list()) -> list())
) -> ok | no_return().

update_groups(RealmUri, all, Groupnames, Fun) ->
    %% Bounded keyset fold over every group record — replaces a full-realm
    %% materialise.
    {ok, ok} = bondy_relation:fold(
        relation(),
        RealmUri,
        fun(Group, ok) -> update_groups(RealmUri, Group, Groupnames, Fun) end,
        ok
    ),
    ok;
update_groups(RealmUri, Groups, Groupnames, Fun) when is_list(Groups) ->
    _ = [update_groups(RealmUri, Group, Groupnames, Fun) || Group <- Groups],
    ok;
update_groups(
    RealmUri, #{type := ?TYPE, name := Name} = Group, Groupnames, Fun
) when
    is_function(Fun, 2)
->
    Current = maps:get(groups, Group),
    New = Fun(Current, Groupnames),
    %% A group whose parents, as `update/3` would store them, are the ones it
    %% has is not written, so there is no event and nothing to replicate.
    %% `invalidate_rbac_on/2` stays unconditional on every write; a skip makes
    %% no write, so the cell, and what sessions may do, is unchanged
    %% (`bondy_rbac_SUITE:a_parent_change_that_changes_nothing_writes_nothing`).
    Unchanged =
        case bondy_data_validators:groupnames(New) of
            {ok, Stored} ->
                lists:usort(Stored) =:= lists:usort(Current);
            false ->
                false
        end,
    case Unchanged of
        true ->
            ok;
        false ->
            case update(RealmUri, Name, #{groups => New}) of
                {ok, _} -> ok;
                {error, Reason} -> throw(Reason)
            end
    end;
update_groups(RealmUri, GroupName, Groupnames, Fun) when is_binary(GroupName) ->
    case lookup(RealmUri, GroupName) of
        {error, not_found} ->
            throw(unknown_group);
        Group ->
            update_groups(RealmUri, Group, Groupnames, Fun)
    end.

%% =============================================================================
%% PRIVATE: TOPSORT
%% =============================================================================

precedence_graph(Groups, Graph) ->
    _ = [
        digraph:add_vertex(Graph, N)
     || #{groups := Names} <- Groups, N <- Names
    ],
    precedence_graph_aux(Groups, Graph).

precedence_graph_aux(
    [#{type := ?TYPE, name := A, groups := Names} = H | T], Graph
) ->
    _ = digraph:add_vertex(Graph, A, H),
    _ = [
        begin
            case digraph:add_edge(Graph, B, A) of
                {error, {bad_edge, Path}} ->
                    throw({cycle, Path});
                {error, Reason} ->
                    %% This should never occur
                    error(Reason);
                _Edge ->
                    ok
            end
        end
     || B <- Names
    ],
    precedence_graph_aux(T, Graph);
precedence_graph_aux([#{type := ?TYPE} | T], Graph) ->
    precedence_graph_aux(T, Graph);
precedence_graph_aux([], Graph) ->
    Graph.
