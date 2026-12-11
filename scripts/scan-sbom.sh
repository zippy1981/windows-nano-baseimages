#!/usr/bin/env bash
# scan-sbom.sh: scan an SBOM for known vulnerabilities with Grype, report them, and write SARIF for code scanning.
#
#   scripts/scan-sbom.sh [options] <sbom> <sarif-out>
#
#   <sbom>       A CycloneDX or SPDX JSON SBOM (from Syft, or scripts/New-LibarchiveSbom.ps1).
#   <sarif-out>  Where to write the SARIF. Grype's JSON report is written next to it, as .grype.json.
#
# Options:
#   --anchor <file>:<line>  Point every result at this repo file and line: the pin that chose what was scanned
#                           (a Dockerfile ENV line, or MXE_COMMIT in mxe/Dockerfile). The scanned files aren't in the
#                           repo, so without an anchor code scanning has nowhere to show the alert.
#   --category <id>         The code scanning category (SARIF automationDetails.id), one per thing scanned, so
#                           uploads of different SBOMs don't replace each other's alerts.
#   --title <text>          The heading of the Markdown summary. Defaults to the SBOM's file name.
#   --fail-on <severity>    Exit 1 if any vulnerability that has a fixed version is this severe or worse:
#                           negligible, low, medium, high or critical. Without it, the script only reports.
#   --config <file>         A Grype config, such as the repo's .grype.yaml, whose ignore rules suppress findings
#                           shown not to apply (docs/adr/0014). Suppressed findings are still listed in the summary.
#   -h, --help              Show this help.
#
# Environment:
#   GRYPE_IMAGE       The Grype image (default: the pinned one below).
#   GRYPE_DB_CACHE    A host folder for Grype's vulnerability database, shared between runs
#                     (default: ${RUNNER_TEMP:-/tmp}/grype-db).
#   GITHUB_STEP_SUMMARY  If set, the Markdown summary is appended to it as well as printed.
#
# Needs docker and jq. Exits 0 when nothing reaches --fail-on, 1 when something does, 2 on a usage or scan error.
set -euo pipefail

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "$0"; }
die() { echo "error: $*" >&2; exit 2; }

grype_image=${GRYPE_IMAGE:-anchore/grype:v0.122.1@sha256:661583704a253c0448ed63998b5ea2cd9d5a76ee71eedc4aed439b8ce3e93a1c}
db_cache=${GRYPE_DB_CACHE:-${RUNNER_TEMP:-/tmp}/grype-db}
anchor='' category='' title='' fail_on='' config=''

positional=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --anchor) anchor=${2:?--anchor needs a value}; shift 2 ;;
        --category) category=${2:?--category needs a value}; shift 2 ;;
        --title) title=${2:?--title needs a value}; shift 2 ;;
        --fail-on) fail_on=${2:?--fail-on needs a value}; shift 2 ;;
        --config) config=${2:?--config needs a value}; shift 2 ;;
        -h | --help) usage; exit 0 ;;
        -*) die "unknown option $1 (see --help)" ;;
        *) positional+=("$1"); shift ;;
    esac
done
[[ ${#positional[@]} -eq 2 ]] || { usage >&2; exit 2; }
sbom=${positional[0]}
sarif=${positional[1]}
[[ -f ${sbom} ]] || die "${sbom} not found"
[[ -z ${config} || -f ${config} ]] || die "${config} not found"
for tool in docker jq; do command -v "${tool}" >/dev/null || die "${tool} is required"; done

severities=(negligible low medium high critical)
threshold=-1
if [[ -n ${fail_on} ]]; then
    for i in "${!severities[@]}"; do [[ ${severities[i]} == "${fail_on,,}" ]] && threshold=${i}; done
    [[ ${threshold} -ge 0 ]] || die "--fail-on must be one of ${severities[*]}"
fi
anchor_file='' anchor_line=1
if [[ -n ${anchor} ]]; then
    [[ ${anchor} =~ ^(.+):([0-9]+)$ ]] || die "--anchor must be <file>:<line>, got '${anchor}'"
    anchor_file=${BASH_REMATCH[1]} anchor_line=${BASH_REMATCH[2]}
fi
title=${title:-$(basename "${sbom}")}

sbom_dir=$(cd "$(dirname "${sbom}")" && pwd)
sbom_name=$(basename "${sbom}")
out_dir=$(mkdir -p "$(dirname "${sarif}")" && cd "$(dirname "${sarif}")" && pwd)
report=${out_dir}/$(basename "${sarif}" .sarif).grype.json
mkdir -p "${db_cache}"
tmp=$(mktemp -d)
trap 'rm -rf "${tmp}"' EXIT
config_args=()
if [[ -n ${config} ]]; then
    cp "${config}" "${tmp}/grype-config.yaml"
    config_args=(--config /tmp/grype-config.yaml)
fi

# Grype runs as the calling user, so the reports it writes stay ours. The image's own /tmp isn't writable by that
# user, and Grype unpacks its database there, so a host folder stands in for it. No --quiet: that hides errors too.
docker run --rm --user "$(id -u):$(id -g)" \
    --volume "${sbom_dir}:/sbom:ro" --volume "${out_dir}:/out" --volume "${db_cache}:/db" --volume "${tmp}:/tmp" \
    --env HOME=/tmp --env GRYPE_DB_CACHE_DIR=/db --env GRYPE_CHECK_FOR_APP_UPDATE=false \
    "${grype_image}" "sbom:/sbom/${sbom_name}" "${config_args[@]}" \
    --output "json=/out/$(basename "${report}")" --output "sarif=/out/$(basename "${sarif}").raw" \
    || die "grype failed on ${sbom}"

# SARIF for code scanning: one category per scanned thing, and every result anchored to the pin in this repo. Grype's
# line-hash fingerprints are of its own locations, so they're dropped and code scanning computes them for the anchor.
# Each result's rule is the vulnerability and package (CVE-2026-1234-zlib), so alerts on one line stay distinct.
jq --arg file "${anchor_file}" --argjson line "${anchor_line}" --arg category "${category}" '
    .runs |= map(
        (if $category != "" then .automationDetails = {id: ($category + "/")} else . end)
        | if $file != "" then
            .results |= map(
                .locations = [{physicalLocation: {artifactLocation: {uri: $file}, region: {startLine: $line}}}]
                | del(.partialFingerprints))
          else . end)
' "${sarif}.raw" >"${sarif}"
rm -f "${sarif}.raw"

# Each finding, worst first, with whether a fixed version exists.
summary=$(jq -r --arg title "${title}" '
    def rank: {"critical": 0, "high": 1, "medium": 2, "low": 3, "negligible": 4}[ascii_downcase] // 5;
    [.matches[] | {
        pkg: .artifact.name, version: .artifact.version, id: .vulnerability.id,
        severity: .vulnerability.severity,
        fixed: (if .vulnerability.fix.state == "fixed" then (.vulnerability.fix.versions | join(", ")) else "" end)
    }] | unique | sort_by((.severity | rank), .pkg, .id) as $m
    | "### \($title)\n",
      (if ($m | length) == 0 then "No known vulnerabilities.\n"
       else "| Package | Version | Vulnerability | Severity | Fixed in |\n| --- | --- | --- | --- | --- |",
            ($m[] | "| \(.pkg) | \(.version) | \(.id) | \(.severity) | \(if .fixed == "" then "no fix yet" else .fixed end) |"),
            ""
       end)
' "${report}")
# Findings an ignore rule suppressed, with the rule's reason, so a suppression is never silent
ignored=$(jq -r '
    [.ignoredMatches[]? | "| \(.artifact.name) | \(.artifact.version) | \(.vulnerability.id) | \(.vulnerability.severity) | \([.appliedIgnoreRules[]?.reason // empty] | unique | join("; ")) |"]
    | unique | if length == 0 then empty
      else "Suppressed by the Grype config:\n\n| Package | Version | Vulnerability | Severity | Why |\n| --- | --- | --- | --- | --- |", .[], "" end
' "${report}")
[[ -n ${ignored} ]] && summary+=$'\n'"${ignored}"
echo "${summary}"
[[ -n ${GITHUB_STEP_SUMMARY:-} ]] && echo "${summary}" >>"${GITHUB_STEP_SUMMARY}"

[[ ${threshold} -ge 0 ]] || exit 0
blocking=$(jq -r --argjson t "${threshold}" '
    def level: {"negligible": 0, "low": 1, "medium": 2, "high": 3, "critical": 4}[ascii_downcase] // -1;
    [.matches[] | select(.vulnerability.fix.state == "fixed" and (.vulnerability.severity | level) >= $t)
     | "\(.artifact.name) \(.artifact.version): \(.vulnerability.id) (\(.vulnerability.severity), fixed in \(.vulnerability.fix.versions | join(", ")))"]
    | unique[]' "${report}")
if [[ -n ${blocking} ]]; then
    while IFS= read -r line; do
        echo "::error title=Vulnerability with a fix (${title})${anchor_file:+,file=${anchor_file},line=${anchor_line}}::${line}"
    done <<<"${blocking}"
    exit 1
fi
echo "Nothing with a fix at ${fail_on} or worse."
