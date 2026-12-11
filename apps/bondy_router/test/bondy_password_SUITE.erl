%% =============================================================================
%% SPDX-FileCopyrightText: 2016 - 2026 Leapsight
%% SPDX-License-Identifier: Apache-2.0
%% =============================================================================

-module(bondy_password_SUITE).
-include_lib("common_test/include/ct.hrl").
-include_lib("stdlib/include/assert.hrl").

-define(P1, <<"woBXiR2zFbDKu6Nrd_97UkG4Exo-e3j.nJWVW@24_J4zadU3uUiCrcs6Ea!m">>).
-define(P2, <<"An0therWe11KeptSecret">>).

-compile([nowarn_export_all, export_all]).

all() ->
    [
        future_apply_default,
        new_default,
        new_cra_too_low_iterations,
        new_cra_too_high_iterations,
        new_cra_above_legacy_cap_accepted,
        new_cra_invalid_kdf,
        new_cra_options,

        new_scram_too_low_iterations,
        new_scram_too_high_iterations,
        new_scram_options_pbkdf2,
        new_scram_options_argon2id13,

        hash_length_without_the_param_fails,
        a_record_with_no_version_is_a_1_0_record,
        a_record_of_an_unknown_version_is_refused
    ].

init_per_suite(Config) ->
    bondy_ct:start_bondy(),
    [{realm_uri, <<"com.myrealm">>} | Config].

end_per_suite(Config) ->
    {save_config, Config}.

future_apply_default(_) ->
    Protocol = bondy_config:get([security, password, protocol]),

    F = bondy_password:future(?P1),
    B = bondy_password:new(F, bondy_password:default_opts()),

    ?assertMatch(#{protocol := Protocol}, B),
    ?assertEqual(true, bondy_password:verify_string(?P1, B)),
    ?assertEqual(false, bondy_password:verify_string(<<"foo">>, B)).

new_default(_) ->
    Protocol = bondy_config:get([security, password, protocol]),

    A = bondy_password:new(?P1, bondy_password:default_opts()),

    ?assertMatch(#{protocol := Protocol}, A),
    ?assertEqual(true, bondy_password:verify_string(?P1, A)),
    ?assertEqual(false, bondy_password:verify_string(<<"foo">>, A)).

new_cra_too_low_iterations(_) ->
    ?assertError(
        {invalid_argument, iterations},
        bondy_password:new(?P1, #{
            protocol => cra,
            params => #{kdf => pbkdf2, iterations => 1000}
        })
    ).

new_cra_too_high_iterations(_) ->
    %% A value above the 10,000,000 iteration ceiling is rejected.
    ?assertError(
        {invalid_argument, iterations},
        bondy_password:new(?P1, #{
            protocol => cra,
            params => #{kdf => pbkdf2, iterations => 20000000}
        })
    ).

new_cra_above_legacy_cap_accepted(_) ->
    Opts = #{protocol => cra, params => #{kdf => pbkdf2, iterations => 100000}},
    A = bondy_password:new(?P1, Opts),
    ?assertMatch(#{params := #{iterations := 100000}}, A),
    ?assertEqual(true, bondy_password:verify_string(?P1, A)),
    ?assertEqual(false, bondy_password:verify_string(<<"foo">>, A)).

new_cra_invalid_kdf(_) ->
    ?assertError(
        {invalid_argument, kdf},
        bondy_password:new(?P1, #{
            protocol => cra,
            params => #{kdf => argon2id13}
        })
    ).

new_cra_options(_) ->
    Opts = #{
        protocol => cra,
        params => #{kdf => pbkdf2, iterations => 5000}
    },

    A = bondy_password:new(?P1, Opts),

    ?assertMatch(
        #{protocol := cra, params := #{kdf := pbkdf2, iterations := 5000}},
        A
    ),
    ?assertEqual(true, bondy_password:verify_string(?P1, A)),
    ?assertEqual(false, bondy_password:verify_string(<<"foo">>, A)),

    ok.

new_scram_too_low_iterations(_) ->
    ?assertError(
        {invalid_argument, iterations},
        bondy_password:new(?P1, #{
            protocol => scram,
            params => #{kdf => pbkdf2, iterations => 1000}
        })
    ),

    %% TEMPORARILY INVALID UNTIL WE REPLACE ARGON2id13 IMPLEMENTATION
    ?assertError(
        {invalid_argument, kdf},
        bondy_password:new(?P1, #{
            protocol => scram,
            params => #{kdf => argon2id13}
        })
    ).

new_scram_too_high_iterations(_) ->
    ?assertError(
        {invalid_argument, iterations},
        bondy_password:new(?P1, #{
            protocol => scram,
            params => #{kdf => pbkdf2, iterations => 20000000}
        })
    ),

    %% TEMPORARILY INVALID UNTIL WE REPLACE ARGON2id13 IMPLEMENTATION
    ?assertError(
        {invalid_argument, kdf},
        bondy_password:new(?P1, #{
            protocol => scram,
            params => #{kdf => argon2id13}
        })
    ).

new_scram_options_pbkdf2(_) ->
    Opts = #{
        protocol => scram,
        params => #{kdf => pbkdf2, iterations => 5000}
    },

    A = bondy_password:new(?P1, Opts),

    ?assertMatch(
        #{protocol := scram, params := #{kdf := pbkdf2, iterations := 5000}},
        A
    ),
    ?assertEqual(true, bondy_password:verify_string(?P1, A)),
    ?assertEqual(false, bondy_password:verify_string(?P2, A)),

    ok.

new_scram_options_argon2id13(_) ->
    Opts = #{
        protocol => scram,
        params => #{kdf => argon2id13}
    },

    %% TEMPORARILY INVALID UNTIL WE REPLACE ARGON2id13 IMPLEMENTATION
    ?assertError(
        {invalid_argument, kdf},
        bondy_password:new(?P1, Opts)
    ),

    ok.

%% A current-version record whose params carry no `hash_length` matches no
%% clause. `hash_length/1` used to call itself with the same record, so the
%% call runs in its own process under a deadline.
hash_length_without_the_param_fails(_) ->
    PW = bondy_password:from_data(cra, #{kdf => pbkdf2, iterations => 4096}, #{
        salt => ~"c2FsdA==", salted_password => ~"a2V5"
    }),
    {Pid, Ref} = spawn_monitor(fun() -> bondy_password:hash_length(PW) end),
    receive
        {'DOWN', Ref, process, Pid, Reason} ->
            ?assertMatch(
                {function_clause, [{bondy_password, hash_length, _, _} | _]},
                Reason
            )
    after 5000 ->
        exit(Pid, kill),
        ct:fail(hash_length_did_not_return)
    end.

%% A 1.0 record as stored before records carried a version: a hex PBKDF2-SHA
%% hash. `verify_hash/2` used to pass the hash to `verify_string/2`, which
%% hashed it again.
a_record_with_no_version_is_a_1_0_record(_) ->
    Salt = crypto:strong_rand_bytes(16),
    Hash = crypto:pbkdf2_hmac(sha, ?P1, Salt, 4096, 20),
    PW = #{
        auth_name => pbkdf2,
        hash_func => sha,
        salt => Salt,
        iterations => 4096,
        hash_pass => binary:encode_hex(Hash, lowercase)
    },
    ?assertEqual(20, bondy_password:hash_length(PW)),
    ?assert(bondy_password:verify_hash(Hash, PW)),
    ?assertNot(bondy_password:verify_hash(crypto:strong_rand_bytes(20), PW)),
    ?assert(bondy_password:verify_string(?P1, PW)),
    ?assertNot(bondy_password:verify_string(~"NotThePassword1", PW)).

%% A version this release does not know is not read as 1.0.
a_record_of_an_unknown_version_is_refused(_) ->
    PW = #{version => ~"9.9", hash_pass => ~"00", salt => ~"s"},
    ?assertError(function_clause, bondy_password:hash_length(PW)),
    ?assertError(function_clause, bondy_password:verify_hash(~"h", PW)),
    ?assertError(function_clause, bondy_password:verify_string(?P1, PW)).
