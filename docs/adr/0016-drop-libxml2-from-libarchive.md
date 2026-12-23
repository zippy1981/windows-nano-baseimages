# 0016. Drop libxml2 from libarchive

- Status: Accepted
- Date: 2026-12-23
- Deciders: zippy1981
- Related: [ADR 0004](0004-libarchive-feature-set.md), [ADR 0014](0014-scan-source-binaries-and-images.md), `scripts/build-libarchive.yaml`, [docs/libarchive-build.md](../libarchive-build.md)

## Context

[ADR 0004](0004-libarchive-feature-set.md) turned on libxml2 for XAR reading, and left Expat and XmlLite off, so libxml2 was the only XML reader in the build.

The static tools, which the images ship, carry libxml2 2.15.4. The vulnerability scan reports CVE-2026-137082 against it: a NULL pointer dereference in `xmlParseStartTag2()`, Medium, with no fixed release. libxml2 2.15.4 is the newest upstream release, and MXE's master packages that release too, so no pin fixes it. The scan fails only on High or Critical findings with a fix, so the finding is reported but doesn't block a release ([ADR 0014](0014-scan-source-binaries-and-images.md)).

## Decision

Turn libxml2 off, and turn off the other XML readers so that nothing else takes its place:

- `ENABLE_LIBXML2` is `OFF`.
- `ENABLE_WIN32_XMLLITE` is `OFF`. Without this, CMake would use Windows' XmlLite if it found it, and XAR reading would depend on a system component whose presence on Nano Server is unverified.
- `ENABLE_EXPAT` and `ENABLE_BSDXML` stay `OFF`, as ADR 0004 had them.

`HAVE_LIBXML2` and `HAVE_LIBXML_XMLREADER_H` leave the required `config.h` defines.

XAR reading and writing are not built. libarchive needs one XML reader for them.

MXE still builds libxml2 because `MXE_PACKAGES` lists it. libarchive doesn't link it, so it isn't in the binaries, and the SBOM drops it, since the SBOM script keeps a library only when its marker string is in the binaries.

## Consequences

- **XAR archives can't be read or written by `bsdtar`.** Nothing in the images or the smoke tests needs XAR.
- **The next build drops the libxml2 finding.** The published `static-3.8.12` release still contains libxml2 until the release is rebuilt. Rebuilding replaces that release's assets, which changes the `LIBARCHIVE_SHA256` pin in `images/nanoserver-base/Dockerfile`, so the image pin changes in the same change.
- **ADR 0004's libxml2 and Expat decisions are superseded.** Its other decisions stand.

## Alternatives considered

- **Expat instead of libxml2.** Expat is in MXE, and libarchive can use it for XAR, so XAR would stay. It would also leave the libxml2 CVE out of the build. Whether Expat has open advisories wasn't checked. This is the first option to try if XAR matters later.
- **Keep libxml2 and accept the Medium finding.** The scan keeps reporting it, and it's unfixed upstream.
- **Wait for an upstream libxml2 fix, then bump the MXE pin.** There's no fix to bump to yet.
