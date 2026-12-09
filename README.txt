GeoServer 3.0.2 offline build package
===================================

This supplies the Maven repository needed by the 3.0.2 upgrade, Maven 3.9.12,
minimal Maven settings, build scripts, and the freshly built base/final WARs.
It is for upgrade/geoserver-3.0.2 at source commit:
  13aadc18ff71cb889c170162db649e4a50942300
The source upgrade must already be applied in your protected checkout. Its
branch name may differ (for example geoserver-oauth or release_3.5).

Download the transfer branch into a separate folder:
  git clone --depth 1 --single-branch --branch geoserver-3.0.2-offline https://github.com/Borkodo/private-clipboard.git gs-offline-download

From that download folder in PowerShell:
  .\Restore-Offline.ps1 -Destination D:\gs-offline

The script joins the numbered parts into geoserver-3.0.2-offline.zip, verifies
the checksums, and extracts the package. Use a short extraction path to avoid
Windows path-length problems. Use -AssembleOnly if you only want the ZIP.
No git-lfs, Python, Maven download, or Codex installation is needed there.

Build on the protected computer:
  & D:\gs-offline\Build-Offline.ps1 -ProjectRoot 'D:\Users\kosikobk5415\WorkProjects\SMAPS\geoserver-oauth' -JavaHome 'D:\path\to\jdk-21'

Replace JavaHome with your real JDK 21 directory. The script uses the extracted
Maven repository directly; it does not replace your normal .m2 folder. Both
user and global Maven settings are explicitly set to the included minimal
settings file, so an internal mirror does not change cached repository IDs.

The build performs these steps:
  1. Upstream GeoServer: clean install, Maven offline (-o), upstream tests skipped.
  2. Root/WebGate: clean install, Maven offline (-o), all six WebGate tests run.
  3. install/create-war.bat assembles the final customized WAR.
  4. install/test-war.ps1 -PackageOnly checks its contents and configuration.
It uses -Dgit.commit.useNative=true for linked Git worktrees and normal clones.
It does not use -Dmaven.test.skip=true; upstream test JARs are needed by WebGate.

Results in the upgraded checkout:
  geoserver-3.0.2/src/web/app/target/geoserver.war  (base WAR)
  install/geoserver.war                          (customized final WAR)

If you only need the completed WAR, it is already included in the ZIP:
  outputs/geoserver.war                 (customized final WAR)
  outputs/base-geoserver.war            (upstream base WAR)
Do not put the base WAR into Tomcat as a replacement for the customized WAR.
No automatic deployment is performed. Existing external GeoServer data
directories, real WebGate/SSO, database connectivity, and GitLab runners need
their normal environment-specific validation.

The included validation logs record successful offline clean builds and WAR
package checks on Windows with JDK 21.0.9 and Maven 3.9.12. Upstream runtime
tests were skipped; WebGate's six tests were not skipped. Build-Offline.ps1
records new logs under build-logs in the extracted package directory.

The cache was verified for these commands and this exact upgrade. Additional
Maven goals, profiles, different source versions, or different operating
systems may need artifacts that are not in the cache. No private Maven
settings, user credential files, or JDK installation are included.

ZIP contents:
  repository/                  Maven dependencies, plugins, installed modules
  tools/apache-maven-3.9.12/    Maven executable and libraries
  settings.xml                 Minimal settings, without mirrors or servers
  Build-Offline.ps1             Run the complete offline build
  outputs/                     Prebuilt base and customized WARs
  validation/                  Offline build and package-check logs
  package-manifest.json        File sizes and SHA-256 hashes

The outer transfer-manifest.json records the ZIP checksum and every part's
checksum. Parts are ordinary Git files, not Git LFS objects.
