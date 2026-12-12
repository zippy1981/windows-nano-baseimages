<#
.SYNOPSIS
Lists the nanoserver-base tags a publishing run pushed, from the files Publish-Image.ps1 wrote in each leg.
.DESCRIPTION
Each publishing leg of nanoserver-base.yml runs Publish-Image.ps1 -PushedTagsPath, which writes one pushed tag per
line, and uploads the file as an artifact. The notify-dependents job downloads every leg's file into one folder and
runs this, so the repository dispatch can name exactly the tags that moved (client_payload[tags]). Dependent
repositories rebuild only the images whose base tag is listed.

Reads every *.txt file under -Path, drops blank lines and anything that isn't a tag, removes duplicates, and returns
the tags sorted, joined with commas. A folder with no files (every leg skipped or failed before pushing) gives an
empty string.
.PARAMETER Path
The folder holding the legs' files.
.EXAMPLE
./scripts/Get-PushedTag.ps1 -Path pushed-tags
#>
[CmdletBinding()]
[OutputType([string])]
param(
    [Parameter(Mandatory)][string]$Path
)
$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return '' }
$tags = Get-ChildItem -LiteralPath $Path -Filter '*.txt' -File -Recurse |
    ForEach-Object { Get-Content -LiteralPath $_.FullName } |
    ForEach-Object { $_.Trim() } |
    # A Docker tag: letters, digits, '_', '.' and '-', not starting with '.' or '-', at most 128 characters
    Where-Object { $_ -cmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' } |
    Sort-Object -Unique -CaseSensitive
@($tags) -join ','
