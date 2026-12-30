#!/bin/bash
# Build included engine sources into this checkout, without sudo or installation.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
BREW_PREFIX="$(brew --prefix)"
ENGINE_PREFIX="$ROOT/build/engine-install"
ENGINE_DEPS="$ROOT/build/engine-deps"
# The app runs on macOS 15, so its engine has to as well. Homebrew libraries keep the
# minimum they were built for; build-release.sh checks the finished set.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
# pipe2() and fdclosedir() are new in macOS 26.4 and 27. Configure would find them in the
# SDK and the engine would then fail to start on anything older (issue #7). OwnTone and
# libinotify have their own fallbacks. CFLAGS below turns any other such call into an error.
export ac_cv_func_pipe2=no
export ac_cv_func_fdclosedir=no
export PATH="$BREW_PREFIX/opt/bison/bin:$BREW_PREFIX/opt/flex/bin:$PATH"
export ACLOCAL_PATH="$BREW_PREFIX/share/gettext/m4${ACLOCAL_PATH:+:$ACLOCAL_PATH}"
# Setting CFLAGS replaces configure's own "-g -O2", so optimisation must be named
# here. Without it the whole engine shipped unoptimised (found 21 Dec 2026).
export CFLAGS="-g -O2 -Werror=unguarded-availability-new -I$BREW_PREFIX/include -I$BREW_PREFIX/opt/sqlite/include -I$ENGINE_DEPS/include"
export LDFLAGS="-L$BREW_PREFIX/lib -L$BREW_PREFIX/opt/sqlite/lib -L$ENGINE_DEPS/lib"
export PKG_CONFIG_PATH="$ENGINE_DEPS/lib/pkgconfig:$BREW_PREFIX/lib/pkgconfig:$BREW_PREFIX/opt/openssl@3/lib/pkgconfig:$BREW_PREFIX/opt/sqlite/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
# Prefer Homebrew tools if installed; macOS also ships working flex/bison.
ENGINE_BISON="$BREW_PREFIX/opt/bison/bin/bison"
ENGINE_FLEX="$BREW_PREFIX/opt/flex/bin/flex"
[ -x "$ENGINE_BISON" ] || ENGINE_BISON="$(command -v bison)"
[ -x "$ENGINE_FLEX" ] || ENGINE_FLEX="$(command -v flex)"
export YACC="$ENGINE_BISON -y"
export LEX="$ENGINE_FLEX"
[ -f third_party/owntone/configure.ac ] || { echo 'Included engine source missing. Use the public source checkout.'; exit 1; }
mkdir -p build/engine-src
# Configure generates files: isolate them from the published source snapshot.
rsync -a --delete third_party/libinotify-kqueue/ build/engine-src/libinotify-kqueue/
rsync -a --delete third_party/owntone/ build/engine-src/owntone/
(
  cd build/engine-src/libinotify-kqueue
  autoreconf -fvi
  ./configure --prefix="$ENGINE_DEPS"
  make -j4
  make install
)
(
  cd build/engine-src/owntone
  autoreconf -fi
  ./configure --prefix="$ENGINE_PREFIX" --sysconfdir="$ENGINE_PREFIX/etc" --localstatedir="$ENGINE_PREFIX/var"
  grep -q '^CFLAGS = .*-O2' src/Makefile || { echo 'FATAL: engine configured without optimisation'; exit 1; }
  # make does not notice changed flags, so objects from an older configure would stay.
  make clean
  make -j4
)
./scripts/vendor-owntone.sh "$ROOT/build/engine-src/owntone/src/owntone" \
  "$ROOT/build/engine-src/owntone/sqlext/.libs/owntone-sqlext.so" \
  "$ROOT/build/engine-src/owntone/htdocs"
python3 scripts/tests/engine-packaging.py
echo 'Engine built and vendored. Nothing was installed or launched.'
