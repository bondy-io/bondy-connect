# syntax=docker/dockerfile:1.6
# =============================================================================
# SPDX-FileCopyrightText: 2016 - 2026 Leapsight
# SPDX-License-Identifier: Apache-2.0
# =============================================================================
#
# Fleet-scale cluster image. Based on harness/m0-fly-spike/Dockerfile, with
# one deliberate difference: it does NOT `USER bondy:bondy` before the
# entrypoint. This image targets hundreds of thousands of connections and
# leveled's own 200K+ file-handle need, both requiring a raised nofile
# ulimit -- and only root can raise its own hard limit inside the container.
# setup.sh (this harness's entrypoint) raises the limit as root, then `su
# bondy` into the actual Bondy process; the raised rlimit is inherited across
# that privilege drop.
#
# Build context is the REPO ROOT (COPY . /bondy/src). Deploy with:
#   fly deploy --config harness/fleet-scale/fly.toml \
#              --dockerfile harness/fleet-scale/Dockerfile --remote-only
# run from the repo root (see harness/fleet-scale/run-fleet.sh).
# =============================================================================

# =============================================================================
# Build stage 1 — OTP-29 release build
# =============================================================================
FROM erlang:29.1.2 AS builder

# The base image bundles rebar3 3.27.0; the build uses 3.28.0.
ADD --chmod=755 --checksum=sha256:5a28b1cca082d3b023ec0f5df9d9f9d52557036c6f2a21c1ffa11b93a984dd42 \
    https://github.com/erlang/rebar3/releases/download/3.28.0/rebar3 \
    /usr/local/bin/rebar3

RUN --mount=type=cache,id=apt,sharing=locked,target=/var/cache/apt apt-get update && \
    apt-get -y install --no-install-recommends \
    build-essential \
    cmake \
    git && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /bondy/src

# Repo root is the build context.
COPY . /bondy/src

RUN mkdir -p /bondy/rel

# Some NIFs need a modern CMake policy floor on OTP-29 toolchains.
ENV CMAKE_POLICY_VERSION_MINIMUM=3.5

RUN rebar3 as docker tar && \
    tar -zxvf /bondy/src/_build/docker/rel/*/*.tar.gz -C /bondy/rel/

# =============================================================================
# Build stage 2 — runtime
# =============================================================================
FROM debian:trixie-20261005-slim AS runner

ENV BONDY_ERL_NODENAME=bondy@127.0.0.1
ENV BONDY_LOG_CONSOLE=console
ENV BONDY_LOG_LEVEL=info
ENV ERL_CRASH_DUMP=/dev/null
ENV ERL_DIST_PORT=27780
ENV PATH="/bondy/bin:$PATH"
ENV RELX_REPLACE_OS_VARS=true
ENV HOME="/bondy"

# libstdc++6: C++ stdlib for the crc32cer NIF (google/crc32c is C++).
# util-linux: provides setpriv, used by setup.sh to drop root -> bondy.
# /bondy, the bondy user's home, is chowned as in deployment/Dockerfile: the
# pre_start_cookie hook writes /bondy/.erlang.cookie at first start, and the
# node refuses to boot when it cannot.
RUN apt-get update && \
    apt-get -y upgrade && \
    apt-get -y install --no-install-recommends \
        bash procps openssl libstdc++6 util-linux \
    && apt-get -y autoremove && apt-get clean \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 1000 -r bondy \
    && useradd -u 1000 -r -g bondy -d /bondy -s /bin/bash -c "bondy" bondy \
    && mkdir -p /bondy/etc /bondy/data /bondy/log /bondy/tmp /bondy/run \
    && chown -R bondy:bondy /bondy /bondy/etc /bondy/data /bondy/log /bondy/tmp \
        /bondy/run

WORKDIR /bondy

# Deliberately NO `USER bondy:bondy` here -- see header comment. The
# container starts as root; setup.sh raises nofile then `su bondy`s in.

COPY --chown=bondy:bondy --from=builder /bondy/rel .

EXPOSE 18080/tcp
EXPOSE 18081/tcp
EXPOSE 18086/tcp

ENTRYPOINT ["bondy-connect", "foreground"]
