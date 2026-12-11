%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_cert_manager).
-moduledoc """
Central TLS certificate manager for Bondy.

Manages three concerns:

1. **CA trust store** for outbound TLS connections — merges CA certificates from
   `certifi:cacerts()`, a user-configured PEM file (`tls.cacertfile`), and the
   OS trust store. Provides `ssl_opts/0,1` consumed by OIDC, HTTP Connector, etc.

2. **Server certificate management** — loads listener TLS certificates
   (cert + key) from PEM files, checks and caches them in `persistent_term`.
   A TLS listener starts with the stored certificate and serves it to every
   client; `rotate_listener/1` replaces it.

3. **mTLS (mutual TLS)** — per-listener client CA pools, `verify` mode, and
   `fail_if_no_peer_cert` settings, replaced by `set_client_auth/2`.

A change reaches a running listener through
`bondy_listener_manager:reconfigure/2`, which reopens its listening socket.

## persistent_term keys

- `{bondy_cert_manager, cacerts}` — merged outbound CA certs `[DER]`
- `{bondy_cert_manager, server_cert, ListenerRef}` — server cert data per
  listener
- `{bondy_cert_manager, client_auth, ListenerRef}` — mTLS config per listener

## Warning

`persistent_term:put/2` triggers a global GC of all processes that accessed the
old value. Certificate operations (`reload_cacerts/0`, `rotate_listener/1`,
`set_client_auth/2`) should not be called in rapid succession.

Must be initialised by calling `init/0` before first use (called from
`bondy_config:init/1`).
""".

-include_lib("kernel/include/logger.hrl").
-include_lib("public_key/include/public_key.hrl").

%% CA Cert API
-export([init/0]).
-export([reload_cacerts/0]).
-export([cacerts/0]).
-export([ssl_opts/0]).
-export([ssl_opts/1]).

%% Server Cert API
-export([get_server_cert_info/1]).
-export([listener_socket_opts/2]).
-export([server_cert_from_config/1]).

%% Live Rotation API
-export([rotate_listener/1]).
-export([rotate_all_listeners/0]).

%% mTLS API
-export([set_client_auth/2]).
-export([get_client_auth/1]).

%% Types
-type listener_ref() :: atom().

%% A `set_client_auth/2` request: the listener's whole mTLS configuration.
-type client_auth_request() :: #{
    cacertfile => file:filename_all(),
    verify => verify_peer | verify_none,
    fail_if_no_peer_cert => boolean()
}.

%% The stored mTLS configuration of a listener.
-type mtls_opts() :: #{
    cacerts := [public_key:der_encoded()],
    verify := verify_peer | verify_none,
    fail_if_no_peer_cert := boolean()
}.

%% A refusal names the offending key and value, and says why.
-type refusal() :: {invalid_value, atom(), term(), binary()}.

-export_type([listener_ref/0, mtls_opts/0]).
-export_type([client_auth_request/0, refusal/0]).

-ifdef(TEST).
-export([check_client_auth/1]).
-export([check_material/3]).
-export([parse_key_entry/1]).
-export([decode_pem/1]).
-export([socket_opts/3]).
-export([rsa_key_exchange/1]).
-endif.

%% =============================================================================
%% CA CERT API
%% =============================================================================

-doc """
Initialises the certificate manager. Loads CA certs, and the server
certificate and client auth of every enabled TLS listener. Called from
`bondy_config:init/1`, before any listener binds.

Raises `t:refusal/0`, after logging it, when an enabled listener's certificate
material is refused: boot must fail rather than bind a listener that fails
every handshake or refuses every client.
""".
-spec init() -> ok | no_return().

init() ->
    ok = do_load_cacerts(),
    ok = load_all_server_certs(),
    ok = load_all_client_auth(),
    ok.

-doc """
Re-reads CA certificates from all sources and updates the trust store.
Safe to call at runtime — new outbound connections will use the updated certs.
""".
-spec reload_cacerts() -> ok.

reload_cacerts() ->
    OldCount = length(cacerts()),
    ok = do_load_cacerts(),
    NewCount = length(cacerts()),
    ?LOG_NOTICE(#{
        description => "CA certificate store reloaded",
        previous_count => OldCount,
        new_count => NewCount
    }),
    ok.

-doc """
Returns the merged, deduplicated list of DER-encoded CA certificates.
""".
-spec cacerts() -> [public_key:der_encoded()].

cacerts() ->
    persistent_term:get({?MODULE, cacerts}, certifi:cacerts()).

-doc """
Returns SSL client options for outbound TLS connections with certificate
verification enabled using the merged CA store.
""".
-spec ssl_opts() -> [ssl:tls_client_option()].

ssl_opts() ->
    [
        {verify, verify_peer},
        {cacerts, cacerts()},
        {depth, 5},
        {customize_hostname_check, [
            {match_fun, public_key:pkix_verify_hostname_match_fun(https)}
        ]}
    ].

-doc """
Returns SSL client options customised by the given options map.

Supported options:
- `#{verify => verify_none}` — disables certificate verification
""".
-spec ssl_opts(Opts :: map()) -> [ssl:tls_client_option()].

ssl_opts(#{verify := verify_none}) ->
    [{verify, verify_none}];
ssl_opts(#{}) ->
    ssl_opts().

%% =============================================================================
%% SERVER CERT API
%% =============================================================================

-doc """
Returns metadata about the currently loaded server certificate for a listener.
Never exposes the private key.

A listener that does not terminate TLS is refused; `not_found` means nothing
is loaded for a TLS listener (boot loads enabled listeners only).
""".
-spec get_server_cert_info(listener_ref()) ->
    {ok, map()} | {error, not_found | refusal()}.

get_server_cert_info(ListenerRef) ->
    maybe
        ok ?= assert_tls(ListenerRef),
        #{cert := DerCert} ?=
            persistent_term:get(
                {?MODULE, server_cert, ListenerRef}, undefined
            ),
        {ok, extract_cert_metadata(DerCert)}
    else
        undefined -> {error, not_found};
        {error, _} = Error -> Error
    end.

-doc """
A TLS listener's socket options at start: the configured `SocketOpts` with
the stored server certificate and client authentication written over them
(see `socket_opts/3`). `bondy_listener_ranch` calls it when it starts a TLS
listener.

Raises `{no_server_cert, ListenerRef}` when no certificate is stored. `init/0`
stores one for every enabled TLS listener or refuses the boot, and
`bondy_listener_config` refuses an enabled TLS listener without `certfile`
and `keyfile`, so the raise names a defect.
""".
-spec listener_socket_opts(listener_ref(), list()) -> list().

listener_socket_opts(ListenerRef, SocketOpts) ->
    case persistent_term:get({?MODULE, server_cert, ListenerRef}, undefined) of
        undefined ->
            error({no_server_cert, ListenerRef});
        #{} = ServerCert ->
            socket_opts(SocketOpts, ServerCert, stored_client_auth(ListenerRef))
    end.

-doc """
Resolves a listener's certificate and key file paths from configuration,
without reading or parsing the files.

Reads through `bondy_listener_config:tls_material/3`, the single definition of
where a listener's certificate material comes from — the same call
`bondy_listener_config` uses to validate the listener at boot. Answers exactly
what
`load_server_cert_from_config/1` (boot-time preload and `rotate_listener/1`)
will find, so this is what to call to check whether a listener's certificate
is visible to live rotation.
""".
-spec server_cert_from_config(listener_ref()) ->
    {ok, #{certfile := file:filename_all(), keyfile := file:filename_all()}}
    | {error, not_configured}.

server_cert_from_config(ListenerRef) ->
    Get = fun bondy_config:get/2,
    CertFile = bondy_listener_config:tls_material(ListenerRef, certfile, Get),
    KeyFile = bondy_listener_config:tls_material(ListenerRef, keyfile, Get),
    case {CertFile, KeyFile} of
        {undefined, _} ->
            {error, not_configured};
        {_, undefined} ->
            {error, not_configured};
        {_, _} ->
            {ok, #{certfile => CertFile, keyfile => KeyFile}}
    end.

%% =============================================================================
%% LIVE ROTATION API
%% =============================================================================

-doc """
Re-reads a listener's certificate and key files and applies them through
`bondy_listener_manager:reconfigure/2`: when the call returns, new
connections get the new certificate, with or without SNI.

The files are checked before anything changes: a certificate and key that do
not belong together, or that cannot be read or decoded, are refused and the
listener keeps its previous certificate. A listener with no certificate or
key file configured is refused naming the missing key. On a listener that is
not running the certificate is stored, and the listener starts with it.
""".
-spec rotate_listener(listener_ref()) ->
    ok
    | {error,
        refusal()
        | {invalid_value, socket_opts, term()}
        | {unavailable, listener_ref(), term()}}.

rotate_listener(ListenerRef) ->
    maybe
        ok ?= assert_tls(ListenerRef),
        {ok, CertData} ?= load_server_cert(ListenerRef),
        bondy_listener_manager:reconfigure(ListenerRef, #{
            socket_opts => fun(Base) ->
                socket_opts(Base, CertData, stored_client_auth(ListenerRef))
            end,
            store => fun() -> store_server_cert(ListenerRef, CertData) end
        })
    else
        {error, not_configured} ->
            %% `server_cert_from_config/1` answers it for either file; the
            %% refusal names the first one missing.
            Get = fun bondy_config:get/2,
            [Key | _] = [
                K
             || K <- [certfile, keyfile],
                bondy_listener_config:tls_material(ListenerRef, K, Get) =:=
                    undefined
            ],
            {error,
                {invalid_value, Key, undefined,
                    iolist_to_binary(
                        io_lib:format("The listener has no ~s configured.", [
                            Key
                        ])
                    )}};
        {error, _} = Error ->
            Error
    end.

-doc """
Rotates the certificate of every enabled TLS listener, continuing past a
failure. Answers the listeners that failed, with their reasons.
""".
-spec rotate_all_listeners() -> ok | {error, [{listener_ref(), term()}]}.

rotate_all_listeners() ->
    Failed = [
        {Ref, Reason}
     || Ref <- bondy_listener_manager:tls_listeners(enabled),
        {error, Reason} <- [rotate_listener(Ref)]
    ],
    _ = [
        ?LOG_WARNING(#{
            description => "Failed to rotate listener certificate",
            listener => Ref,
            reason => Reason
        })
     || {Ref, Reason} <- Failed
    ],
    case Failed of
        [] -> ok;
        [_ | _] -> {error, Failed}
    end.

%% =============================================================================
%% mTLS API
%% =============================================================================

-doc """
Sets the client certificate verification configuration for a listener and
applies it through `bondy_listener_manager:reconfigure/2`: when the call
returns, new connections are checked with it. On a listener that is not
running it is stored, and the listener starts with it.

The request replaces the listener's whole mTLS configuration. Before anything
is stored, the request is refused, and the previous configuration kept, when:

- the listener does not terminate TLS (`{invalid_value, listener, _, _}`);
- the `cacertfile` cannot be read, holds no certificate, or holds one that
  cannot be decoded (`{invalid_value, cacertfile, _, _}`);
- `fail_if_no_peer_cert` is `true` with `verify_none`, or `verify_peer` trusts
  no client CA (`{inconsistency_error, Keys, Description}`).

`verify` defaults to `verify_none` and `fail_if_no_peer_cert` to
`Verify =:= verify_peer`, the server default of OTP's ssl.
""".
-spec set_client_auth(listener_ref(), client_auth_request()) ->
    ok
    | {error,
        refusal()
        | {inconsistency_error, [atom()], binary()}
        | {invalid_value, socket_opts, term()}
        | {unavailable, listener_ref(), term()}}.

set_client_auth(ListenerRef, Request) when is_map(Request) ->
    maybe
        ok ?= assert_tls(ListenerRef),
        {ok, CACerts} ?= request_cacerts(Request),
        {ok, Opts} ?= check_client_auth(Request#{cacerts => CACerts}),
        bondy_listener_manager:reconfigure(ListenerRef, #{
            socket_opts => fun(Base) ->
                socket_opts(
                    Base,
                    persistent_term:get({?MODULE, server_cert, ListenerRef}),
                    Opts
                )
            end,
            store => fun() ->
                ok = persistent_term:put(
                    {?MODULE, client_auth, ListenerRef}, Opts
                ),
                ?LOG_NOTICE(#{
                    description => "Updated client auth configuration",
                    listener => ListenerRef,
                    verify => maps:get(verify, Opts),
                    fail_if_no_peer_cert => maps:get(fail_if_no_peer_cert, Opts)
                })
            end
        })
    end.

-doc """
Returns the current mTLS configuration for a listener.

A listener that does not terminate TLS is refused; `not_found` means no mTLS
configuration is stored for a TLS listener.
""".
-spec get_client_auth(listener_ref()) ->
    {ok, mtls_opts()} | {error, not_found | refusal()}.

get_client_auth(ListenerRef) ->
    maybe
        ok ?= assert_tls(ListenerRef),
        #{} =
            Opts ?=
                persistent_term:get(
                    {?MODULE, client_auth, ListenerRef}, undefined
                ),
        {ok, Opts}
    else
        undefined -> {error, not_found};
        {error, _} = Error -> Error
    end.

%% =============================================================================
%% PRIVATE — CA Certs
%% =============================================================================

%% @private
do_load_cacerts() ->
    CertifiCerts = certifi:cacerts(),
    UserCerts = load_user_cacerts(),
    OsCerts = load_os_cacerts(),

    All = CertifiCerts ++ UserCerts ++ OsCerts,
    Unique = deduplicate(All),

    ok = persistent_term:put({?MODULE, cacerts}, Unique),

    ?LOG_NOTICE(#{
        description => "CA certificate store initialised",
        total => length(Unique),
        certifi => length(CertifiCerts),
        user => length(UserCerts),
        os => length(OsCerts)
    }),
    ok.

%% @private
%% `cert_manager.cacertfile` is the only source. A listener's own
%% `listeners.$name.tls.cacertfile` is deliberately not consulted: it is the
%% trust anchor for verifying INBOUND clients on that one socket, which is a
%% different question from which CAs Bondy trusts for its own OUTBOUND
%% connections, and with operator-named listeners there is no longer a
%% privileged listener to read it from.
%%
%% No decode check: ssl skips an undecodable CA one certificate at a time
%% (`ssl_pkix_db:add_cert/3`), and the rest stay trusted.
load_user_cacerts() ->
    case bondy_config:get([cert_manager, cacertfile], undefined) of
        undefined ->
            [];
        Path ->
            case load_pem_certs(Path) of
                {ok, Ders} ->
                    Ders;
                {error, Reason} ->
                    ?LOG_WARNING(#{
                        description => "Failed to read certificate file",
                        path => Path,
                        reason => Reason
                    }),
                    []
            end
    end.

%% @private
load_os_cacerts() ->
    %% `public_key:cacerts_get/0` reads the store that a successful
    %% `cacerts_load/0` caches, so it cannot fail after `ok`.
    case public_key:cacerts_load() of
        ok ->
            Certs = public_key:cacerts_get(),
            ?LOG_INFO(#{
                description => "Loaded OS trust store CA certificates",
                count => length(Certs)
            }),
            Certs;
        {error, Reason} ->
            ?LOG_DEBUG(#{
                description => "OS trust store not available, skipping",
                reason => Reason
            }),
            []
    end.

%% @private
deduplicate(Certs) ->
    Map = lists:foldl(
        fun(DER, Acc) -> Acc#{DER => true} end,
        #{},
        Certs
    ),
    maps:keys(Map).

%% =============================================================================
%% PRIVATE — Server Certs
%% =============================================================================

%% @private
%% Enabled listeners only: a disabled one never binds, and the boot that
%% enables it runs the check (as `bondy_listener_config:assert_tls_keys/4`
%% skips it).
load_all_server_certs() ->
    lists:foreach(
        fun(Ref) ->
            case load_server_cert_from_config(Ref) of
                ok ->
                    ok;
                {error, not_configured} ->
                    ok;
                {error, Reason} ->
                    refuse_boot(Ref, Reason)
            end
        end,
        bondy_listener_manager:tls_listeners(enabled)
    ).

%% @private
-spec refuse_boot(listener_ref(), refusal()) -> no_return().

refuse_boot(Ref, {invalid_value, Key, Path, Description} = Reason) ->
    ?LOG_ERROR(#{
        description => "Refused a TLS listener's certificate material",
        listener => Ref,
        key => Key,
        path => Path,
        reason => Description
    }),
    error(Reason).

%% @private
%% `server_cert_from_config/1` cannot raise for a listener with no
%% configuration at all: every path it reads goes through `bondy_config:get/2`
%% with a default.
load_server_cert_from_config(ListenerRef) ->
    maybe
        {ok, CertData} ?= load_server_cert(ListenerRef),
        store_server_cert(ListenerRef, CertData)
    end.

%% @private
store_server_cert(ListenerRef, CertData) ->
    ok = persistent_term:put({?MODULE, server_cert, ListenerRef}, CertData),
    log_cert_info(ListenerRef, CertData).

%% @private
%% The one load for boot and rotation: read, parse and check, so what is
%% stored is always material a handshake can use.
load_server_cert(ListenerRef) ->
    maybe
        {ok, #{certfile := CertPath, keyfile := KeyPath}} ?=
            server_cert_from_config(ListenerRef),
        {ok, #{cert := Cert, chain := Chain, key := Key} = CertData} ?=
            parse_pem_cert_and_key(CertPath, KeyPath),
        ok ?=
            case check_material(Cert, Chain, Key) of
                ok ->
                    ok;
                {error, certfile, Why} ->
                    {error, {invalid_value, certfile, CertPath, Why}};
                {error, keyfile, Why} ->
                    {error, {invalid_value, keyfile, KeyPath, Why}}
            end,
        ok ?= check_key_exchange(ListenerRef, Key),
        {ok, CertData}
    end.

%% @private
%% `socket_opts/3` gives ssl the key as a `sign_fun`, which cannot decrypt an
%% RSA key exchange's premaster secret: ssl still offers those suites and the
%% handshake fails with `bad_record_mac` (probed on OTP 29.1.2, TLS 1.2;
%% `tls_dtls_server_connection:rsa_premaster_secret/3`). ssl's default suites
%% hold none, so only configured `ciphers` can name them.
check_key_exchange(ListenerRef, {Type, Der}) ->
    #{socket_opts := SocketOpts} =
        bondy_config:listener_transport_opts(ListenerRef, undefined),
    case [C || {ciphers, C} <- SocketOpts] of
        [] ->
            ok;
        Configured ->
            %% ssl takes the last occurrence (`ssl_config.erl:595-597`).
            Ciphers = lists:last(Configured),
            RSAKey = key_family(public_key:der_decode(Type, Der)) =:= rsa,
            case RSAKey andalso rsa_key_exchange(Ciphers) of
                true ->
                    {error,
                        {invalid_value, ciphers, Ciphers,
                            ~"An RSA key cannot serve the RSA key-exchange suites in ciphers; remove them."}};
                binary_codes ->
                    {error,
                        {invalid_value, ciphers, Ciphers,
                            ~"With an RSA key, ciphers takes suite maps or names, not binary suite codes."}};
                false ->
                    ok
            end
    end.

-doc false.
%% Whether `Ciphers` names a suite whose key exchange decrypts with the RSA
%% key. ssl also takes binary suite codes, outside its documented `ciphers()`
%% type (`ssl_config:binary_cipher_suites/2`); only its internal
%% `ssl_cipher_format` maps them to a suite, so they answer `binary_codes`.
-spec rsa_key_exchange(term()) -> boolean() | binary_codes.

rsa_key_exchange(Ciphers) ->
    Suites = suites(Ciphers),
    case lists:any(fun is_binary/1, Suites) of
        true -> binary_codes;
        false -> lists:any(fun rsa_key_exchange_suite/1, Suites)
    end.

%% @private
suites([C | _] = String) when is_integer(C) ->
    string:lexemes(String, ":");
suites(List) when is_list(List) ->
    List.

%% @private
rsa_key_exchange_suite(#{key_exchange := K}) ->
    K =:= rsa orelse K =:= rsa_psk;
rsa_key_exchange_suite({K, _, _}) ->
    K =:= rsa orelse K =:= rsa_psk;
rsa_key_exchange_suite({K, _, _, _}) ->
    K =:= rsa orelse K =:= rsa_psk;
rsa_key_exchange_suite([C | _] = Name) when is_integer(C) ->
    case ssl:str_to_suite(Name) of
        #{} = Suite -> rsa_key_exchange_suite(Suite);
        {error, {not_recognized, _}} -> false
    end.

%% @private
parse_pem_cert_and_key(CertPath, KeyPath) ->
    case {file:read_file(CertPath), file:read_file(KeyPath)} of
        {{ok, CertPem}, {ok, KeyPem}} ->
            case {decode_pem(CertPem), decode_pem(KeyPem)} of
                {{ok, CertEntries}, {ok, KeyEntries}} ->
                    certs_and_key(CertEntries, KeyEntries, CertPath, KeyPath);
                {error, _} ->
                    {error, {invalid_value, certfile, CertPath, not_pem()}};
                {_, error} ->
                    {error, {invalid_value, keyfile, KeyPath, not_pem()}}
            end;
        {{error, Reason}, _} ->
            {error, {invalid_value, certfile, CertPath, unreadable(Reason)}};
        {_, {error, Reason}} ->
            {error, {invalid_value, keyfile, KeyPath, unreadable(Reason)}}
    end.

%% @private
certs_and_key(CertEntries, KeyEntries, CertPath, KeyPath) ->
    %% First Certificate entry is the server cert; rest are chain
    DerCerts = [
        DER
     || {'Certificate', DER, not_encrypted} <- CertEntries
    ],
    case {DerCerts, parse_key_entry(KeyEntries)} of
        {[Cert | Chain], {ok, Key}} ->
            {ok, #{cert => Cert, key => Key, chain => Chain}};
        {[], _} ->
            {error,
                {invalid_value, certfile, CertPath,
                    ~"The file holds no certificate."}};
        {_, {error, Why}} ->
            {error, {invalid_value, keyfile, KeyPath, Why}}
    end.

%% @private
%% `public_key:pem_decode/1` raises `function_clause` on an unterminated block
%% and `missing_padding` on bad base64 (probed); both are a file that is not
%% PEM.
-spec decode_pem(binary()) -> {ok, [public_key:pem_entry()]} | error.

decode_pem(Bin) ->
    try public_key:pem_decode(Bin) of
        Entries -> {ok, Entries}
    catch
        error:function_clause -> error;
        error:missing_padding -> error
    end.

%% @private
not_pem() ->
    ~"The file is not valid PEM.".

%% @private
unreadable(Reason) ->
    iolist_to_binary(
        io_lib:format("The file cannot be read (~s).", [
            file:format_error(Reason)
        ])
    ).

%% @private
%% An encrypted key is refused: no setting of Bondy's carries a passphrase.
parse_key_entry(PemEntries) ->
    case find_key_entry(PemEntries) of
        {Type, DER, not_encrypted} ->
            KeyType = pem_type_to_key_type(Type),
            {ok, {KeyType, DER}};
        not_found ->
            case
                [
                    E
                 || {_, _, Cipher} = E <- PemEntries, Cipher =/= not_encrypted
                ]
            of
                [] ->
                    {error,
                        ~"The file holds no RSA, EC or PKCS#8 private key."};
                [_ | _] ->
                    {error,
                        ~"The private key is encrypted; Bondy reads unencrypted keys only."}
            end
    end.

%% @private
%% Refuses material that ssl would open a socket with but fail every handshake
%% on (probed on OTP 29.1.2: `ssl:listen` accepts a garbage certificate or key
%% and a certificate with another certificate's key). Comparing the key's
%% public part with the certificate's is not the check: an `#'ECPrivateKey'{}`
%% may omit it (RFC 5915), and an RSA-PSS key decodes to a pair. Instead:
%% every certificate and the key decode; the key's family matches the leaf's
%% public-key algorithm (RSA, EC, EdDSA, the families ssl serves from this
%% form); and a message signed with the key verifies with the leaf's public
%% key. RSA and RSA-PSS are one family: ssl serves a PSS certificate with a
%% plain RSA key of the same modulus, and the reverse (probed on OTP 29.1.2,
%% TLS 1.2 and 1.3). Probed: true for every matching pair, false for every
%% same-family mismatch; the family match comes first because sign-and-verify
%% raises on mixed families.
-spec check_material(
    public_key:der_encoded(), [public_key:der_encoded()], {atom(), binary()}
) -> ok | {error, certfile | keyfile, binary()}.

check_material(Cert, Chain, {Type, KeyDer}) ->
    maybe
        {ok, Leaf} ?= decode_certs([Cert | Chain]),
        {ok, Priv} ?= decode_key(Type, KeyDer),
        #'OTPSubjectPublicKeyInfo'{
            algorithm = #'PublicKeyAlgorithm'{
                algorithm = Oid, parameters = Params
            },
            subjectPublicKey = Pub
        } =
            (Leaf#'OTPCertificate'.tbsCertificate)#'OTPTBSCertificate'.subjectPublicKeyInfo,
        {ok, Family} ?=
            same_family(cert_family(Oid, Params), key_family(Priv)),
        case sign_verify(Family, Priv, Pub, Oid) of
            true ->
                ok;
            false ->
                {error, keyfile,
                    ~"The private key does not belong to the certificate."};
            {error, keyfile, _} = Error ->
                Error
        end
    end.

%% @private
%% The shapes `public_key:pkix_decode_cert/2` raises for damaged DER: probing
%% it directly with single-byte flips reaches each of them, and
%% `bondy_cert_manager_test`'s byte-flip case asserts that no input raises.
decode_certs([_ | _] = Ders) ->
    try [public_key:pkix_decode_cert(D, otp) || D <- Ders] of
        [Leaf | _] -> {ok, Leaf}
    catch
        error:{badmatch, {error, _}} -> undecodable_cert();
        error:function_clause -> undecodable_cert();
        exit:{error, {asn1, _}} -> undecodable_cert()
    end.

%% @private
undecodable_cert() ->
    {error, certfile, ~"The file holds a certificate that cannot be decoded."}.

%% @private
%% The one shape `public_key:der_decode/2` raised for a damaged key across
%% byte flips, truncations and random corruptions of every key fixture.
decode_key(Type, Der) ->
    try public_key:der_decode(Type, Der) of
        Priv -> {ok, Priv}
    catch
        error:{badmatch, {error, _}} -> undecodable_key()
    end.

%% @private
undecodable_key() ->
    {error, keyfile, ~"The private key cannot be decoded."}.

%% @private
same_family(_, undefined) ->
    {error, keyfile,
        ~"The private key's type is not one Bondy serves (RSA, RSA-PSS, EC, EdDSA)."};
same_family(undefined, _) ->
    {error, certfile,
        ~"The certificate's key type is not one Bondy serves (RSA, RSA-PSS, EC, EdDSA)."};
same_family(Family, Family) ->
    {ok, Family};
same_family(_, _) ->
    {error, keyfile, ~"The private key does not belong to the certificate."}.

%% @private
%% An EC family carries its named curve, so a key on another curve is refused
%% before it signs.
cert_family(?rsaEncryption, _) -> rsa;
cert_family(?'id-RSASSA-PSS', _) -> rsa;
cert_family(?'id-ecPublicKey', {namedCurve, Curve}) -> {ec, Curve};
cert_family(?'id-Ed25519', _) -> eddsa;
cert_family(?'id-Ed448', _) -> eddsa;
cert_family(_, _) -> undefined.

%% @private
%% X25519 and X448 are key-agreement curves: their keys cannot sign.
key_family(#'RSAPrivateKey'{}) ->
    rsa;
key_family({#'RSAPrivateKey'{}, #'RSASSA-PSS-params'{}}) ->
    rsa;
key_family(#'ECPrivateKey'{parameters = {namedCurve, C}}) when
    C =:= ?'id-Ed25519'; C =:= ?'id-Ed448'
->
    eddsa;
key_family(#'ECPrivateKey'{parameters = {namedCurve, C}}) when
    C =:= ?'id-X25519'; C =:= ?'id-X448'
->
    undefined;
key_family(#'ECPrivateKey'{parameters = {namedCurve, C}}) ->
    {ec, C};
key_family(_) ->
    undefined.

%% @private
%% An RSA-PSS key signs as the plain RSA key it carries: the check proves the
%% modulus, not the padding, and a PSS certificate's public key decodes to a
%% plain `#'RSAPublicKey'{}` (probed). EdDSA takes digest `none`, and its
%% certificate carries no curve parameters, so they are built from the OID.
sign_verify(rsa, {#'RSAPrivateKey'{} = Priv, _}, Pub, _) ->
    sign_and_verify(sha256, Priv, Pub);
sign_verify(rsa, Priv, Pub, _) ->
    sign_and_verify(sha256, Priv, Pub);
sign_verify({ec, Curve}, Priv, Pub, _) ->
    sign_and_verify(sha256, Priv, {Pub, {namedCurve, Curve}});
sign_verify(eddsa, Priv, Pub, Oid) ->
    sign_and_verify(none, Priv, {Pub, {namedCurve, Oid}}).

%% @private
%% A damaged key, or a public key crypto cannot read, is refused: crypto
%% raises `{badarg | error, {File, Line}, Description}` for them, the only
%% shapes a byte-flip and random-corruption fuzz of every matching pair
%% reached through `check_material/3`.
sign_and_verify(Digest, Priv, Pub) ->
    Msg = ~"bondy certificate check",
    try
        Sig = public_key:sign(Msg, Digest, Priv),
        public_key:verify(Msg, Digest, Sig, Pub)
    catch
        error:{Tag, {File, Line}, Desc} when
            (Tag =:= badarg orelse Tag =:= error),
            is_list(File),
            is_integer(Line),
            is_list(Desc)
        ->
            cannot_sign()
    end.

%% @private
cannot_sign() ->
    {error, keyfile,
        ~"The private key cannot sign for the certificate, or the certificate's public key cannot be read."}.

%% @private
find_key_entry([]) ->
    not_found;
find_key_entry([{Type, _DER, not_encrypted} = Entry | _]) when
    Type =:= 'RSAPrivateKey';
    Type =:= 'ECPrivateKey';
    Type =:= 'PrivateKeyInfo'
->
    Entry;
find_key_entry([_ | Rest]) ->
    find_key_entry(Rest).

%% @private
pem_type_to_key_type('RSAPrivateKey') -> 'RSAPrivateKey';
pem_type_to_key_type('ECPrivateKey') -> 'ECPrivateKey';
pem_type_to_key_type('PrivateKeyInfo') -> 'PrivateKeyInfo'.

%% @private
%% Reached only after `check_material/3` decoded the same certificate.
log_cert_info(ListenerRef, #{cert := DerCert}) ->
    Meta = extract_cert_metadata(DerCert),
    ?LOG_INFO(#{
        description => "Loaded server certificate",
        listener => ListenerRef,
        subject => maps:get(subject, Meta, undefined),
        not_after => maps:get(not_after, Meta, undefined)
    }).

%% @private
extract_cert_metadata(DerCert) ->
    OtpCert = public_key:pkix_decode_cert(DerCert, otp),
    TbsCert = OtpCert#'OTPCertificate'.tbsCertificate,

    Subject = format_rdn(
        TbsCert#'OTPTBSCertificate'.subject
    ),
    Issuer = format_rdn(
        TbsCert#'OTPTBSCertificate'.issuer
    ),

    #'Validity'{notBefore = NotBefore, notAfter = NotAfter} =
        TbsCert#'OTPTBSCertificate'.validity,

    Serial = TbsCert#'OTPTBSCertificate'.serialNumber,

    #{
        subject => Subject,
        issuer => Issuer,
        not_before => format_asn1_time(NotBefore),
        not_after => format_asn1_time(NotAfter),
        serial => integer_to_binary(Serial)
    }.

%% @private
format_rdn({rdnSequence, RdnSeq}) ->
    Parts = lists:filtermap(
        fun
            ([#'AttributeTypeAndValue'{type = Oid, value = Val}]) ->
                case Oid of
                    ?'id-at-commonName' ->
                        {true, iolist_to_binary(format_rdn_value(Val))};
                    _ ->
                        false
                end;
            (_) ->
                false
        end,
        RdnSeq
    ),
    case Parts of
        [CN | _] -> CN;
        [] -> <<"unknown">>
    end.

%% @private
format_rdn_value({utf8String, V}) when is_binary(V) -> V;
format_rdn_value({printableString, V}) when is_list(V) -> list_to_binary(V);
format_rdn_value({printableString, V}) when is_binary(V) -> V;
format_rdn_value(V) when is_list(V) -> list_to_binary(V);
format_rdn_value(V) when is_binary(V) -> V;
format_rdn_value(_) -> <<"?">>.

%% @private
format_asn1_time({utcTime, Time}) ->
    list_to_binary(Time);
format_asn1_time({generalTime, Time}) ->
    list_to_binary(Time).

%% =============================================================================
%% PRIVATE — mTLS
%% =============================================================================

%% @private
load_all_client_auth() ->
    lists:foreach(
        fun(Ref) ->
            case load_client_auth_from_config(Ref) of
                ok ->
                    ok;
                {error, not_configured} ->
                    ok;
                {error, Reason} ->
                    refuse_boot(Ref, Reason)
            end
        end,
        bondy_listener_manager:tls_listeners(enabled)
    ).

%% @private
%% `verify`, `cacertfile` and `fail_if_no_peer_cert` are all read through
%% `bondy_listener_config:tls_material/3` — the same call
%% `load_server_cert_from_config/1` and boot-time validation use — so a
%% listener declaring its mTLS policy only in its `tls` block is visible to
%% rotation too, not just to the static bind.
%%
%% Cannot raise for a listener with no configuration at all, for the same
%% reason `server_cert_from_config/1` cannot: every read here carries a
%% default, either through `tls_material/3` or directly.
%%
%% A configured `cacertfile` is checked as `set_client_auth/2` checks it; the
%% combination of `verify` and `fail_if_no_peer_cert` is not, and ssl refuses
%% an impossible one when the listener binds, as before.
load_client_auth_from_config(ListenerRef) ->
    Get = fun bondy_config:get/2,
    case bondy_listener_config:tls_material(ListenerRef, verify, Get) of
        undefined ->
            {error, not_configured};
        Verify ->
            CACertFile = bondy_listener_config:tls_material(
                ListenerRef, cacertfile, Get
            ),
            FailIfNoPeerCert =
                case
                    bondy_listener_config:tls_material(
                        ListenerRef, fail_if_no_peer_cert, Get
                    )
                of
                    undefined -> Verify =:= verify_peer;
                    Value -> Value
                end,
            maybe
                {ok, CACerts} ?= client_cas(CACertFile),
                MtlsOpts = #{
                    verify => Verify,
                    fail_if_no_peer_cert => FailIfNoPeerCert,
                    cacerts => CACerts
                },
                ok = persistent_term:put(
                    {?MODULE, client_auth, ListenerRef}, MtlsOpts
                )
            end
    end.

%% @private
request_cacerts(#{cacertfile := Path}) ->
    client_cas(Path);
request_cacerts(#{}) ->
    {ok, []}.

%% @private
%% A listener's client CA file: every certificate in it must decode, since a
%% listener trusting a partly unreadable file is not what was configured.
%% The outbound trust store (`load_user_cacerts/0`) does not take this check.
client_cas(undefined) ->
    {ok, []};
client_cas(Path) ->
    Refuse = fun(Why) -> {error, {invalid_value, cacertfile, Path, Why}} end,
    case load_pem_certs(Path) of
        {ok, []} ->
            Refuse(~"The file holds no certificate.");
        {ok, Ders} ->
            case lists:all(fun decodes/1, Ders) of
                true ->
                    {ok, Ders};
                false ->
                    Refuse(
                        ~"The file holds a certificate that cannot be decoded."
                    )
            end;
        {error, not_pem} ->
            Refuse(not_pem());
        {error, Reason} ->
            Refuse(unreadable(Reason))
    end.

%% @private
decodes(Der) ->
    case decode_certs([Der]) of
        {ok, _} -> true;
        {error, certfile, _} -> false
    end.

%% @private
%% The rules a request must satisfy, on the request's values alone: nothing
%% stored is read, so a concurrent change cannot invalidate the answer. The
%% second rule is stricter than ssl's (which checks only that a `cacerts` key
%% is present): a `verify_peer` that trusts no CA refuses every client.
-spec check_client_auth(map()) ->
    {ok, mtls_opts()} | {error, {inconsistency_error, [atom()], binary()}}.

check_client_auth(#{cacerts := CACerts} = Request) ->
    Verify = maps:get(verify, Request, verify_none),
    Fail = maps:get(fail_if_no_peer_cert, Request, Verify =:= verify_peer),
    Opts = #{
        verify => Verify, fail_if_no_peer_cert => Fail, cacerts => CACerts
    },
    case {Verify, Fail, CACerts} of
        {verify_none, true, _} ->
            {error,
                {inconsistency_error, [verify, fail_if_no_peer_cert],
                    ~"fail_if_no_peer_cert requires verify_peer."}};
        {verify_none, false, _} ->
            {ok, Opts};
        {verify_peer, _, []} ->
            {error,
                {inconsistency_error, [verify, cacertfile],
                    ~"verify_peer requires a cacertfile: with no client CA it refuses every client."}};
        {verify_peer, _, [_ | _]} ->
            {ok, Opts}
    end.

%% @private
assert_tls(ListenerRef) ->
    case lists:member(ListenerRef, bondy_listener_manager:tls_listeners()) of
        true ->
            ok;
        false ->
            {error,
                {invalid_value, listener, ListenerRef,
                    ~"The listener does not terminate TLS."}}
    end.

-doc """
A TLS listener's socket options: `Base` with the server certificate and the
client authentication written over it.

The server certificate replaces every `cert`, `key`, `certs_keys`,
`certfile`, `keyfile` and `password` in `Base`: a non-empty `certs_keys`
makes ssl ignore the other five (`ssl_config.erl:823-831`, OTP 29.1.2).
`cert` holds the certificate and its chain, and `key` a `sign_fun` over the
decoded key, so printed options and reports never show the key's bytes.

A stored client authentication replaces every `verify`,
`fail_if_no_peer_cert`, `cacerts` and `cacertfile` in `Base`, so the
listener trusts the stored client CAs only. `undefined` (no `tls.verify`
configured or set) leaves them as configured.

Every occurrence is deleted because ssl takes the last occurrence of a
duplicated option (`ssl_config.erl:595`).
""".
-spec socket_opts(
    Base :: list(),
    ServerCert :: #{
        cert := public_key:der_encoded(),
        chain := [public_key:der_encoded()],
        key := {atom(), binary()}
    },
    ClientAuth :: mtls_opts() | undefined
) -> list().

socket_opts(Base, ServerCert, ClientAuth) ->
    Opts = delete_all(
        [cert, key, certs_keys, certfile, keyfile, password], Base
    ),
    server_cert_opts(ServerCert) ++ client_auth_opts(Opts, ClientAuth).

%% @private
%% `undefined` when no `tls.verify` was configured or set.
stored_client_auth(ListenerRef) ->
    persistent_term:get({?MODULE, client_auth, ListenerRef}, undefined).

%% @private
server_cert_opts(#{cert := Cert, chain := Chain, key := {Type, Der}}) ->
    %% `check_material/3` decoded this key when it was loaded.
    Priv = public_key:der_decode(Type, Der),
    [
        {cert, [Cert | Chain]},
        {key, #{
            algorithm => sign_algorithm(Priv),
            sign_fun => fun(Msg, Digest, SignOpts) ->
                public_key:sign(Msg, Digest, Priv, SignOpts)
            end
        }}
    ].

%% @private
client_auth_opts(Opts, undefined) ->
    Opts;
client_auth_opts(Opts0, #{
    verify := Verify, fail_if_no_peer_cert := Fail, cacerts := CACerts
}) ->
    Opts = delete_all(
        [verify, fail_if_no_peer_cert, cacerts, cacertfile], Opts0
    ),
    [{verify, Verify}, {fail_if_no_peer_cert, Fail}] ++
        [{cacerts, CACerts} || CACerts =/= []] ++ Opts.

%% @private
delete_all(Keys, Opts) ->
    lists:foldl(fun proplists:delete/2, Opts, Keys).

%% @private
%% The algorithm group ssl puts the same key in when it is given as DER
%% (`ssl_config:group_pairs/2`): it follows the key's form, not the
%% certificate's.
sign_algorithm(#'RSAPrivateKey'{}) ->
    rsa;
sign_algorithm({#'RSAPrivateKey'{}, #'RSASSA-PSS-params'{}}) ->
    rsa_pss_pss;
sign_algorithm(#'ECPrivateKey'{parameters = {namedCurve, C}}) when
    C =:= ?'id-Ed25519'; C =:= ?'id-Ed448'
->
    eddsa;
sign_algorithm(#'ECPrivateKey'{}) ->
    ecdsa.

%% =============================================================================
%% PRIVATE — PEM Helpers
%% =============================================================================

%% @private
%% Every certificate entry of the file, undecoded.
-spec load_pem_certs(file:filename_all()) ->
    {ok, [public_key:der_encoded()]} | {error, not_pem | file:posix() | atom()}.

load_pem_certs(Path) ->
    case file:read_file(Path) of
        {ok, PemBin} ->
            case decode_pem(PemBin) of
                {ok, Entries} ->
                    DerCerts = [
                        DER
                     || {'Certificate', DER, not_encrypted} <- Entries
                    ],
                    ?LOG_INFO(#{
                        description => "Loaded CA certificates from PEM file",
                        path => Path,
                        count => length(DerCerts)
                    }),
                    {ok, DerCerts};
                error ->
                    {error, not_pem}
            end;
        {error, _} = Error ->
            Error
    end.
