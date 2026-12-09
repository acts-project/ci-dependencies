#!/bin/bash

set -u
set -e
set -o pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}"   )" &> /dev/null && pwd   )

export SPACK_COLOR=always


function start_section() {
    local section_name="$1"
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::group::${section_name}"
    else
        echo "+ ${section_name}"
    fi
}

function end_section() {
  echo "" > /dev/null
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::endgroup::"
    fi
}


if [ -z "${SPACK_ROOT:-}" ]; then
    echo "SPACK_ROOT is not set"
    exit 1
fi

if [ -z "${COMPILER:-}" ]; then
    echo "COMPILER is not set"
    exit 1
fi

if [ -z "${CXXSTD:-}" ]; then
    echo "CXXSTD is not set"
    exit 1
fi

# Consume CXXSTD into a shell variable and drop it from the environment. Spack
# passes the ambient environment through to every package build, and `CXXSTD` is
# a name build systems use: nccl's makefiles/common.mk does
# `CXXSTD ?= -std=c++17` and then puts $(CXXSTD) straight into CXXFLAGS and
# NVCUFLAGS. Make treats an environment variable as already set, so `?=` never
# applies the default, our `CXXSTD=23` wins, and the compile line gets a bare
# `23`: `g++: error: 23: linker input file not found`.
#
# Nothing below needs it in the environment — it is only read to build the
# `packages:all:require` entry, cross-check ROOT, and name TARGET_TRIPLET — so
# unsetting it here (rather than around `spack install`) keeps it out of every
# child process. `set -u` is on, so a missed reference below fails loudly
# instead of quietly requesting an empty standard.
#
# COMPILER and FLAVOR are the same shape of hazard, but both are still needed in
# the environment further down, and no package has been seen to read them.
cxxstd="$CXXSTD"
unset CXXSTD

# Accelerator flavor: `host` (default) builds the plain CPU stack and is a no-op
# below. A non-host value (e.g. `cuda13`, `rocm7`) overlays the matching
# fragments under flavors/ onto the base environment and is appended to
# TARGET_TRIPLET so all downstream artifacts (lockfile, Dockerfile, image tag,
# buildcache) are namespaced automatically.
FLAVOR="${FLAVOR:-host}"


# --- TEMPORARY: provide crypt.h for ROOT's net/auth on newer Ubuntu images ---
# glibc no longer ships <crypt.h>; it now comes from libxcrypt (libcrypt-dev).
# The ubuntu2604 base image lacks it, so root@6.38 fails to build TAuthenticate.
# Install it here only where it's actually missing. Once verified, move this
# into the base image and delete this block.
if [ -f /etc/os-release ]; then
    . /etc/os-release
    if [ "${ID:-}" = "ubuntu" ] && [ ! -e /usr/include/crypt.h ]; then
        start_section "Install libcrypt-dev (temporary crypt.h shim)"
        # May run as the host user (local_build.py --user); apt needs root, so
        # fall back to sudo when we're not already root.
        if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
            SUDO=sudo
        else
            SUDO=""
        fi
        ${SUDO} apt-get update
        ${SUDO} apt-get install -y libcrypt-dev
        end_section
    fi
fi


start_section "Setting up spack from $SPACK_ROOT"
source "$SPACK_ROOT"/share/spack/setup-env.sh
end_section


echo "Spack version: $(spack --version)"

ln -sfn "$SCRIPT_DIR/spack_repo" .

start_section "Create environment"
if [ ! -d .spack-env ]; then
  rm -f spack.yaml
  spack env create -d . "$SCRIPT_DIR"/spack.yaml
fi
# `spack env create` has no overwrite flag, and the `spack config add` calls
# below persist into the env manifest. Reset ./spack.yaml from the source each
# run so stale entries (e.g. an old packages:all:require) don't accumulate
# across reused build directories — matching CI, which always starts fresh.
cp "$SCRIPT_DIR"/spack.yaml ./spack.yaml
# Both Docker steps mount the Spack checkout at /spack. Keep the store on
# that mount so the push step sees the installs and OCI layers contain /spack.
if [[ "$SPACK_ROOT" == /spack ]]; then
  spack -e . config add "config:install_tree:root:/spack/opt/spack"
fi
# spack -e . mirror set --autopush acts-spack-buildcache
end_section

start_section "Apply accelerator flavor: $FLAVOR"
if [ "$FLAVOR" = "host" ]; then
  echo "host flavor: no overlay applied"
else
  flavor_cfg="$SCRIPT_DIR/flavors/${FLAVOR}.yaml"
  flavor_specs="$SCRIPT_DIR/flavors/${FLAVOR}.specs"
  if [ ! -f "$flavor_cfg" ] && [ ! -f "$flavor_specs" ]; then
    echo "ERROR: unknown flavor '$FLAVOR' (no flavors/${FLAVOR}.yaml or .specs)" >&2
    exit 1
  fi
  # Merge the config delta (packages:/concretizer:/... sections) into the env.
  if [ -f "$flavor_cfg" ]; then
    echo "Merging config overlay $flavor_cfg"
    spack -e . config add -f "$flavor_cfg"
  fi
  # Add the extra specs, one per line; `#` comments and blank lines are ignored.
  # A line naming a package that is already a root spec in the base spack.yaml
  # is merged onto it via `spack change` (which overrides only the attributes
  # that actually conflict, e.g. flipping a variant, and leaves the rest of the
  # matched spec — version, other variants — untouched); a line naming a
  # package with no existing root spec falls back to `spack add` as a new one.
  if [ -f "$flavor_specs" ]; then
    while IFS= read -r line; do
      line="${line%%#*}"
      line="$(echo "$line" | xargs)"
      [ -n "$line" ] || continue
      if spack -e . change "$line" 2>/dev/null; then
        echo "Merged spec onto existing root spec: $line"
      else
        echo "Adding spec: $line"
        spack -e . add "$line"
      fi
    done < "$flavor_specs"
  fi
fi
end_section

start_section "List visible compilers"
# Debug aid for compiler discovery (e.g. alma10 finding no compiler).
echo "COMPILER=$COMPILER"
echo "COMPILER_PATH=${COMPILER_PATH:-<unset>}"
echo "CXX=${CXX:-<unset>}"
echo "CC=${CC:-<unset>}"
echo "which c++:  $(command -v c++ || echo '<not found>')"
echo "which g++:  $(command -v g++ || echo '<not found>')"
echo "which clang++: $(command -v clang++ || echo '<not found>')"
if [ -n "${CXX:-}" ] && command -v "$CXX" >/dev/null 2>&1; then
  echo "\$CXX version: $("$CXX" --version | head -1)"
fi
if [ -n "${COMPILER_PATH:-}" ]; then
# `spack compiler find <prefix>` only searches <prefix> and <prefix>/bin, but
# gcc-toolset keeps its binaries in <prefix>/usr/bin. On some images (e.g.
# alma10) the <prefix>/bin -> usr/bin symlink is absent, so search usr/bin
# explicitly. Non-existent hints are ignored by spack, so this is safe anywhere.
spack -e . compiler find --scope "env:$PWD" "$COMPILER_PATH" "$COMPILER_PATH/usr/bin"
else
spack -e . compiler find --scope "env:$PWD"
fi
spack -e . compiler list
end_section

start_section "Locate OpenGL"
"$SCRIPT_DIR"/opengl.sh
end_section

start_section "Select compiler and cxxstd"
spack -e . compiler list
echo "Looking for compiler: $COMPILER"
if [ -n "${COMPILER_MATCH_MAJOR:-}" ]; then
  # Opt-in for host builds, where the exact patch version pinned in the matrix
  # is unlikely to be what's actually installed: fall back to any compiler of
  # the same name and major version, and rewrite $COMPILER to the one found so
  # everything below (the require: entries, TARGET_TRIPLET) uses a real,
  # concretely-installed spec rather than the unmatched exact one.
  compiler_name="${COMPILER%@*}"
  compiler_major="${COMPILER#*@}"
  compiler_major="${compiler_major%%.*}"
  echo "COMPILER_MATCH_MAJOR set: matching ${compiler_name}@${compiler_major}.* instead of exact $COMPILER"
  resolved="$(spack -e . compiler list | grep -oE "${compiler_name}@${compiler_major}(\.[0-9]+)*\b" | head -1)"
  if [ -z "$resolved" ]; then
    echo "ERROR: no ${compiler_name}@${compiler_major}.x compiler found" >&2
    exit 1
  fi
  echo "Resolved $COMPILER -> $resolved"
  COMPILER="$resolved"
else
  spack -e . compiler list | grep "$COMPILER"
fi
# Require the compiler as the provider of the C/C++ language virtuals rather than
# as a blanket `%compiler` dependency on `packages:all` (which spack warns is
# really a provider requirement). Fortran is left unconstrained on purpose: the
# llvm/apple-clang matrix entries don't provide fortran, so it resolves freely
# (typically to gcc), matching the previous behavior.
spack -e . config add "packages:all:require:[\"cxxstd=$cxxstd\"]"
spack -e . config add "packages:c:require:[\"$COMPILER\"]"
spack -e . config add "packages:cxx:require:[\"$COMPILER\"]"
end_section

start_section "Concretize"
spack -e . concretize -Uf
spack -e . find -c
end_section

if [ -n "${SKIP_INSTALL:-}" ]; then
  echo "+ SKIP_INSTALL set: environment created and concretized; skipping 'spack install'."
else
  echo "+ Spack build"
  # The buildcache push includes build dependencies, even for cache hits.
  args="--include-build-deps --no-check-signature --show-log-on-error --concurrent-packages 8"
  if [ -n "${FAIL_FAST:-}" ]; then
    args="$args --fail-fast"
  fi
  if [ -n "${BUILD_JOBS:-}" ]; then
    args="$args -j $BUILD_JOBS"
  fi
  spack -e . install $args

  start_section "Verify ROOT C++ standard"
  root_config="$(spack -e . location -i root)/bin/root-config"
  root_cflags=$("$root_config" --cflags)
  echo "root-config --cflags: $root_cflags"
  if [[ "$root_cflags" =~ c[+][+]([0-9a-z]+) ]]; then
    root_cxxstd="${BASH_REMATCH[1]}"
  else
    root_cxxstd=""
  fi
  echo "ROOT C++ standard: '${root_cxxstd}' (expected '$cxxstd')"
  if [ "$root_cxxstd" != "$cxxstd" ]; then
    echo "ERROR: ROOT reports C++ standard '$root_cxxstd' but '$cxxstd' was requested"
    exit 1
  fi
  end_section
fi

function set_env {
  key="$1"
  value="$2"

  echo "=> ${key}=${value}"

  export "${key}=${value}"
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "${key}=${value}" >> "$GITHUB_ENV"
  fi
}

set_env TARGET_ARCH "$(spack arch --family)"
# `host` keeps the historical 3-token triplet byte-for-byte; any other flavor
# adds a fourth token so its artifacts never collide with the CPU stack.
if [ "$FLAVOR" = "host" ]; then
  set_env TARGET_TRIPLET "${TARGET_ARCH}_${COMPILER}_cxx${cxxstd}"
else
  set_env TARGET_TRIPLET "${TARGET_ARCH}_${COMPILER}_cxx${cxxstd}_${FLAVOR}"
fi
