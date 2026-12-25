#!/bin/bash
# Public Briglia CLI installer — prebuilt binaries, no GitHub account, no Swift.
#
#   curl -fsSL https://github.com/permaevidence/briglia-cli/releases/latest/download/install.sh | bash
#   wget -qO-  … | bash   (no curl)
#
# Downloads the prebuilt tarball for this OS/arch from the signed GitHub
# release channel and installs `briglia` + its resource bundle.
#
# AUTHENTICATION (docs/RELEASE_SIGNING_PLAN.md §8.2): when this machine has
# python3 and an Ed25519-capable openssl (proven against a LOCAL RFC 8032
# known vector, never against live content), the installer verifies the
# signed release envelope with the embedded public key, then downloads the
# exact version-pinned asset it authenticates, enforcing size and SHA-256.
# Linux requires a working verifier before any download. macOS tries its
# built-in verifier first and can still use the disclosed TLS bootstrap
# (checksum from the same origin) unless signed-only mode is requested.
# The FIRST install trusts the origin that served this script. The installed
# binary's pinned key protects every later update.
#
#   BRIGLIA_INSTALL_DIR=/some/bin   install location. Default: ~/.local/bin
#                               (user-writable, so remote /upgrade from
#                               Telegram never needs a sudo password);
#                               /usr/local/bin when running as root.
#   BRIGLIA_RELEASE_BASE=…          alternate releases base (staging/testing)
#   BRIGLIA_SIGNED_ONLY=1           require signature verification on macOS too.
#                               Linux always requires verification.
#   BRIGLIA_INSTALL_LOCK_WAIT=60    seconds to wait for the shared placement
#                               lock (another install placing Briglia now).
#
# scripts/get-briglia.sh in the repo is the source of truth; the release
# workflow publishes it as the `install.sh` asset of every release.
set -euo pipefail

RELEASE_BASE="${BRIGLIA_RELEASE_BASE:-https://github.com/permaevidence/briglia-cli/releases}"
# Stamped at the key ceremony (64 hex chars of the raw Ed25519 public key).
# Empty = pre-ceremony build. Only macOS can use the TLS bootstrap.
BRIGLIA_RELEASE_PUBKEY_HEX="621031636aa2bb2edb64a58f2f72de7bc3559b08d717c79b4251f8b1e35b8a95" # STAMP-INSTALLER-KEY

OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS-$ARCH" in
    Darwin-arm64)           PLATFORM="macos-arm64";  BUNDLE_NAME="briglia-cli_briglia.bundle" ;;
    Darwin-x86_64)
        echo "✖ Intel Macs are not supported yet — Briglia CLI ships for Apple Silicon (M1+)."
        exit 1 ;;
    Linux-x86_64)           PLATFORM="linux-x64";    BUNDLE_NAME="briglia-cli_briglia.resources" ;;
    Linux-aarch64|Linux-arm64) PLATFORM="linux-arm64"; BUNDLE_NAME="briglia-cli_briglia.resources" ;;
    *)
        echo "✖ Unsupported platform: $OS $ARCH"
        exit 1 ;;
esac

# curl when available, wget otherwise (Ubuntu Touch and other minimal
# systems ship wget but no curl — and their tiny read-only root fs makes
# "just apt install curl" a trap, so the installer must not require it).
if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fSL --retry 3 -o "$1" "$2"; }
elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -q -O "$1" "$2"; }
else
    echo "✖ Neither curl nor wget is available — one of them is required."
    exit 1
fi
command -v tar  >/dev/null 2>&1 || { echo "✖ tar is required.";  exit 1; }

# The prebuilt Linux binary statically links the Swift runtime but still
# needs the system's libcurl and libxml2 (Foundation's networking/XML).
if [ "$OS" = "Linux" ]; then
    missing=""
    if command -v ldconfig >/dev/null 2>&1; then
        # grep must read ldconfig to EOF: `grep -q` exits at the first match,
        # ldconfig then dies of SIGPIPE, and under `pipefail` the pipeline
        # reports failure although the library IS installed (false "missing
        # libxml2" seen on a Debian box, 2026-08-22 and 2026-09-01).
        ldconfig -p 2>/dev/null | grep 'libcurl\.so\.4' >/dev/null || missing="$missing libcurl4"
        ldconfig -p 2>/dev/null | grep 'libxml2\.so\.2' >/dev/null || missing="$missing libxml2"
    fi
    if [ -n "$missing" ]; then
        echo "✖ Missing system libraries:$missing"
        if command -v apt-get >/dev/null 2>&1; then
            # On systems with a tiny root filesystem (e.g. Ubuntu Touch's
            # ~3 GB read-only image) `apt update` alone can fill the disk.
            ROOT_FREE_KB="$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')"
            if [ -n "${ROOT_FREE_KB:-}" ] && [ "$ROOT_FREE_KB" -lt 512000 ] 2>/dev/null; then
                echo "  ⚠ Your root filesystem has <500 MB free — 'apt update' may fill it."
                echo "    Clean up afterwards with: sudo rm -rf /var/lib/apt/lists/* && sudo apt-get clean"
            fi
            echo "  Install them with: sudo apt-get install -y$missing"
        elif command -v dnf >/dev/null 2>&1; then
            echo "  Install them with: sudo dnf install -y libcurl libxml2"
        elif command -v pacman >/dev/null 2>&1; then
            echo "  Install them with: sudo pacman -S curl libxml2"
        fi
        echo "  Then re-run this installer."
        exit 1
    fi
fi

TARBALL="briglia-$PLATFORM.tar.gz"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# Ed25519-capable openssl: must ACCEPT the RFC 8032 TEST 2 vector and
# REJECT a tampered copy of it. A capability probe over a local known
# vector — a live signature failure is never misread as "unsupported".
probe_openssl() {
    local ossl="$1" d="$TMP/probe"
    rm -rf "$d"; mkdir -p "$d"
    python3 - "$d" <<'PYEOF' || return 1
import sys
d = sys.argv[1]
pub = bytes.fromhex("302a300506032b6570032100"
                    "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c")
open(d + "/pub.der", "wb").write(pub)
open(d + "/msg", "wb").write(bytes.fromhex("72"))
sig = bytes.fromhex("92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
                    "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00")
open(d + "/sig", "wb").write(sig)
bad = bytearray(sig); bad[0] ^= 1
open(d + "/badsig", "wb").write(bytes(bad))
PYEOF
    "$ossl" pkey -pubin -inform DER -in "$d/pub.der" -out "$d/pub.pem" 2>/dev/null || return 1
    "$ossl" pkeyutl -verify -rawin -pubin -inkey "$d/pub.pem" \
        -in "$d/msg" -sigfile "$d/sig" >/dev/null 2>&1 || return 1
    if "$ossl" pkeyutl -verify -rawin -pubin -inkey "$d/pub.pem" \
        -in "$d/msg" -sigfile "$d/badsig" >/dev/null 2>&1; then return 1; fi
    return 0
}

# macOS (plan §35.4): stock macOS has no Ed25519-capable openssl (LibreSSL)
# and, without the developer tools, /usr/bin/python3 is a stub whose first run
# opens a modal "install the command line developer tools" dialog. The
# signature is verified there by a JXA script (osascript, on every Mac). Its
# capability check runs here, before anything is fetched: only a failure HERE
# selects the disclosed TLS-only path; once it passed, every later failure
# aborts the install.
darwin_real_python3() {
    local p d
    p="$(command -v python3 2>/dev/null)" || return 1
    [ -n "$p" ] || return 1
    # Any name for Apple's stub (a link, a copy on PATH) counts as the stub.
    if [ "$p" = "/usr/bin/python3" ] || [ "$p" -ef /usr/bin/python3 ]; then
        d="$(/usr/bin/xcode-select -p 2>/dev/null)" || return 1
        [ -n "$d" ] && [ -x "$d/usr/bin/python3" ] || return 1
    fi
    return 0
}

write_jxa_verifier() {
    cat > "$1" <<'JSEOF'
// BEGIN BRIGLIA ED25519 CORE
// Ed25519 signature verification for the installer on stock macOS.
// The field arithmetic, SHA-512 and point code are a port of the verify path
// of TweetNaCl-js 0.14.5 (Dmitry Chestnykh and Devi Mandiri, derived from
// TweetNaCl 20140427 by Bernstein, van Gastel, Janssen, Lange, Schwabe and
// Smetsers), which is in the public domain. Briglia's additions: S < L,
// a canonical public key encoding, and the byte-level API below.
var BrigliaEd25519 = (function () {
'use strict';
function gf(init) { var i, r = new Float64Array(16); if (init) for (i = 0; i < init.length; i++) r[i] = init[i]; return r; }
function u64(h, l) { this.hi = h | 0 >>> 0; this.lo = l | 0 >>> 0; }
var gf0 = gf(), gf1 = gf([1]),
  D = gf([0x78a3, 0x1359, 0x4dca, 0x75eb, 0xd8ab, 0x4141, 0x0a4d, 0x0070, 0xe898, 0x7779, 0x4079, 0x8cc7, 0xfe73, 0x2b6f, 0x6cee, 0x5203]),
  D2 = gf([0xf159, 0x26b2, 0x9b94, 0xebd6, 0xb156, 0x8283, 0x149a, 0x00e0, 0xd130, 0xeef3, 0x80f2, 0x198e, 0xfce7, 0x56df, 0xd9dc, 0x2406]),
  X = gf([0xd51a, 0x8f25, 0x2d60, 0xc956, 0xa7b2, 0x9525, 0xc760, 0x692c, 0xdc5c, 0xfdd6, 0xe231, 0xc0a4, 0x53fe, 0xcd6e, 0x36d3, 0x2169]),
  Y = gf([0x6658, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666, 0x6666]),
  I = gf([0xa0b0, 0x4a0e, 0x1b27, 0xc4ee, 0xe478, 0xad2f, 0x1806, 0x2f43, 0xd7a7, 0x3dfb, 0x0099, 0x2b4d, 0xdf0b, 0x4fc1, 0x2480, 0x2b83]);
function dl64(x, i) { var h = (x[i] << 24) | (x[i+1] << 16) | (x[i+2] << 8) | x[i+3]; var l = (x[i+4] << 24) | (x[i+5] << 16) | (x[i+6] << 8) | x[i+7]; return new u64(h, l); }
function ts64(x, i, u) { x[i] = (u.hi >> 24) & 0xff; x[i+1] = (u.hi >> 16) & 0xff; x[i+2] = (u.hi >> 8) & 0xff; x[i+3] = u.hi & 0xff; x[i+4] = (u.lo >> 24) & 0xff; x[i+5] = (u.lo >> 16) & 0xff; x[i+6] = (u.lo >> 8) & 0xff; x[i+7] = u.lo & 0xff; }
function vn(x, xi, y, yi, n) { var i, d = 0; for (i = 0; i < n; i++) d |= x[xi+i] ^ y[yi+i]; return (1 & ((d - 1) >>> 8)) - 1; }
function crypto_verify_32(x, xi, y, yi) { return vn(x, xi, y, yi, 32); }
function set25519(r, a) { var i; for (i = 0; i < 16; i++) r[i] = a[i] | 0; }
function car25519(o) { var c, i; for (i = 0; i < 16; i++) { o[i] += 65536; c = Math.floor(o[i] / 65536); o[(i+1)*(i<15?1:0)] += c - 1 + 37 * (c-1) * (i===15?1:0); o[i] -= (c * 65536); } }
function sel25519(p, q, b) { var t, c = ~(b-1); for (var i = 0; i < 16; i++) { t = c & (p[i] ^ q[i]); p[i] ^= t; q[i] ^= t; } }
function pack25519(o, n) {
  var i, j, b, m = gf(), t = gf();
  for (i = 0; i < 16; i++) t[i] = n[i];
  car25519(t); car25519(t); car25519(t);
  for (j = 0; j < 2; j++) {
    m[0] = t[0] - 0xffed;
    for (i = 1; i < 15; i++) { m[i] = t[i] - 0xffff - ((m[i-1] >> 16) & 1); m[i-1] &= 0xffff; }
    m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1);
    b = (m[15] >> 16) & 1; m[14] &= 0xffff;
    sel25519(t, m, 1-b);
  }
  for (i = 0; i < 16; i++) { o[2*i] = t[i] & 0xff; o[2*i+1] = t[i] >> 8; }
}
function neq25519(a, b) { var c = new Uint8Array(32), d = new Uint8Array(32); pack25519(c, a); pack25519(d, b); return crypto_verify_32(c, 0, d, 0); }
function par25519(a) { var d = new Uint8Array(32); pack25519(d, a); return d[0] & 1; }
function unpack25519(o, n) { var i; for (i = 0; i < 16; i++) o[i] = n[2*i] + (n[2*i+1] << 8); o[15] &= 0x7fff; }
function A(o, a, b) { for (var i = 0; i < 16; i++) o[i] = (a[i] + b[i]) | 0; }
function Z(o, a, b) { for (var i = 0; i < 16; i++) o[i] = (a[i] - b[i]) | 0; }
function M(o, a, b) {
  var i, j, t = new Float64Array(31);
  for (i = 0; i < 31; i++) t[i] = 0;
  for (i = 0; i < 16; i++) for (j = 0; j < 16; j++) t[i+j] += a[i] * b[j];
  for (i = 0; i < 15; i++) t[i] += 38 * t[i+16];
  for (i = 0; i < 16; i++) o[i] = t[i];
  car25519(o); car25519(o);
}
function S(o, a) { M(o, a, a); }
function inv25519(o, i) { var c = gf(), a; for (a = 0; a < 16; a++) c[a] = i[a]; for (a = 253; a >= 0; a--) { S(c, c); if (a !== 2 && a !== 4) M(c, c, i); } for (a = 0; a < 16; a++) o[a] = c[a]; }
function pow2523(o, i) { var c = gf(), a; for (a = 0; a < 16; a++) c[a] = i[a]; for (a = 250; a >= 0; a--) { S(c, c); if (a !== 1) M(c, c, i); } for (a = 0; a < 16; a++) o[a] = c[a]; }
function add64() {
  var a = 0, b = 0, c = 0, d = 0, m16 = 65535, l, h, i;
  for (i = 0; i < arguments.length; i++) { l = arguments[i].lo; h = arguments[i].hi; a += (l & m16); b += (l >>> 16); c += (h & m16); d += (h >>> 16); }
  b += (a >>> 16); c += (b >>> 16); d += (c >>> 16);
  return new u64((c & m16) | (d << 16), (a & m16) | (b << 16));
}
function shr64(x, c) { return new u64((x.hi >>> c), (x.lo >>> c) | (x.hi << (32 - c))); }
function xor64() { var l = 0, h = 0, i; for (i = 0; i < arguments.length; i++) { l ^= arguments[i].lo; h ^= arguments[i].hi; } return new u64(h, l); }
function R(x, c) {
  var h, l, c1 = 32 - c;
  if (c < 32) { h = (x.hi >>> c) | (x.lo << c1); l = (x.lo >>> c) | (x.hi << c1); }
  else if (c < 64) { h = (x.lo >>> c) | (x.hi << c1); l = (x.hi >>> c) | (x.lo << c1); }
  return new u64(h, l);
}
function Ch(x, y, z) { return new u64((x.hi & y.hi) ^ (~x.hi & z.hi), (x.lo & y.lo) ^ (~x.lo & z.lo)); }
function Maj(x, y, z) { return new u64((x.hi & y.hi) ^ (x.hi & z.hi) ^ (y.hi & z.hi), (x.lo & y.lo) ^ (x.lo & z.lo) ^ (y.lo & z.lo)); }
function Sigma0(x) { return xor64(R(x, 28), R(x, 34), R(x, 39)); }
function Sigma1(x) { return xor64(R(x, 14), R(x, 18), R(x, 41)); }
function sigma0(x) { return xor64(R(x, 1), R(x, 8), shr64(x, 7)); }
function sigma1(x) { return xor64(R(x, 19), R(x, 61), shr64(x, 6)); }
var Kh = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,0xca273ece,0xd186b8c7,0xeada7dd6,0xf57d4f7f,0x06f067aa,0x0a637dc5,0x113f9804,0x1b710b35,0x28db77f5,0x32caab7b,0x3c9ebe0a,0x431d67c4,0x4cc5d4be,0x597f299c,0x5fcb6fab,0x6c44198c];
var Kl = [0xd728ae22,0x23ef65cd,0xec4d3b2f,0x8189dbbc,0xf348b538,0xb605d019,0xaf194f9b,0xda6d8118,0xa3030242,0x45706fbe,0x4ee4b28c,0xd5ffb4e2,0xf27b896f,0x3b1696b1,0x25c71235,0xcf692694,0x9ef14ad2,0x384f25e3,0x8b8cd5b5,0x77ac9c65,0x592b0275,0x6ea6e483,0xbd41fbd4,0x831153b5,0xee66dfab,0x2db43210,0x98fb213f,0xbeef0ee4,0x3da88fc2,0x930aa725,0xe003826f,0x0a0e6e70,0x46d22ffc,0x5c26c926,0x5ac42aed,0x9d95b3df,0x8baf63de,0x3c77b2a8,0x47edaee6,0x1482353b,0x4cf10364,0xbc423001,0xd0f89791,0x0654be30,0xd6ef5218,0x5565a910,0x5771202a,0x32bbd1b8,0xb8d2d0c8,0x5141ab53,0xdf8eeb99,0xe19b48a8,0xc5c95a63,0xe3418acb,0x7763e373,0xd6b2b8a3,0x5defb2fc,0x43172f60,0xa1f0ab72,0x1a6439ec,0x23631e28,0xde82bde9,0xb2c67915,0xe372532b,0xea26619c,0x21c0c207,0xcde0eb1e,0xee6ed178,0x72176fba,0xa2c898a6,0xbef90dae,0x131c471b,0x23047d84,0x40c72493,0x15c9bebc,0x9c100d4c,0xcb3e42b6,0xfc657e2a,0x3ad6faec,0x4a475817];
var K = []; for (var ki = 0; ki < 80; ki++) K.push(new u64(Kh[ki], Kl[ki]));
function crypto_hashblocks(x, m, n) {
  var z = [], b = [], a = [], w = [], t, i, j, pos = 0;
  for (i = 0; i < 8; i++) z[i] = a[i] = dl64(x, 8*i);
  while (n >= 128) {
    for (i = 0; i < 16; i++) w[i] = dl64(m, 8*i+pos);
    for (i = 0; i < 80; i++) {
      for (j = 0; j < 8; j++) b[j] = a[j];
      t = add64(a[7], Sigma1(a[4]), Ch(a[4], a[5], a[6]), K[i], w[i%16]);
      b[7] = add64(t, Sigma0(a[0]), Maj(a[0], a[1], a[2]));
      b[3] = add64(b[3], t);
      for (j = 0; j < 8; j++) a[(j+1)%8] = b[j];
      if (i%16 === 15) for (j = 0; j < 16; j++) w[j] = add64(w[j], w[(j+9)%16], sigma0(w[(j+1)%16]), sigma1(w[(j+14)%16]));
    }
    for (i = 0; i < 8; i++) { a[i] = add64(a[i], z[i]); z[i] = a[i]; }
    pos += 128; n -= 128;
  }
  for (i = 0; i < 8; i++) ts64(x, 8*i, z[i]);
  return n;
}
var iv = [0x6a,0x09,0xe6,0x67,0xf3,0xbc,0xc9,0x08,0xbb,0x67,0xae,0x85,0x84,0xca,0xa7,0x3b,0x3c,0x6e,0xf3,0x72,0xfe,0x94,0xf8,0x2b,0xa5,0x4f,0xf5,0x3a,0x5f,0x1d,0x36,0xf1,0x51,0x0e,0x52,0x7f,0xad,0xe6,0x82,0xd1,0x9b,0x05,0x68,0x8c,0x2b,0x3e,0x6c,0x1f,0x1f,0x83,0xd9,0xab,0xfb,0x41,0xbd,0x6b,0x5b,0xe0,0xcd,0x19,0x13,0x7e,0x21,0x79];
function crypto_hash(out, m, n) {
  var h = new Uint8Array(64), x = new Uint8Array(256), i, b = n;
  for (i = 0; i < 64; i++) h[i] = iv[i];
  crypto_hashblocks(h, m, n);
  n %= 128;
  for (i = 0; i < 256; i++) x[i] = 0;
  for (i = 0; i < n; i++) x[i] = m[b-n+i];
  x[n] = 128;
  n = 256 - 128 * (n < 112 ? 1 : 0);
  x[n-9] = 0;
  ts64(x, n-8, new u64((b / 0x20000000) | 0, b << 3));
  crypto_hashblocks(h, x, n);
  for (i = 0; i < 64; i++) out[i] = h[i];
  return 0;
}
function add(p, q) {
  var a = gf(), b = gf(), c = gf(), d = gf(), e = gf(), f = gf(), g = gf(), h = gf(), t = gf();
  Z(a, p[1], p[0]); Z(t, q[1], q[0]); M(a, a, t);
  A(b, p[0], p[1]); A(t, q[0], q[1]); M(b, b, t);
  M(c, p[3], q[3]); M(c, c, D2);
  M(d, p[2], q[2]); A(d, d, d);
  Z(e, b, a); Z(f, d, c); A(g, d, c); A(h, b, a);
  M(p[0], e, f); M(p[1], h, g); M(p[2], g, f); M(p[3], e, h);
}
function cswap(p, q, b) { for (var i = 0; i < 4; i++) sel25519(p[i], q[i], b); }
function pack(r, p) { var tx = gf(), ty = gf(), zi = gf(); inv25519(zi, p[2]); M(tx, p[0], zi); M(ty, p[1], zi); pack25519(r, ty); r[31] ^= par25519(tx) << 7; }
function scalarmult(p, q, s) {
  var b, i;
  set25519(p[0], gf0); set25519(p[1], gf1); set25519(p[2], gf1); set25519(p[3], gf0);
  for (i = 255; i >= 0; --i) { b = (s[(i/8)|0] >> (i&7)) & 1; cswap(p, q, b); add(q, p); add(p, p); cswap(p, q, b); }
}
function scalarbase(p, s) { var q = [gf(), gf(), gf(), gf()]; set25519(q[0], X); set25519(q[1], Y); set25519(q[2], gf1); M(q[3], X, Y); scalarmult(p, q, s); }
var L = new Float64Array([0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58, 0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10]);
function modL(r, x) {
  var carry, i, j, k;
  for (i = 63; i >= 32; --i) {
    carry = 0;
    for (j = i - 32, k = i - 12; j < k; ++j) { x[j] += carry - 16 * x[i] * L[j - (i - 32)]; carry = (x[j] + 128) >> 8; x[j] -= carry * 256; }
    x[j] += carry; x[i] = 0;
  }
  carry = 0;
  for (j = 0; j < 32; j++) { x[j] += carry - (x[31] >> 4) * L[j]; carry = x[j] >> 8; x[j] &= 255; }
  for (j = 0; j < 32; j++) x[j] -= carry * L[j];
  for (i = 0; i < 32; i++) { x[i+1] += x[i] >> 8; r[i] = x[i] & 255; }
}
function reduce(r) { var x = new Float64Array(64), i; for (i = 0; i < 64; i++) x[i] = r[i]; for (i = 0; i < 64; i++) r[i] = 0; modL(r, x); }
function unpackneg(r, p) {
  var t = gf(), chk = gf(), num = gf(), den = gf(), den2 = gf(), den4 = gf(), den6 = gf();
  set25519(r[2], gf1); unpack25519(r[1], p);
  S(num, r[1]); M(den, num, D); Z(num, num, r[2]); A(den, r[2], den);
  S(den2, den); S(den4, den2); M(den6, den4, den2); M(t, den6, num); M(t, t, den);
  pow2523(t, t); M(t, t, num); M(t, t, den); M(t, t, den); M(r[0], t, den);
  S(chk, r[0]); M(chk, chk, den);
  if (neq25519(chk, num)) M(r[0], r[0], I);
  S(chk, r[0]); M(chk, chk, den);
  if (neq25519(chk, num)) return -1;
  if (par25519(r[0]) === (p[31] >> 7)) Z(r[0], gf0, r[0]);
  M(r[3], r[0], r[1]);
  return 0;
}
// Briglia: the scalar S must be below the group order L (no malleability).
var LB = [0xed,0xd3,0xf5,0x5c,0x1a,0x63,0x12,0x58,0xd6,0x9c,0xf7,0xa2,0xde,0xf9,0xde,0x14,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0x10];
function scalarBelowL(s) { for (var i = 31; i >= 0; i--) { if (s[i] < LB[i]) return true; if (s[i] > LB[i]) return false; } return false; }
// Briglia: the 32-byte y of an encoded point must be < p (canonical).
function canonicalY(e) {
  var y = gf(), back = new Uint8Array(32), i;
  unpack25519(y, e); pack25519(back, y);
  for (i = 0; i < 31; i++) if (back[i] !== e[i]) return false;
  return back[31] === (e[31] & 0x7f);
}
// verify(sig 64 bytes, msg bytes, pk 32 bytes) -> true only for a valid signature.
function verify(sig, msg, pk) {
  if (!sig || !pk || sig.length !== 64 || pk.length !== 32) return false;
  if (!scalarBelowL(sig.subarray(32, 64))) return false;
  if (!canonicalY(pk)) return false;
  var q = [gf(), gf(), gf(), gf()], p = [gf(), gf(), gf(), gf()], t = new Uint8Array(32), h = new Uint8Array(64), i;
  if (unpackneg(q, pk)) return false;
  var n = 64 + msg.length, m = new Uint8Array(n);
  for (i = 0; i < 32; i++) m[i] = sig[i];
  for (i = 0; i < 32; i++) m[i + 32] = pk[i];
  for (i = 0; i < msg.length; i++) m[i + 64] = msg[i];
  crypto_hash(h, m, n);
  reduce(h);
  scalarmult(p, q, h);
  scalarbase(q, sig.subarray(32, 64));
  add(p, q);
  pack(t, p);
  return crypto_verify_32(sig, 0, t, 0) === 0;
}
function hex(s) { var o = new Uint8Array(s.length / 2); for (var i = 0; i < o.length; i++) o[i] = parseInt(s.substr(2 * i, 2), 16); return o; }
// RFC 8032 §7.1 TEST 1–3 must verify and a one-bit-tampered TEST 2 must fail.
function selfCheck() {
  var v = [
    ["d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "", "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"],
    ["3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72", "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"],
    ["fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82", "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a"]
  ];
  for (var i = 0; i < v.length; i++) if (!verify(hex(v[i][2]), hex(v[i][1]), hex(v[i][0]))) return false;
  var bad = hex(v[1][2]); bad[0] ^= 1;
  if (verify(bad, hex(v[1][1]), hex(v[1][0]))) return false;
  var badS = hex(v[1][2]); badS[63] ^= 0x10;
  return !verify(badS, hex(v[1][1]), hex(v[1][0]));
}
return { verify: verify, selfCheck: selfCheck, hex: hex, sha512: function (m) { var o = new Uint8Array(64); crypto_hash(o, m, m.length); return o; } };
})();
// END BRIGLIA ED25519 CORE
// The installer's stock-macOS verifier (JXA): `selfcheck`, or
// `verify <tmp> <pubhex> <keyfp16> <platform> <release_base>` (reads
// <tmp>/manifest.sig.json; prints version, url, sha256, size). The same
// checks, in the same order, as the python3 + openssl path below.
ObjC.import('Foundation');
ObjC.import('stdlib');
function brFail(code, msg) {
  $.NSFileHandle.fileHandleWithStandardError.writeData($(msg + '\n').dataUsingEncoding(4));
  $.exit(code);
}
function brB64Canonical(s, name) {
  if (typeof s !== 'string' || s.length % 4 !== 0 || !/^[A-Za-z0-9+\/]*={0,2}$/.test(s)) brFail(1, "ENVELOPE-FAIL: '" + name + "' not valid base64");
  var d = $.NSData.alloc.initWithBase64EncodedStringOptions($(s), 0);
  if (!d || d.isNil()) brFail(1, "ENVELOPE-FAIL: '" + name + "' not valid base64");
  if (ObjC.unwrap(d.base64EncodedStringWithOptions(0)) !== s) brFail(1, "ENVELOPE-FAIL: '" + name + "' not canonical base64");
  return brBytes(d);
}
function brBytes(d) {
  var n = Number(d.length), out = new Uint8Array(n);
  if (n === 0) return out;
  var b64 = ObjC.unwrap(d.base64EncodedStringWithOptions(0));
  var bin = atobLike(b64);
  for (var i = 0; i < n; i++) out[i] = bin.charCodeAt(i);
  return out;
}
function atobLike(s) {
  var A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/', o = [], i, b = 0, bits = 0;
  for (i = 0; i < s.length; i++) {
    var c = s.charAt(i); if (c === '=') break;
    b = (b << 6) | A.indexOf(c); bits += 6;
    if (bits >= 8) { bits -= 8; o.push(String.fromCharCode((b >> bits) & 0xff)); }
  }
  return o.join('');
}
function brUtf8Decode(bytes, what) {
  var s = $.NSString.alloc.initWithDataEncoding($.NSData.alloc.initWithBase64EncodedStringOptions($(brB64Encode(bytes)), 0), 4);
  if (!s || s.isNil()) brFail(1, what + ': not valid UTF-8');
  return ObjC.unwrap(s);
}
function brB64Encode(bytes) {
  var A = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/', o = '', i;
  for (i = 0; i + 2 < bytes.length; i += 3) { var n = (bytes[i] << 16) | (bytes[i+1] << 8) | bytes[i+2]; o += A[(n >> 18) & 63] + A[(n >> 12) & 63] + A[(n >> 6) & 63] + A[n & 63]; }
  var r = bytes.length - i;
  if (r === 1) { var n1 = bytes[i] << 16; o += A[(n1 >> 18) & 63] + A[(n1 >> 12) & 63] + '=='; }
  else if (r === 2) { var n2 = (bytes[i] << 16) | (bytes[i+1] << 8); o += A[(n2 >> 18) & 63] + A[(n2 >> 12) & 63] + A[(n2 >> 6) & 63] + '='; }
  return o;
}
function brUtf8Encode(s) { var b = unescape(encodeURIComponent(s)), o = new Uint8Array(b.length); for (var i = 0; i < b.length; i++) o[i] = b.charCodeAt(i); return o; }
function brIsObject(v) { return typeof v === 'object' && v !== null && !Array.isArray(v); }
function brTime(ts, name) {
  var m = typeof ts === 'string' && /^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})Z$/.exec(ts);
  if (!m) brFail(1, 'MANIFEST-FAIL: bad ' + name + ' time');
  var t = Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]), d = new Date(t);
  if (d.getUTCFullYear() !== +m[1] || d.getUTCMonth() !== +m[2] - 1 || d.getUTCDate() !== +m[3] || d.getUTCHours() !== +m[4] || d.getUTCMinutes() !== +m[5] || d.getUTCSeconds() !== +m[6]) brFail(1, 'MANIFEST-FAIL: bad ' + name + ' time');
  return t;
}
function run(argv) {
  if (argv[0] === 'selfcheck') return BrigliaEd25519.selfCheck() ? 'ED25519-SELFCHECK-OK' : 'ED25519-SELFCHECK-FAILED';
  if (argv[0] !== 'verify' || argv.length !== 6) brFail(64, 'usage');
  var tmp = argv[1], pubHex = argv[2], fp = argv[3], platform = argv[4], releaseBase = argv[5];
  if (!/^[0-9a-f]{64}$/.test(pubHex) || !/^[0-9a-f]{16}$/.test(fp)) brFail(64, 'usage');
  var raw = $.NSData.dataWithContentsOfFile($(tmp + '/manifest.sig.json'));
  if (!raw || raw.isNil()) brFail(1, 'ENVELOPE-FAIL: cannot read the envelope');
  var text = $.NSString.alloc.initWithDataEncoding(raw, 4);
  if (!text || text.isNil()) brFail(1, 'ENVELOPE-FAIL: not valid JSON');
  var env;
  try { env = JSON.parse(ObjC.unwrap(text)); } catch (e) { brFail(1, 'ENVELOPE-FAIL: not valid JSON'); }
  if (!brIsObject(env)) brFail(1, 'ENVELOPE-FAIL: not a JSON object');
  ['format', 'channel', 'keyId', 'payload', 'signature'].forEach(function (f) { if (typeof env[f] !== 'string') brFail(1, "ENVELOPE-FAIL: field '" + f + "' missing"); });
  if (env.format !== 'ada-release-envelope-v1') brFail(1, 'ENVELOPE-FAIL: unsupported format');
  if (env.channel !== 'briglia-cli') brFail(1, 'ENVELOPE-FAIL: wrong channel');
  if (!(env.keyId.indexOf('briglia-cli-release-v') === 0 && env.keyId.length >= ('-' + fp).length && env.keyId.slice(-17) === '-' + fp)) brFail(1, 'ENVELOPE-FAIL: keyId does not match the embedded key');
  var payload = brB64Canonical(env.payload, 'payload'), signature = brB64Canonical(env.signature, 'signature');
  if (payload.length > 65536) brFail(1, 'ENVELOPE-FAIL: payload too large');
  if (signature.length !== 64) brFail(1, 'ENVELOPE-FAIL: signature is not 64 bytes');
  var prefix = brUtf8Encode('ada-release-envelope-v1\u0000' + env.channel + '\u0000' + env.keyId + '\u0000');
  var input = new Uint8Array(prefix.length + payload.length);
  input.set(prefix, 0); input.set(payload, prefix.length);
  if (!BrigliaEd25519.verify(signature, input, BrigliaEd25519.hex(pubHex))) brFail(2, 'SIGNATURE-FAIL');
  var manifest;
  try { manifest = JSON.parse(brUtf8Decode(payload, 'MANIFEST-FAIL')); } catch (e) { brFail(1, 'MANIFEST-FAIL: not valid JSON'); }
  if (!brIsObject(manifest) || manifest.schema !== 1 || manifest.channel !== 'briglia-cli') brFail(1, 'MANIFEST-FAIL: wrong schema/channel');
  var version = manifest.version;
  if (typeof version !== 'string' || !/^[0-9]+\.[0-9]+\.[0-9]+$/.test(version)) brFail(1, 'MANIFEST-FAIL: bad version');
  var now = Date.now();
  if (brTime(manifest.expires, 'expires') <= now) brFail(1, 'MANIFEST-FAIL: metadata expired — stale or frozen channel');
  if (brTime(manifest.published, 'published') > now + 24 * 3600 * 1000) brFail(1, "MANIFEST-FAIL: published in the future — check this machine's clock");
  var platforms = manifest.platforms === undefined ? {} : manifest.platforms;
  if (!brIsObject(platforms)) brFail(1, 'MANIFEST-FAIL: bad platforms');
  var entry = Object.prototype.hasOwnProperty.call(platforms, platform) ? platforms[platform] : undefined;
  if (!brIsObject(entry)) brFail(1, 'MANIFEST-FAIL: no build for ' + platform);
  var pfx = releaseBase + '/download/v' + version + '/', url = entry.url;
  if (typeof url !== 'string' || url.indexOf(pfx) !== 0 || url.slice(pfx.length).indexOf('/') >= 0 || url.indexOf('..') >= 0) brFail(1, 'MANIFEST-FAIL: asset URL outside the pinned release location');
  var sha = entry.sha256;
  if (typeof sha !== 'string' || !/^[0-9a-f]{64}$/.test(sha)) brFail(1, 'MANIFEST-FAIL: bad sha256');
  var size = entry.size;
  if (!(typeof size === 'number' && Number.isInteger(size) && size > 0 && size <= 2147483648)) brFail(1, 'MANIFEST-FAIL: bad size');
  return [version, url, sha, String(size)].join('\n');
}
JSEOF
}

OPENSSL=""
JXA=""
KEY_FP=""
if [ "$OS" = "Darwin" ]; then
    if [ -n "$BRIGLIA_RELEASE_PUBKEY_HEX" ] && [ -x /usr/bin/osascript ] && [ -x /usr/bin/xxd ] && [ -x /usr/bin/shasum ]; then
        write_jxa_verifier "$TMP/verify.js"
        if [ "$(/usr/bin/osascript -l JavaScript "$TMP/verify.js" selfcheck 2>/dev/null || true)" = "ED25519-SELFCHECK-OK" ]; then
            KEY_FP="$(printf '%s' "$BRIGLIA_RELEASE_PUBKEY_HEX" | /usr/bin/xxd -r -p | /usr/bin/shasum -a 256 | cut -c1-16)" || KEY_FP=""
            if [[ "$KEY_FP" =~ ^[0-9a-f]{16}$ ]]; then JXA=1; fi
        fi
    fi
    if [ -z "$JXA" ] && [ -n "$BRIGLIA_RELEASE_PUBKEY_HEX" ] && darwin_real_python3; then
    for candidate in "${OPENSSL_BIN:-}" openssl \
        /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
        [ -n "$candidate" ] || continue
        command -v "$candidate" >/dev/null 2>&1 || continue
        if probe_openssl "$candidate"; then OPENSSL="$candidate"; break; fi
    done
    fi
else
if [ -n "$BRIGLIA_RELEASE_PUBKEY_HEX" ] && command -v python3 >/dev/null 2>&1; then
    for candidate in "${OPENSSL_BIN:-}" openssl \
        /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl; do
        [ -n "$candidate" ] || continue
        command -v "$candidate" >/dev/null 2>&1 || continue
        if probe_openssl "$candidate"; then OPENSSL="$candidate"; break; fi
    done
fi
fi

if [ -n "$JXA" ]; then
    echo "Fetching signed release metadata…"
    fetch "$TMP/manifest.sig.json" "$RELEASE_BASE/latest/download/manifest.sig.json"
    ENV_SIZE="$(wc -c < "$TMP/manifest.sig.json" | tr -d ' ')"
    [ "$ENV_SIZE" -le 131072 ] || { echo "✖ envelope is $ENV_SIZE bytes (limit 131072) — refusing."; exit 1; }
    # The same checks, in the same order, as the python3 + openssl branch.
    JXA_RC=0
    ASSET_INFO="$(/usr/bin/osascript -l JavaScript "$TMP/verify.js" verify "$TMP" "$BRIGLIA_RELEASE_PUBKEY_HEX" \
        "$KEY_FP" "$PLATFORM" "$RELEASE_BASE" 2>"$TMP/verify.err")" || JXA_RC=$?
    if [ "$JXA_RC" = "2" ]; then
        echo "✖ RELEASE SIGNATURE VERIFICATION FAILED — the release channel does not"
        echo "  match Briglia's pinned key. NOT installing. If this persists, check"
        echo "  https://github.com/permaevidence/briglia-cli/releases directly."
        exit 1
    fi
    if [ "$JXA_RC" != "0" ] || [ "$(printf '%s\n' "$ASSET_INFO" | wc -l | tr -d ' ')" != "4" ]; then
        echo "✖ The signed release metadata could not be checked — NOT installing."
        sed -n '1,3p' "$TMP/verify.err" 2>/dev/null | sed 's/^/  /'
        exit 1
    fi
    VERSION="$(printf '%s\n' "$ASSET_INFO" | sed -n 1p)"
    ASSET_URL="$(printf '%s\n' "$ASSET_INFO" | sed -n 2p)"
    EXPECTED="$(printf '%s\n' "$ASSET_INFO" | sed -n 3p)"
    ASSET_SIZE="$(printf '%s\n' "$ASSET_INFO" | sed -n 4p)"

    echo "✔ signed release metadata verified: Briglia CLI $VERSION"
    echo "Downloading Briglia CLI $VERSION ($PLATFORM)…"
    fetch "$TMP/$TARBALL" "$ASSET_URL"
    GOT_SIZE="$(wc -c < "$TMP/$TARBALL" | tr -d ' ')"
    [ "$GOT_SIZE" = "$ASSET_SIZE" ] || {
        echo "✖ downloaded $GOT_SIZE bytes, manifest authenticates $ASSET_SIZE — aborting."; exit 1; }
    ACTUAL="$(sha256_of "$TMP/$TARBALL")"
    [ "$EXPECTED" = "$ACTUAL" ] || {
        echo "✖ checksum mismatch against the SIGNED manifest — aborting."; exit 1; }
elif [ -n "$OPENSSL" ]; then
    echo "Fetching signed release metadata…"
    fetch "$TMP/manifest.sig.json" "$RELEASE_BASE/latest/download/manifest.sig.json"
    ENV_SIZE="$(wc -c < "$TMP/manifest.sig.json" | tr -d ' ')"
    [ "$ENV_SIZE" -le 131072 ] || { echo "✖ envelope is $ENV_SIZE bytes (limit 131072) — refusing."; exit 1; }

    # Strict parse + payload validation in stdlib python; Ed25519 verify in
    # openssl. Everything the download below uses comes from the
    # AUTHENTICATED payload: version-pinned URL, exact size, SHA-256.
    python3 - "$TMP" "$BRIGLIA_RELEASE_PUBKEY_HEX" "$PLATFORM" <<'PYEOF'
import base64, datetime, hashlib, json, sys
tmp, pub_hex, platform = sys.argv[1:4]
raw = open(f"{tmp}/manifest.sig.json", "rb").read()
try:
    env = json.loads(raw.decode("utf-8"))
except Exception:
    sys.exit("ENVELOPE-FAIL: not valid JSON")
if not isinstance(env, dict):
    sys.exit("ENVELOPE-FAIL: not a JSON object")
for field in ("format", "channel", "keyId", "payload", "signature"):
    if not isinstance(env.get(field), str):
        sys.exit(f"ENVELOPE-FAIL: field '{field}' missing")
if env["format"] != "ada-release-envelope-v1":
    sys.exit("ENVELOPE-FAIL: unsupported format")
if env["channel"] != "briglia-cli":
    sys.exit("ENVELOPE-FAIL: wrong channel")
fp = hashlib.sha256(bytes.fromhex(pub_hex)).hexdigest()[:16]
if not (env["keyId"].startswith("briglia-cli-release-v") and env["keyId"].endswith("-" + fp)):
    sys.exit("ENVELOPE-FAIL: keyId does not match the embedded key")
def strict_b64(value, name):
    try:
        decoded = base64.b64decode(value, validate=True)
    except Exception:
        sys.exit(f"ENVELOPE-FAIL: '{name}' not valid base64")
    if base64.b64encode(decoded).decode() != value:
        sys.exit(f"ENVELOPE-FAIL: '{name}' not canonical base64")
    return decoded
payload = strict_b64(env["payload"], "payload")
signature = strict_b64(env["signature"], "signature")
if len(payload) > 65536:
    sys.exit("ENVELOPE-FAIL: payload too large")
if len(signature) != 64:
    sys.exit("ENVELOPE-FAIL: signature is not 64 bytes")
open(f"{tmp}/payload", "wb").write(payload)
open(f"{tmp}/sig.bin", "wb").write(signature)
domain = (b"ada-release-envelope-v1\0" + env["channel"].encode() + b"\0"
          + env["keyId"].encode() + b"\0")
open(f"{tmp}/input", "wb").write(domain + payload)
open(f"{tmp}/relpub.der", "wb").write(
    bytes.fromhex("302a300506032b6570032100") + bytes.fromhex(pub_hex))
PYEOF

    "$OPENSSL" pkey -pubin -inform DER -in "$TMP/relpub.der" -out "$TMP/relpub.pem" 2>/dev/null
    if ! "$OPENSSL" pkeyutl -verify -rawin -pubin -inkey "$TMP/relpub.pem" \
        -in "$TMP/input" -sigfile "$TMP/sig.bin" >/dev/null 2>&1; then
        echo "✖ RELEASE SIGNATURE VERIFICATION FAILED — the release channel does not"
        echo "  match Briglia's pinned key. NOT installing. If this persists, check"
        echo "  https://github.com/permaevidence/briglia-cli/releases directly."
        exit 1
    fi

    # Written to a file first: heredocs INSIDE $(…) trip bash 3.2's naive
    # substitution scanner (apostrophes/parens in the body are miscounted).
    cat > "$TMP/manifest_check.py" <<'PYEOF'
import datetime, json, sys
tmp, platform, release_base = sys.argv[1:4]
manifest = json.loads(open(f"{tmp}/payload", "rb").read())
if manifest.get("schema") != 1 or manifest.get("channel") != "briglia-cli":
    sys.exit("MANIFEST-FAIL: wrong schema/channel")
version = manifest.get("version", "")
import re
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
    sys.exit("MANIFEST-FAIL: bad version")
def parse(ts):
    return datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(
        tzinfo=datetime.timezone.utc)
now = datetime.datetime.now(datetime.timezone.utc)
if parse(manifest["expires"]) <= now:
    sys.exit("MANIFEST-FAIL: metadata expired — stale or frozen channel")
if parse(manifest["published"]) > now + datetime.timedelta(hours=24):
    sys.exit("MANIFEST-FAIL: published in the future — check this machine's clock")
entry = manifest.get("platforms", {}).get(platform)
if not entry:
    sys.exit(f"MANIFEST-FAIL: no build for {platform}")
# Default: the canonical repo's version-pinned asset path. An overridden
# RELEASE_BASE (staging/testing) moves the prefix with it — safety still
# rests on the authenticated size + SHA-256 below, the prefix is
# defense-in-depth for the default install.
prefix = f"{release_base}/download/v{version}/"
url = entry.get("url", "")
if not url.startswith(prefix) or "/" in url[len(prefix):] or ".." in url:
    sys.exit("MANIFEST-FAIL: asset URL outside the pinned release location")
sha = entry.get("sha256", "")
if not re.fullmatch(r"[0-9a-f]{64}", sha):
    sys.exit("MANIFEST-FAIL: bad sha256")
size = entry.get("size", 0)
# 2 GiB ceiling (written as a literal: "<<" inside $() would be parsed
# as a shell heredoc operator by bash)
if not (isinstance(size, int) and 0 < size <= 2147483648):
    sys.exit("MANIFEST-FAIL: bad size")
print(version); print(url); print(sha); print(size)
PYEOF
    ASSET_INFO="$(python3 "$TMP/manifest_check.py" "$TMP" "$PLATFORM" "$RELEASE_BASE")"
    VERSION="$(printf '%s\n' "$ASSET_INFO" | sed -n 1p)"
    ASSET_URL="$(printf '%s\n' "$ASSET_INFO" | sed -n 2p)"
    EXPECTED="$(printf '%s\n' "$ASSET_INFO" | sed -n 3p)"
    ASSET_SIZE="$(printf '%s\n' "$ASSET_INFO" | sed -n 4p)"

    echo "✔ signed release metadata verified: Briglia CLI $VERSION"
    echo "Downloading Briglia CLI $VERSION ($PLATFORM)…"
    fetch "$TMP/$TARBALL" "$ASSET_URL"
    GOT_SIZE="$(wc -c < "$TMP/$TARBALL" | tr -d ' ')"
    [ "$GOT_SIZE" = "$ASSET_SIZE" ] || {
        echo "✖ downloaded $GOT_SIZE bytes, manifest authenticates $ASSET_SIZE — aborting."; exit 1; }
    ACTUAL="$(sha256_of "$TMP/$TARBALL")"
    [ "$EXPECTED" = "$ACTUAL" ] || {
        echo "✖ checksum mismatch against the SIGNED manifest — aborting."; exit 1; }
else
    if [ "${BRIGLIA_SIGNED_ONLY:-}" = "1" ]; then
        echo "✖ BRIGLIA_SIGNED_ONLY=1: this system cannot verify the release signature,"
        echo "  so nothing was downloaded or installed."
        if [ "$OS" = "Darwin" ]; then
            echo "  (This Mac's built-in verifier did not pass its own check.)"
        else
            echo "  Install python3 and an OpenSSL with Ed25519 (OpenSSL 3), then run the installer again."
        fi
        exit 1
    fi
    if [ "$OS" = "Linux" ]; then
        echo "⚠ This system lacks python3 or an Ed25519-capable openssl, so the release"
        echo "  signature CANNOT be verified here. Refusing to download or install Briglia."
        echo "  Install Python 3 and OpenSSL 3 with Ed25519 support, then run the installer again."
        exit 1
    fi
    # Only Darwin can reach the TLS bootstrap.
    if [ -n "$BRIGLIA_RELEASE_PUBKEY_HEX" ]; then
        echo "⚠ This Mac's built-in tools could not verify the release signature here; installing over HTTPS/TLS only."
    else
        echo "⚠ Pre-release installer build without an embedded release key —"
        echo "  installing over HTTPS/TLS only."
    fi
    echo "Downloading Briglia CLI ($PLATFORM)…"
    fetch "$TMP/$TARBALL"        "$RELEASE_BASE/latest/download/$TARBALL"
    fetch "$TMP/$TARBALL.sha256" "$RELEASE_BASE/latest/download/$TARBALL.sha256"
    echo "Verifying checksum…"
    EXPECTED="$(awk '{print $1}' "$TMP/$TARBALL.sha256")"
    ACTUAL="$(sha256_of "$TMP/$TARBALL")"
    if [ "$EXPECTED" != "$ACTUAL" ]; then
        echo "✖ Checksum mismatch — download corrupted or tampered with. Aborting."
        exit 1
    fi
fi

tar -xzf "$TMP/$TARBALL" -C "$TMP"
[ -f "$TMP/briglia" ] && [ -d "$TMP/$BUNDLE_NAME" ] || {
    echo "✖ Unexpected tarball layout — expected briglia + $BUNDLE_NAME."
    exit 1
}

# Default to a user-writable location: Briglia self-updates (remote /upgrade
# from Telegram), and a root-owned install would make every upgrade need a
# sudo password typed at a real keyboard. Root installs keep /usr/local/bin.
if [ -n "${BRIGLIA_INSTALL_DIR:-}" ]; then
    DEST_DIR="$BRIGLIA_INSTALL_DIR"
elif [ "$(id -u)" = "0" ]; then
    DEST_DIR="/usr/local/bin"
else
    DEST_DIR="$HOME/.local/bin"
fi

# A leftover root-owned install would shadow the new one in most PATHs.
if [ "$DEST_DIR" != "/usr/local/bin" ] && [ -e "/usr/local/bin/briglia" ]; then
    echo "⚠ An older Briglia install exists at /usr/local/bin/briglia and may shadow this one."
    echo "  Remove it with:  sudo rm -rf /usr/local/bin/briglia /usr/local/bin/$BUNDLE_NAME"
fi

mkdir -p "$DEST_DIR" 2>/dev/null || true
if [ -w "$DEST_DIR" ]; then
    SUDO=""
else
    echo "Installing to $DEST_DIR (may ask for your password)…"
    if command -v sudo >/dev/null 2>&1; then
        SUDO="sudo"
        sudo mkdir -p "$DEST_DIR"
    else
        echo "✖ $DEST_DIR is not writable and sudo is unavailable."
        echo "  Re-run with: BRIGLIA_INSTALL_DIR=\$HOME/.local/bin"
        exit 1
    fi
fi
# >>> placement
# The shared placement lock: .briglia-install.lock in the install folder,
# with flock(2) semantics, the lock Briglia's own upgrade and the Mac app
# take around their placement. Held only around the three steps below. The
# lock file is opened for writing (`lockf -w`), as Briglia opens it: some
# filesystems lock only a writable descriptor exclusively.
# A folder only root can write (sudo) is placed unlocked, as is a folder
# where the lock utility cannot lock (no util-linux flock, a filesystem
# without locks): no writer can lock there.
PLACE='install -m 755 "$1/briglia" "$2/briglia" && rm -rf "${2:?}/$3" && cp -R "$1/$3" "$2/$3"'
LOCK_WAIT="${BRIGLIA_INSTALL_LOCK_WAIT:-60}"
case "$LOCK_WAIT" in ''|*[!0-9]*) LOCK_WAIT=60 ;; esac
PLACE_RC=0
if [ -n "$SUDO" ]; then
    { $SUDO install -m 755 "$TMP/briglia" "$DEST_DIR/briglia" &&
      $SUDO rm -rf "${DEST_DIR:?}/$BUNDLE_NAME" &&
      $SUDO cp -R "$TMP/$BUNDLE_NAME" "$DEST_DIR/$BUNDLE_NAME"; } || PLACE_RC=$?
else
    # Does the lock utility lock in this folder? Free (0) or held (75):
    # yes. Anything else (no utility, an option it lacks, a filesystem
    # without locks): place unlocked.
    LOCK_PROBE=1
    if [ "$OS" = "Darwin" ]; then
        /usr/bin/lockf -k -s -w -t 0 "$DEST_DIR/.briglia-install.lock" /usr/bin/true 2>/dev/null && LOCK_PROBE=0 || LOCK_PROBE=$?
    elif command -v flock >/dev/null 2>&1; then
        flock -E 75 -w 0 "$DEST_DIR/.briglia-install.lock" true 2>/dev/null && LOCK_PROBE=0 || LOCK_PROBE=$?
    fi
    if [ "$LOCK_PROBE" != 0 ] && [ "$LOCK_PROBE" != 75 ]; then
        /bin/sh -c "$PLACE" sh "$TMP" "$DEST_DIR" "$BUNDLE_NAME" || PLACE_RC=$?
    elif [ "$OS" = "Darwin" ]; then
        /usr/bin/lockf -k -s -w -t "$LOCK_WAIT" "$DEST_DIR/.briglia-install.lock" \
            /bin/sh -c "$PLACE" sh "$TMP" "$DEST_DIR" "$BUNDLE_NAME" || PLACE_RC=$?
    else
        flock -E 75 -w "$LOCK_WAIT" "$DEST_DIR/.briglia-install.lock" \
            /bin/sh -c "$PLACE" sh "$TMP" "$DEST_DIR" "$BUNDLE_NAME" || PLACE_RC=$?
    fi
fi
case "$PLACE_RC" in
    0) ;;
    75) echo "✖ Another install is placing Briglia in $DEST_DIR right now — nothing was installed."
        echo "  Try again in a minute."
        exit 1 ;;
    *)  echo "✖ Installing into $DEST_DIR failed (exit $PLACE_RC)."
        exit 1 ;;
esac
# <<< placement

echo "Installed: $DEST_DIR/briglia"
"$DEST_DIR/briglia" --version
# Smoke-test the installed copy from a neutral cwd (catches a missing bundle).
(cd / && "$DEST_DIR/briglia" bundle-check)

# Explicit post-install identity migration (RENAME_PLAN §4.2). This is the
# ONLY step that moves an existing Ada CLI install's roots to Briglia —
# --version and bundle-check above never do. `briglia migrate` journals
# every step and restores the old install if it cannot complete; it is
# safe to rerun.
# The binary is the single source of truth for the state (exit 0 = nothing
# to do, 3 = migration pending, 4 = old AND new roots coexist — a conflict
# the user resolves by hand; this script never guesses from directories).
MIGRATED=0
MIGRATE_STATE=0
"$DEST_DIR/briglia" migrate --status >/dev/null 2>&1 || MIGRATE_STATE=$?
case "$MIGRATE_STATE" in
    0) ;;
    3)
        echo
        echo "An Ada CLI installation was found — migrating it to Briglia"
        echo "(configuration, memory, watchers, service; nothing is deleted)…"
        if "$DEST_DIR/briglia" migrate; then
            MIGRATED=1
        else
            echo "⚠ The migration did not complete. Your Ada CLI install is untouched;"
            echo "  run:  $DEST_DIR/briglia migrate   to retry (or --rollback)."
        fi
        ;;
    4)
        echo
        echo "⚠ CONFLICT: an Ada CLI installation AND Briglia directories both exist."
        echo "  Nothing was migrated, and Briglia will not run on the Ada data until you resolve it:"
        "$DEST_DIR/briglia" migrate --status || true
        echo "  Move the Briglia directories aside (or remove the old Ada ones), then run:"
        echo "      $DEST_DIR/briglia migrate"
        ;;
    *)
        echo "⚠ Could not determine the migration state (briglia migrate --status exited $MIGRATE_STATE);"
        echo "  run:  $DEST_DIR/briglia migrate --status"
        ;;
esac

ON_PATH=1
PATH_WIRED=""
case ":$PATH:" in
    *":$DEST_DIR:"*) ;;
    *)
        ON_PATH=0
        # For the default user dir, wire up PATH automatically so `briglia` just
        # works in the next terminal. Custom dirs stay the user's business.
        if [ "$DEST_DIR" = "$HOME/.local/bin" ]; then
            PATH_LINE='export PATH="$HOME/.local/bin:$PATH"'
            case "${SHELL:-}" in
                */zsh)  RC_FILES="$HOME/.zshrc" ;;
                # bash: interactive terminals read .bashrc, but LOGIN shells
                # (Ubuntu Touch's Terminal app, ssh) read .profile instead —
                # wire both so a new terminal works on every setup.
                *)      RC_FILES="$HOME/.bashrc $HOME/.profile" ;;
            esac
            WROTE=""
            for RC_FILE in $RC_FILES; do
                if [ -f "$RC_FILE" ] && grep -qF '.local/bin' "$RC_FILE"; then
                    WROTE="$WROTE $RC_FILE"
                elif printf '\n%s\n' "$PATH_LINE" >> "$RC_FILE" 2>/dev/null; then
                    WROTE="$WROTE $RC_FILE"
                fi
            done
            if [ -n "$WROTE" ]; then
                echo "PATH configured in:$WROTE — new terminals will find \`briglia\`."
                PATH_WIRED="$WROTE"
            else
                echo "⚠ $DEST_DIR is not in your PATH — add this line to your shell profile:"
                echo "    $PATH_LINE"
            fi
        else
            echo "⚠ $DEST_DIR is not in your PATH — add it to your shell profile."
        fi
        ;;
esac
echo
# >>> next-step (scripts/installer_next_step_test.py runs this block alone)
# Always end with a command that works VERBATIM in this very terminal:
# a piped installer cannot export PATH into the parent shell, so `briglia`
# alone would fail right now even when future terminals are fine.
# Desktops open the browser menu; phones use the Briglia app, headless
# machines the terminal wizard.
NEXT="setup"
if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ] || [ "$(uname -s)" = "Darwin" ]; then
    # Ubuntu Touch (a Lomiri session) sets up through the Briglia app.
    [ -z "${SSH_CONNECTION:-}" ] && [ ! -e /etc/system-image ] && [ ! -e /usr/bin/lomiri-session ] && NEXT="menu"
fi
[ "$MIGRATED" = "1" ] && NEXT=""
if [ "$MIGRATE_STATE" = "4" ]; then
    # A conflict was reported above: `briglia setup` would only refuse.
    echo "✔ Briglia CLI is installed, but it will not run until the conflict above is resolved."
    echo "  Move the Briglia directories aside (or remove the old Ada ones), then run:"
    echo
    echo "    $DEST_DIR/briglia migrate"
    echo
elif [ "$ON_PATH" = "1" ]; then
    echo "✔ Briglia CLI is installed. Next step:  briglia${NEXT:+ $NEXT}"
elif [ "$NEXT" = "menu" ] && [ -n "$PATH_WIRED" ]; then
    # Desktop, PATH just wired into the shell profile: the plain command
    # only works in a NEW window, which is what non-technical users need
    # to hear; the full path still works right here.
    if [ "$(uname -s)" = "Darwin" ]; then NEW_WINDOW_KEYS="⌘N"; else NEW_WINDOW_KEYS="Ctrl+Alt+T"; fi
    echo "✔ Briglia CLI is installed. Next step:"
    echo "  close this Terminal window, open a new one ($NEW_WINDOW_KEYS) and type:"
    echo
    echo "    briglia menu"
    echo
    echo "  (or run it right here with the full path:  $DEST_DIR/briglia menu)"
else
    echo "✔ Briglia CLI is installed. Next step (copy-paste exactly):"
    echo
    echo "    $DEST_DIR/briglia${NEXT:+ $NEXT}"
    echo
    echo "  (plain \`briglia\` works in new terminals from now on)"
fi
# <<< next-step
