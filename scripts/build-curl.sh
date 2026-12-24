#!/usr/bin/env bash
# build-curl.sh: cross-compile a curl release for 64-bit Windows with MXE, using Schannel, validate the executable,
# and package it (issue 11).
#
#   scripts/build-curl.sh [options] <version> [output-dir]
#
#   <version>      An upstream release, X.Y.Z (no leading v), for example 8.23.0.
#   [output-dir]   Where the zip goes. Defaults to ./out-curl. Earlier packages and work/ are replaced.
#
# Options:
#   --jobs <n>     Parallel compile jobs. Defaults to the number of CPUs.
#   -h, --help     Show this help.
#
# Environment:
#   MXE_DIR           The MXE tree (default /opt/mxe, as in the mxe-libarchive image).
#   SOURCE_DATE_EPOCH If set, the build date recorded in the manifest.
#
# Produces, for version X.Y.Z:
#   curl-X.Y.Z-windows-x64-schannel-static.zip   curl.exe, licences, manifest.json and MANIFEST.txt
#   curl-X.Y.Z-windows-x64-schannel-manifest.json the manifest, for release notes
#   SHA256SUMS                                    hashes of the files above
#   work/*.log                                    the configure, build and install logs
#
# The release tarball is checked against keys/curl-release-keys.asc with gpgv. The configuration is
# scripts/build-curl.yaml. The script fails if CMake doesn't enable a protocol or feature the YAML expects, if the
# TLS backend isn't Schannel, or if curl.exe imports a DLL that isn't part of Windows.
set -euo pipefail

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; }
die() { echo "error: $*" >&2; exit 1; }
log() { echo "==> $*" >&2; }

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
mxe_dir=${MXE_DIR:-/opt/mxe}
jobs=$(nproc)

positional=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --jobs) jobs=${2:?--jobs needs a value}; shift 2 ;;
        -h | --help) usage; exit 0 ;;
        --) shift; positional+=("$@"); break ;;
        -*) die "unknown option $1 (see --help)" ;;
        *) positional+=("$1"); shift ;;
    esac
done
[[ ${#positional[@]} -ge 1 && ${#positional[@]} -le 2 ]] || { usage >&2; exit 2; }

version=${positional[0]}
out_dir=${positional[1]:-out-curl}
[[ ${version} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must be X.Y.Z, got '${version}'"
[[ ${jobs} =~ ^[1-9][0-9]*$ ]] || die "--jobs must be a positive integer"

target=x86_64-w64-mingw32.static
for tool in "${target}-cmake" "${target}-objdump" "${target}-gcc"; do
    [[ -x ${mxe_dir}/usr/bin/${tool} ]] || die "${mxe_dir}/usr/bin/${tool} not found; set MXE_DIR to an MXE tree with the static target"
done
for tool in curl gpg gpgv jq yq zip file sha256sum xz tar; do
    command -v "${tool}" >/dev/null || die "${tool} is required"
done
mxe_info=${mxe_dir}/mxe-info.json
[[ -f ${mxe_info} ]] || die "${mxe_info} not found (the mxe-libarchive image writes it)"

name=curl-${version}
pkg_name=${name}-windows-x64-schannel-static
mkdir -p "${out_dir}"
out_dir=$(cd "${out_dir}" && pwd)
work=${out_dir}/work
# Remove only what an earlier run of this script left, never anything else in the directory.
rm -rf "${work}"
rm -f "${out_dir}"/curl-*-windows-x64-schannel-*.zip "${out_dir}"/curl-*-windows-x64-schannel-manifest.json "${out_dir}/SHA256SUMS"
mkdir -p "${work}"

# --- Configuration -------------------------------------------------------------------------------------------------

config_yaml=${repo_root}/scripts/build-curl.yaml
[[ -f ${config_yaml} ]] || die "${config_yaml} not found"
read_config() {
    local -n _into=$1
    local items
    items=$(yq -e "$2" "${config_yaml}") && [[ -n ${items} ]] || die "${config_yaml}: nothing at $2"
    mapfile -t _into <<<"${items}"
}
packages=() expected_protocols=() expected_features=() expected_tls=() cmake_args=()
read_config packages '.mxe_packages[]'
read_config expected_protocols '.expected.protocols[]'
read_config expected_features '.expected.features[]'
read_config expected_tls '.expected.tls'
read_config cmake_args '.cmake | to_entries | .[] | "-D" + .key + "=" + (.value | tostring)'
for pkg in "${packages[@]}"; do
    jq -e --arg p "${pkg}" '.packages[$p]' "${mxe_info}" >/dev/null || die "MXE package ${pkg} is not in ${mxe_info}; add it to MXE_PACKAGES in mxe/Dockerfile"
    [[ -d ${mxe_dir}/licenses/${pkg} ]] || die "no licences for ${pkg} in ${mxe_dir}/licenses"
done

# --- Source --------------------------------------------------------------------------------------------------------

source_url=https://curl.se/download/${name}.tar.xz
tarball=${work}/${name}.tar.xz

download() {
    local url=$1 dest=$2
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
        --retry 5 --retry-delay 5 --retry-all-errors --connect-timeout 30 --max-time 600 \
        --output "${dest}" "${url}" || die "download failed: ${url}"
}

log "Downloading ${source_url}"
download "${source_url}" "${tarball}"
actual_sha256=$(sha256sum "${tarball}" | cut -d' ' -f1)
log "SHA-256 ${actual_sha256}"

log "Verifying the OpenPGP signature ${source_url}.asc"
download "${source_url}.asc" "${tarball}.asc"
keyring=${work}/curl-release-keys.gpg
gpg --batch --quiet --dearmor <"${repo_root}/keys/curl-release-keys.asc" >"${keyring}"
status=$(gpgv --keyring "${keyring}" --status-fd 1 "${tarball}.asc" "${tarball}" 2>"${work}/gpgv.log") \
    || { cat "${work}/gpgv.log" >&2; die "signature check failed for ${tarball}"; }
signature_fpr=$(awk '$2 == "VALIDSIG" {print $3; exit}' <<<"${status}")
[[ -n ${signature_fpr} ]] || { cat "${work}/gpgv.log" >&2; die "gpgv reported no valid signature"; }
log "Good signature from ${signature_fpr}"

log "Checking and extracting the tarball"
tar -tf "${tarball}" >"${work}/tar-list.txt" || die "${tarball} is not a readable tar archive"
top_dirs=$(cut -d/ -f1 "${work}/tar-list.txt" | sort -u)
[[ ${top_dirs} == "${name}" ]] || die "expected the tarball to contain only ${name}/, found: ${top_dirs//$'\n'/ }"
tar -xf "${tarball}" -C "${work}"
src=${work}/${name}
header_version=$(sed -n 's/^#define[[:space:]]\{1,\}LIBCURL_VERSION[[:space:]]\{1,\}"\(.*\)"$/\1/p' "${src}/include/curl/curlver.h")
[[ ${header_version} == "${version}" ]] || die "curlver.h says version '${header_version}', not ${version}"

# --- Build ---------------------------------------------------------------------------------------------------------

build=${work}/build
stage=${work}/stage
args=("${cmake_args[@]}" "-DCMAKE_INSTALL_PREFIX=${stage}")
configure_cmd="${target}-cmake ${args[*]}"
log "Configuring"
"${mxe_dir}/usr/bin/${target}-cmake" -S "${src}" -B "${build}" "${args[@]}" >"${work}/configure.log" 2>&1 \
    || { tail -n 60 "${work}/configure.log" >&2; die "CMake configure failed"; }

# curl's CMake prints what it enabled; check it against build-curl.yaml before spending time on the build.
enabled_line() { sed -n "s/^-- $1: //p" "${work}/configure.log" | tail -n 1 | tr -d '\r'; }
enabled_protocols=$(enabled_line Protocols)
enabled_features=$(enabled_line Features)
enabled_ssl=$(enabled_line 'Enabled SSL backends')
[[ -n ${enabled_protocols} && -n ${enabled_features} ]] || die "configure.log has no 'Protocols:' and 'Features:' summary lines"
missing=()
for p in "${expected_protocols[@]}"; do grep -qiw -- "${p}" <<<"${enabled_protocols}" || missing+=("protocol:${p}"); done
for f in "${expected_features[@]}"; do grep -qw -- "${f}" <<<"${enabled_features}" || missing+=("feature:${f}"); done
grep -qiw -- "${expected_tls[0]}" <<<"${enabled_ssl} ${enabled_features}" || missing+=("tls:${expected_tls[0]}")
[[ ${#missing[@]} -eq 0 ]] || { grep -E '^-- (Enabled|Found|Could)' "${work}/configure.log" >&2 || true; die "not enabled by CMake: ${missing[*]}"; }
log "Protocols: ${enabled_protocols}"
log "Features:  ${enabled_features}"
# MXE's cmake wrapper passes the CMAKE_POLICY_DEFAULT_* settings itself, and its toolchain file reads MXE_USE_CCACHE.
unused=$(sed -n '/Manually-specified variables were not used/,/^-- /p' "${work}/configure.log" | sed -n 's/^    //p' \
    | grep -vE '^(CMAKE_POLICY_DEFAULT_CMP[0-9]+|MXE_USE_CCACHE)$' | tr '\n' ' ' || true)
[[ -z ${unused} ]] || die "build-curl.yaml sets CMake variables this curl doesn't use: ${unused}"

log "Building with ${jobs} jobs"
cmake --build "${build}" --parallel "${jobs}" >"${work}/build.log" 2>&1 \
    || { tail -n 60 "${work}/build.log" >&2; die "build failed"; }
cmake --install "${build}" >"${work}/install.log" 2>&1 \
    || { tail -n 30 "${work}/install.log" >&2; die "install failed"; }

# --- Validate ------------------------------------------------------------------------------------------------------

exe=${stage}/bin/curl.exe
[[ -f ${exe} ]] || die "curl.exe was not built"
desc=$(file -b "${exe}")
[[ ${desc} == "PE32+ executable"*"x86-64"* ]] || die "curl.exe is not a 64-bit PE file: ${desc}"

# DLLs every Windows, Nano Server included, provides. Anything else is a failure. normaliz (WinIDN), wldap32
# (WinLDAP), iphlpapi and secur32 are part of Nano Server.
system_dll_re='^(kernel32|kernelbase|ntdll|advapi32|bcrypt|crypt32|user32|ws2_32|msvcrt|ucrtbase|shell32|ole32|oleaut32|secur32|sspicli|normaliz|wldap32|iphlpapi|api-ms-win-[a-z0-9-]+)\.dll$'
mapfile -t imports < <("${mxe_dir}/usr/bin/${target}-objdump" -p "${exe}" | sed -n 's/^[[:space:]]*DLL Name: //p' | tr -d '\r')
for dll in "${imports[@]}"; do
    [[ ${dll,,} =~ ${system_dll_re} ]] || die "curl.exe imports ${dll}, which is not a Windows system DLL"
done
log "curl.exe imports: ${imports[*]}"
"${mxe_dir}/usr/bin/${target}-objdump" -p "${exe}" >"${work}/objdump.txt"

# --- Manifest ------------------------------------------------------------------------------------------------------

build_date=$(date -u ${SOURCE_DATE_EPOCH:+-d "@${SOURCE_DATE_EPOCH}"} +%Y-%m-%dT%H:%M:%SZ)
gcc_version=$("${mxe_dir}/usr/bin/${target}-gcc" -dumpversion)
cmake_version=$(cmake --version | head -n 1 | awk '{print $3}')
exe_sha256=$(sha256sum "${exe}" | cut -d' ' -f1)
deps=$(jq --args '.packages as $p | reduce $ARGS.positional[] as $k ({}; . + {($k): $p[$k]})' "${packages[@]}" <"${mxe_info}")

pkg=${work}/${pkg_name}
mkdir -p "${pkg}/licenses/curl"
cp "${exe}" "${pkg}/curl.exe"
cp "${src}/COPYING" "${pkg}/licenses/curl/COPYING"
for p in "${packages[@]}" gcc mingw-w64; do
    [[ -d ${mxe_dir}/licenses/${p} ]] || die "no licences for ${p} in ${mxe_dir}/licenses"
    cp -r "${mxe_dir}/licenses/${p}" "${pkg}/licenses/${p}"
done
cat >"${pkg}/licenses/README.txt" <<EOF
curl ${version} is under the curl licence (licenses/curl/COPYING), an MIT/X derivative.

curl.exe also contains code from the libraries in this folder, each under its own licence: zlib, brotli (MIT),
zstd (used under its BSD licence), nghttp2 (MIT), libssh2 (BSD-3-Clause), the GCC runtime library (GPL-3.0 with
the GCC Runtime Library Exception) and the mingw-w64 runtime and winpthreads. None of them is copyleft for these
binaries, so no source code has to accompany them. TLS is Windows' own Schannel, which isn't shipped.

curl.exe was built from curl's signed release tarball by scripts/build-curl.sh in
https://github.com/zippy1981/windows-nano-baseimages, with the MXE toolchain in mxe/.
EOF

jq -n \
    --arg version "${version}" \
    --arg source_url "${source_url}" \
    --arg source_sha256 "${actual_sha256}" \
    --arg signature_fpr "${signature_fpr}" \
    --arg target "${target}" \
    --arg build_date "${build_date}" \
    --arg gcc "${gcc_version}" \
    --arg cmake "${cmake_version}" \
    --arg configure "${configure_cmd}" \
    --arg protocols "${enabled_protocols}" \
    --arg features "${enabled_features}" \
    --arg ssl "${enabled_ssl}" \
    --arg imports "${imports[*]}" \
    --arg exe_sha256 "${exe_sha256}" \
    --argjson deps "${deps}" \
    --argjson mxe "$(cat "${mxe_info}")" \
    '{
      curl_version: $version,
      source: {url: $source_url, sha256: $source_sha256, signed_by: $signature_fpr},
      target: $target,
      linkage: "static",
      tls: "Schannel",
      ssl_backends: ($ssl | split(" ") | map(select(length > 0))),
      protocols: ($protocols | ascii_downcase | split(" ") | map(select(length > 0))),
      features: ($features | split(" ") | map(select(length > 0))),
      imports: ($imports | split(" ")),
      curl_exe_sha256: $exe_sha256,
      dependencies: $deps,
      toolchain: {mxe_commit: $mxe.mxe_commit, mxe_commit_date: $mxe.mxe_commit_date, gcc: $gcc, cmake: $cmake},
      build_date: $build_date,
      cmake_configure: $configure
    }' >"${pkg}/manifest.json"
jq -r '
    "curl \(.curl_version) for Windows x64 (Schannel, static)",
    "",
    "Source:      \(.source.url)",
    "SHA-256:     \(.source.sha256)",
    "Signed by:   \(.source.signed_by)",
    "Target:      \(.target)",
    "curl.exe:    SHA-256 \(.curl_exe_sha256)",
    "Built date:  \(.build_date)",
    "MXE commit:  \(.toolchain.mxe_commit) (\(.toolchain.mxe_commit_date))",
    "GCC:         \(.toolchain.gcc)",
    "",
    "Protocols:   \(.protocols | join(" "))",
    "Features:    \(.features | join(" "))",
    "Imports:     \(.imports | join(" "))",
    "",
    "Dependencies:",
    (.dependencies | to_entries | sort_by(.key)[] | "  \(.key) \(.value)"),
    "",
    "CMake: \(.cmake_configure)"' "${pkg}/manifest.json" >"${pkg}/MANIFEST.txt"

# --- Package -------------------------------------------------------------------------------------------------------

(cd "${work}" && find "${pkg_name}" -exec touch -h -d "${build_date}" {} + && zip -q -X -r -9 "${out_dir}/${pkg_name}.zip" "${pkg_name}")
cp "${pkg}/manifest.json" "${out_dir}/${name}-windows-x64-schannel-manifest.json"
listing=$(unzip -Z1 "${out_dir}/${pkg_name}.zip")
for f in curl.exe manifest.json MANIFEST.txt licenses/curl/COPYING; do
    grep -qx "${pkg_name}/${f}" <<<"${listing}" || die "${pkg_name}.zip has no ${f}"
done
(cd "${out_dir}" && sha256sum ./*.zip ./*-manifest.json | sed 's# \./# #' >SHA256SUMS)
log "Done. Packages in ${out_dir}:"
(cd "${out_dir}" && ls -l ./*.zip ./*.json SHA256SUMS) >&2
cat "${pkg}/MANIFEST.txt"
