%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_cert_manager_test).
-moduledoc """
The pure checks behind `bondy.cert_manager.set_client_auth` and
`rotate_listener`: the request decoder, the client-auth rules, and the
certificate-and-key material check.

The fixtures under `cert_fixtures/` were generated with OpenSSL 4.1: one key
per family Bondy serves (RSA traditional and PKCS#8, EC with and without its
public point and PKCS#8, Ed25519, RSA-PSS), a second RSA-PSS key and a second
RSA certificate, a second P-256 key, a P-384 key and a second Ed25519 key for
same-family mismatches, a DSA and an ML-DSA pair and an X25519 key for the
families Bondy does not serve, and a PKCS#8-encrypted EC key. `pss_as_rsa.pem`
is `pss.pem`'s RSA key re-encoded as a traditional RSA key, and
`rsa_as_pss.pem` is `rsa_trad.pem`'s key re-encoded as an RSA-PSS PKCS#8 key
(both with `public_key:pem_entry_encode/2`): ssl serves each with the other
form's certificate. `chain_leaf.crt` holds a leaf and the intermediate that
issued it, under `chain_root.crt`; `client_root.crt` issued `client_good.crt`,
and the intermediate issued `client_by_int.crt`.
""".

-include_lib("eunit/include/eunit.hrl").
-include_lib("public_key/include/public_key.hrl").
-include_lib("bondy_wamp/include/bondy_wamp.hrl").

%% =============================================================================
%% decode_mtls_opts/1
%% =============================================================================

decode_refuses_what_it_does_not_understand_test_() ->
    Refused = [
        #{~"verify" => ~"VERIFY_PEER"},
        #{~"verify" => ~"verify-peer"},
        #{~"verify" => true},
        #{~"fail_if_no_peer_cert" => ~"true"},
        #{~"cacertfile" => 42},
        #{~"cacertfile" => "a/char/list"},
        #{~"verify" => ~"verify_peer", ~"unknown" => 1}
    ],
    [
        ?_assertMatch(
            {error, {invalid_value, _, _, <<_/binary>>}},
            bondy_cert_manager_wamp_api:decode_mtls_opts(Opts)
        )
     || Opts <- Refused
    ] ++
        [
            ?_assertMatch(
                {error, {invalid_value, options, [1], <<_/binary>>}},
                bondy_cert_manager_wamp_api:decode_mtls_opts([1])
            )
        ].

decode_accepts_the_three_keys_test() ->
    ?assertEqual(
        {ok, #{
            verify => verify_peer,
            fail_if_no_peer_cert => false,
            cacertfile => ~"/ca.pem"
        }},
        bondy_cert_manager_wamp_api:decode_mtls_opts(#{
            ~"verify" => ~"verify_peer",
            ~"fail_if_no_peer_cert" => false,
            ~"cacertfile" => ~"/ca.pem"
        })
    ),
    ?assertEqual(
        {ok, #{verify => verify_none}},
        bondy_cert_manager_wamp_api:decode_mtls_opts(#{
            ~"verify" => ~"verify_none"
        })
    ),
    ?assertEqual({ok, #{}}, bondy_cert_manager_wamp_api:decode_mtls_opts(#{})).

%% =============================================================================
%% check_client_auth/1
%% =============================================================================

fail_if_no_peer_cert_needs_verify_peer_test() ->
    ?assertMatch(
        {error, {inconsistency_error, [verify, fail_if_no_peer_cert], _}},
        check(#{verify => verify_none, fail_if_no_peer_cert => true})
    ),
    %% `verify` defaults to `verify_none`.
    ?assertMatch(
        {error, {inconsistency_error, [verify, fail_if_no_peer_cert], _}},
        check(#{fail_if_no_peer_cert => true})
    ),
    %% The neighbour is accepted.
    ?assertMatch(
        {ok, #{verify := verify_none, fail_if_no_peer_cert := false}},
        check(#{verify => verify_none, fail_if_no_peer_cert => false})
    ).

verify_peer_needs_a_client_ca_test() ->
    ?assertMatch(
        {error, {inconsistency_error, [verify, cacertfile], _}},
        check(#{verify => verify_peer})
    ),
    ?assertMatch(
        {ok, #{verify := verify_peer, cacerts := [_]}},
        (check_with([ca()]))(#{verify => verify_peer})
    ).

fail_if_no_peer_cert_defaults_as_ssl_does_test() ->
    %% OTP's server default is `Verify =:= verify_peer`
    %% (`ssl_config.erl:714-715`).
    ?assertMatch(
        {ok, #{fail_if_no_peer_cert := true}},
        (check_with([ca()]))(#{verify => verify_peer})
    ),
    ?assertMatch(
        {ok, #{fail_if_no_peer_cert := false}},
        (check_with([ca()]))(#{
            verify => verify_peer, fail_if_no_peer_cert => false
        })
    ),
    ?assertEqual(
        {ok, #{
            verify => verify_none, fail_if_no_peer_cert => false, cacerts => []
        }},
        check(#{})
    ).

%% =============================================================================
%% check_material/3
%% =============================================================================

matching_pairs_pass_test_() ->
    Pairs = [
        {"rsa_trad.crt", "rsa_trad.pem"},
        {"rsa_trad.crt", "rsa_p8.pem"},
        {"ec.crt", "ec.pem"},
        {"ec.crt", "ec_nopub.pem"},
        {"ec.crt", "ec_p8.pem"},
        {"ed.crt", "ed.pem"},
        {"pss.crt", "pss.pem"},
        {"pss.crt", "pss_as_rsa.pem"},
        {"rsa_trad.crt", "rsa_as_pss.pem"}
    ],
    [{C ++ " " ++ K, ?_assertEqual(ok, material(C, K))} || {C, K} <- Pairs].

same_family_mismatches_are_refused_test_() ->
    %% The sign-and-verify step decides these: the families match.
    Pairs = [
        {"other_rsa.crt", "rsa_trad.pem"},
        {"other_rsa.crt", "rsa_p8.pem"},
        {"pss.crt", "pss2.pem"},
        {"rsa_trad.crt", "pss.pem"},
        {"pss.crt", "rsa_trad.pem"},
        {"ec.crt", "ec2.pem"},
        {"ed.crt", "ed2.pem"}
    ],
    [
        {C ++ " " ++ K, ?_assertMatch({error, keyfile, _}, material(C, K))}
     || {C, K} <- Pairs
    ].

other_families_are_refused_test_() ->
    %% The family match decides these; sign-and-verify would raise on them
    %% (`{badarg, _, "Bad digest type"}` for an Ed25519 key and an EC
    %% certificate, probed).
    Pairs = [
        {"ec.crt", "rsa_trad.pem"},
        {"ed.crt", "ec.pem"},
        {"ec.crt", "ed.pem"},
        %% Another curve: an EC family carries its named curve.
        {"ec.crt", "ec_p384.pem"}
    ],
    [
        {C ++ " " ++ K, ?_assertMatch({error, keyfile, _}, material(C, K))}
     || {C, K} <- Pairs
    ].

families_bondy_does_not_serve_are_refused_test_() ->
    [
        ?_assertMatch({error, keyfile, _}, material("dsa.crt", "dsa.pem")),
        ?_assertMatch({error, keyfile, _}, material("mldsa.crt", "mldsa.pem")),
        %% A key-agreement key cannot sign.
        ?_assertMatch({error, keyfile, _}, material("ec.crt", "x25519.pem"))
    ].

-doc """
No damaged certificate or key raises: every byte of each matching pair's
certificate DER, then of its key DER, is flipped in turn, and the check answers
`ok` or a refusal. The flips reach `public_key`'s inner decoders
(`function_clause`, `{asn1, _}` exits) and crypto's sign and verify
(`{Tag, {File, Line}, Description}`), which the plain garbage case does not.
A flip can leave a usable pair (for example inside the certificate's
signature), so `ok` is a correct answer too.
""".
no_damaged_material_raises_test_() ->
    Pairs = [
        {"rsa_trad.crt", "rsa_trad.pem"},
        {"ec.crt", "ec.pem"},
        {"ec.crt", "ec_p8.pem"},
        {"ed.crt", "ed.pem"},
        {"pss.crt", "pss.pem"}
    ],
    {timeout, 300, fun() ->
        lists:foreach(
            fun({C, K}) ->
                CertDer = cert(C),
                {Type, KeyDer} = key(K),
                [
                    answers(C, I, fun() ->
                        bondy_cert_manager:check_material(
                            flip(CertDer, I), [], {Type, KeyDer}
                        )
                    end)
                 || I <- lists:seq(0, byte_size(CertDer) - 1)
                ],
                [
                    answers(K, I, fun() ->
                        bondy_cert_manager:check_material(
                            CertDer, [], {Type, flip(KeyDer, I)}
                        )
                    end)
                 || I <- lists:seq(0, byte_size(KeyDer) - 1)
                ]
            end,
            Pairs
        )
    end}.

pem_that_is_not_pem_is_refused_test() ->
    ?assertEqual(
        error,
        bondy_cert_manager:decode_pem(~"-----BEGIN CERTIFICATE-----\nMIIB\n")
    ),
    ?assertEqual(
        error,
        bondy_cert_manager:decode_pem(
            ~"-----BEGIN CERTIFICATE-----\nM!I@B\n-----END CERTIFICATE-----\n"
        )
    ),
    ?assertEqual(
        error,
        bondy_cert_manager:decode_pem(
            ~"-----BEGIN CERTIFICATE-----\nMIIBa\n-----END CERTIFICATE-----\n"
        )
    ),
    ?assertMatch(
        {ok, [{'Certificate', _, not_encrypted}]},
        bondy_cert_manager:decode_pem(
            element(2, file:read_file(fixture("ec.crt")))
        )
    ).

garbage_is_refused_test() ->
    {Type, KeyDer} = key("ec.pem"),
    ?assertMatch(
        {error, certfile, _},
        bondy_cert_manager:check_material(<<1, 2, 3>>, [], {Type, KeyDer})
    ),
    ?assertMatch(
        {error, keyfile, _},
        bondy_cert_manager:check_material(
            cert("ec.crt"), [], {'ECPrivateKey', <<1, 2, 3>>}
        )
    ),
    %% A garbage certificate in the chain is refused too.
    ?assertMatch(
        {error, certfile, _},
        bondy_cert_manager:check_material(
            cert("ec.crt"), [<<1, 2, 3>>], {Type, KeyDer}
        )
    ).

an_encrypted_key_is_refused_test() ->
    {ok, Pem} = file:read_file(fixture("ec_encrypted.pem")),
    {error, Why} = bondy_cert_manager:parse_key_entry(
        public_key:pem_decode(Pem)
    ),
    ?assertNotEqual(nomatch, binary:match(Why, ~"encrypted")).

%% =============================================================================
%% socket_opts/3
%% =============================================================================

the_stored_values_replace_the_configured_ones_test() ->
    Base = [
        {certfile, "/server.crt"},
        {keyfile, "/server.key"},
        {cacertfile, "/configured_ca.pem"},
        {versions, ['tlsv1.3']}
    ],
    Opts = bondy_cert_manager:socket_opts(
        Base, chain_cert(), client_auth([ca()])
    ),
    #{cert := Leaf, chain := Chain} = chain_cert(),
    ?assertEqual([{cacerts, [ca()]}], [O || {cacerts, _} = O <- Opts]),
    ?assertEqual([{cert, [Leaf | Chain]}], [O || {cert, _} = O <- Opts]),
    ?assertEqual([verify_peer], proplists:get_all_values(verify, Opts)),
    ?assertEqual(
        [true], proplists:get_all_values(fail_if_no_peer_cert, Opts)
    ),
    [
        ?assertNot(proplists:is_defined(K, Opts))
     || K <- [cacertfile, certfile, keyfile]
    ],
    ?assertEqual([['tlsv1.3']], proplists:get_all_values(versions, Opts)).

no_client_ca_leaves_no_trust_store_test() ->
    Base = [{cacertfile, "/configured_ca.pem"}, {cacerts, [ca()]}],
    Opts = bondy_cert_manager:socket_opts(Base, chain_cert(), #{
        verify => verify_none, fail_if_no_peer_cert => false, cacerts => []
    }),
    ?assertNot(proplists:is_defined(cacerts, Opts)),
    ?assertNot(proplists:is_defined(cacertfile, Opts)).

no_stored_client_auth_keeps_the_configured_one_test() ->
    Base = [
        {verify, verify_peer},
        {fail_if_no_peer_cert, true},
        {cacertfile, "/configured_ca.pem"}
    ],
    Opts = bondy_cert_manager:socket_opts(Base, chain_cert(), undefined),
    ?assertEqual(
        Base,
        [
            O
         || {K, _} = O <- Opts,
            lists:member(K, [verify, fail_if_no_peer_cert, cacertfile])
        ]
    ),
    ?assertNot(proplists:is_defined(cacerts, Opts)).

every_duplicate_is_replaced_test() ->
    %% ssl takes the last occurrence of a duplicated option, and a non-empty
    %% `certs_keys` makes it ignore `cert` and `key`.
    Base = [
        {verify, verify_none},
        {cert, <<"configured">>},
        {cacertfile, "/a.pem"},
        {certs_keys, [#{certfile => "/b.crt", keyfile => "/b.key"}]},
        {verify, verify_none},
        {cert, <<"configured">>},
        {cacertfile, "/b.pem"},
        {password, "secret"}
    ],
    Opts = bondy_cert_manager:socket_opts(
        Base, chain_cert(), client_auth([ca()])
    ),
    ?assertEqual([verify_peer], proplists:get_all_values(verify, Opts)),
    ?assertEqual(1, length(proplists:get_all_values(cert, Opts))),
    [
        ?assertNot(proplists:is_defined(K, Opts))
     || K <- [cacertfile, certs_keys, password]
    ].

the_key_is_a_sign_fun_that_prints_no_key_bytes_test() ->
    Opts = bondy_cert_manager:socket_opts([], chain_cert(), undefined),
    [#{algorithm := ecdsa, sign_fun := Fun} = Key] =
        proplists:get_all_values(key, Opts),
    ?assertEqual([algorithm, sign_fun], lists:sort(maps:keys(Key))),
    ?assert(is_function(Fun, 3)),
    #'ECPrivateKey'{privateKey = Secret} = decoded_key("chain_leaf.pem"),
    Printed = lists:flatten(io_lib:format("~p", [Opts])),
    Bytes = string:trim(
        io_lib:format("~w", [binary:part(Secret, 0, 8)]), both, "<>"
    ),
    ?assertEqual(nomatch, string:find(Printed, lists:flatten(Bytes))).

the_sign_fun_forwards_the_options_ssl_gives_test() ->
    %% ssl passes the PSS options when an RSA key signs under
    %% `rsa_pss_rsae`; a fun that dropped them would sign PKCS#1 v1.5.
    {Type, Der} = key("rsa_trad.pem"),
    Server = #{cert => cert("rsa_trad.crt"), chain => [], key => {Type, Der}},
    [#{algorithm := rsa, sign_fun := Fun}] =
        proplists:get_all_values(
            key, bondy_cert_manager:socket_opts([], Server, undefined)
        ),
    Pss = [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, 32}],
    Sig = Fun(~"msg", sha256, Pss),
    #'RSAPrivateKey'{modulus = N, publicExponent = E} = public_key:der_decode(
        Type, Der
    ),
    Pub = #'RSAPublicKey'{modulus = N, publicExponent = E},
    ?assert(public_key:verify(~"msg", sha256, Sig, Pub, Pss)),
    ?assertNot(public_key:verify(~"msg", sha256, Sig, Pub, [])).

the_algorithm_follows_the_key_form_test_() ->
    %% As `ssl_config:group_pairs/2` groups the same key given as DER.
    [
        ?_assertEqual(Alg, algorithm(C, K))
     || {C, K, Alg} <- [
            {"rsa_trad.crt", "rsa_trad.pem", rsa},
            {"rsa_trad.crt", "rsa_p8.pem", rsa},
            {"pss.crt", "pss.pem", rsa_pss_pss},
            {"pss.crt", "pss_as_rsa.pem", rsa},
            {"rsa_trad.crt", "rsa_as_pss.pem", rsa_pss_pss},
            {"ec.crt", "ec_p8.pem", ecdsa},
            {"ed.crt", "ed.pem", eddsa}
        ]
    ].

rsa_key_exchange_in_every_cipher_form_test_() ->
    Rsa = #{
        key_exchange => rsa,
        cipher => aes_128_cbc,
        mac => sha,
        prf => default_prf
    },
    Ecdhe = Rsa#{key_exchange => ecdhe_rsa},
    [
        ?_assertEqual(Expected, bondy_cert_manager:rsa_key_exchange(Ciphers))
     || {Ciphers, Expected} <- [
            {[Rsa], true},
            {[Ecdhe], false},
            {[Ecdhe, Rsa#{key_exchange => rsa_psk}], true},
            {[{rsa, aes_128_cbc, sha}], true},
            {[{ecdhe_rsa, aes_128_gcm, aead, sha256}], false},
            {["AES128-SHA"], true},
            {["RSA-PSK-AES128-CBC-SHA"], true},
            {["ECDHE-RSA-AES128-GCM-SHA256", "NOT-A-SUITE"], false},
            {"ECDHE-RSA-AES128-GCM-SHA256:AES128-SHA", true},
            {"ECDHE-RSA-AES128-GCM-SHA256", false},
            {[], false},
            {[<<192, 47>>], binary_codes},
            {[<<0, 47>>], binary_codes}
        ]
    ].

%% =============================================================================
%% HELPERS
%% =============================================================================

algorithm(CertFile, KeyFile) ->
    Server = #{cert => cert(CertFile), chain => [], key => key(KeyFile)},
    [#{algorithm := Alg}] = proplists:get_all_values(
        key, bondy_cert_manager:socket_opts([], Server, undefined)
    ),
    Alg.

%% The chain fixture: leaf and intermediate in one file.
chain_cert() ->
    {ok, Pem} = file:read_file(fixture("chain_leaf.crt")),
    [Leaf | Chain] = [
        D
     || {'Certificate', D, not_encrypted} <- public_key:pem_decode(Pem)
    ],
    #{cert => Leaf, chain => Chain, key => key("chain_leaf.pem")}.

client_auth(CACerts) ->
    #{verify => verify_peer, fail_if_no_peer_cert => true, cacerts => CACerts}.

decoded_key(File) ->
    {Type, Der} = key(File),
    public_key:der_decode(Type, Der).

check(Request) ->
    (check_with([]))(Request).

flip(Bin, I) ->
    <<Head:I/binary, Byte, Tail/binary>> = Bin,
    <<Head/binary, (Byte bxor 16#5A), Tail/binary>>.

answers(File, I, Fun) ->
    case Fun() of
        ok -> ok;
        {error, certfile, <<_/binary>>} -> ok;
        {error, keyfile, <<_/binary>>} -> ok
    end,
    {File, I}.

check_with(CACerts) ->
    fun(Request) ->
        bondy_cert_manager:check_client_auth(Request#{cacerts => CACerts})
    end.

ca() ->
    cert("rsa_trad.crt").

material(CertFile, KeyFile) ->
    bondy_cert_manager:check_material(cert(CertFile), [], key(KeyFile)).

cert(File) ->
    {ok, Pem} = file:read_file(fixture(File)),
    [{'Certificate', Der, not_encrypted}] = public_key:pem_decode(Pem),
    Der.

key(File) ->
    {ok, Pem} = file:read_file(fixture(File)),
    {ok, Key} = bondy_cert_manager:parse_key_entry(public_key:pem_decode(Pem)),
    Key.

%% =============================================================================
%% rotate_all_error/2
%% =============================================================================

%% A refused listener and one left suspended are both listed; the suspended
%% one decides the type. With refusals only, the type is invalid_value. An
%% ERROR reply validates its URI against `bondy_wamp`'s `uri_strictness`, so
%% the fixture starts that application.
rotate_all_lists_every_failed_listener_test_() ->
    {setup, fun() -> application:ensure_all_started(bondy_wamp) end,
        fun({ok, Started}) ->
            [ok = application:stop(A) || A <- lists:reverse(Started)]
        end,
        ?_test(rotate_all_lists_every_failed_listener())}.

rotate_all_lists_every_failed_listener() ->
    M = bondy_wamp_message:call(1, #{}, ~"bondy.cert_manager.rotate_all", []),
    Refused = {a, {invalid_value, certfile, "/x", ~"The file cannot be read."}},
    Suspended = {b, {unavailable, b, eaddrinuse}},
    Mixed = bondy_cert_manager_wamp_api:rotate_all_error(
        M, [Refused, Suspended]
    ),
    ?assertEqual(~"bondy.error.unavailable", Mixed#error.error_uri),
    ?assertEqual([~"a", ~"b"], listed(Mixed)),
    Only = bondy_cert_manager_wamp_api:rotate_all_error(M, [Refused]),
    ?assertEqual(~"bondy.error.invalid_value", Only#error.error_uri),
    ?assertEqual([~"a"], listed(Only)).

listed(#error{kwargs = #{~"details" := #{~"listeners" := Listeners}}}) ->
    [L || #{~"listener" := L} <- Listeners].

fixture(File) ->
    filename:join([filename:dirname(?FILE), "cert_fixtures", File]).
