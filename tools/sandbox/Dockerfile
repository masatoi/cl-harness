# tools/sandbox/Dockerfile — the image a mission's stdio cl-mcp runs in.
#
# Built by tools/sandbox/build.sh from a context it assembles on the host:
#   sbcl/       the host's SBCL (roswell's sbcl-bin), so FASLs and behaviour match
#   lib/        the source trees of cl-mcp, cl-spec and their dependencies
#   etc/        source-registry.conf (one :directory per .asd directory), systems.txt
#   bake.lisp   compiles etc/systems.txt into /opt/clh/fasl/ at build time
#   cl-mcp-stdio  the entry point the harness runs (src/agent/sandbox.lisp)
# No Quicklisp and no network: the build needs only the base image.
# Design: docs/superpowers/specs/2026-11-30-sandbox-design.md §2.1.

ARG BASE=ubuntu:24.04
FROM ${BASE}

COPY sbcl/ /opt/sbcl/
COPY lib/ /opt/clh/lib/
COPY etc/ /opt/clh/etc/
COPY bake.lisp /opt/clh/bake.lisp
COPY cl-mcp-stdio /opt/clh/bin/cl-mcp-stdio

# The baked sources compile to /opt/clh/fasl/ (read-only when the container
# runs: the harness starts it with --read-only). Everything else, the
# worktree's code among it, compiles to the user cache under XDG_CACHE_HOME,
# which is /tmp: a tmpfs at run time.
ENV SBCL_HOME=/opt/sbcl/lib/sbcl \
    PATH=/opt/sbcl/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    CL_SOURCE_REGISTRY="(:source-registry (:include \"/opt/clh/etc/source-registry.conf\") :ignore-inherited-configuration)" \
    ASDF_OUTPUT_TRANSLATIONS="(:output-translations (\"/opt/clh/lib/\" \"/opt/clh/fasl/\") :inherit-configuration)" \
    HOME=/tmp/home \
    XDG_CACHE_HOME=/tmp/cache \
    XDG_CONFIG_HOME=/tmp/config

# Three passes of bake.lisp: compile the systems of etc/systems.txt; drive the
# stdio server through what a mission's agent does, so that what cl-mcp loads
# only on first use is compiled too (the tool groups a mission enables are on);
# then fail if a fresh image would still compile anything.
RUN chmod 0755 /opt/clh/bin/cl-mcp-stdio \
 && sbcl --noinform --non-interactive --no-sysinit --no-userinit --load /opt/clh/bake.lisp \
 && CLH_BAKE_MODE=warm-up MCP_PROJECT_ROOT=/tmp/clh-bake/ MCP_ENABLE_TOOL_GROUPS=clhs,cl-spec \
      sbcl --noinform --non-interactive --no-sysinit --no-userinit --load /opt/clh/bake.lisp \
 && CLH_BAKE_MODE=check sbcl --noinform --non-interactive --no-sysinit --no-userinit \
      --load /opt/clh/bake.lisp \
 && rm -rf /tmp/* \
 && chmod -R a+rX /opt/sbcl /opt/clh

CMD ["/opt/clh/bin/cl-mcp-stdio"]
