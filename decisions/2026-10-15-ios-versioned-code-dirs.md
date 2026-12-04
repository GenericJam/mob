# A physical iPhone loads deployed BEAMs from numbered, committed directories

- Date: 2026-10-15
- Status: accepted
- Linear: MOB-408

## Context

`mix mob.deploy` can't rewrite a physical iPhone's signed bundle, so it copies
the app's BEAMs into the app's data container with `xcrun devicectl device
copy to`, and `mob_beam.m` loads them instead of the bundle's. Until now that
was one directory, `Documents/otp/<app>`, preferred whenever it existed, and
mob_dev replaced it with `--remove-existing-content true` so removed modules
didn't linger.

That flag doesn't do what its help says ("remove files from the destination
directory"). On an iPhone (devicectl 642.16, iOS 26) it empties the app's
whole data container except the destination: the SQLite database, every other
file in Documents, `Documents/otp`'s other entries, Library and tmp. Every
BEAM deploy wiped the app's data. And a copy interrupted part-way left
`Documents/otp/<app>` incomplete, which `mob_beam.m` still preferred, so the
app could not boot until another deploy succeeded.

devicectl has no delete or rename verb. A plain copy (no flag) only adds and
overwrites, so the host can't swap a directory atomically or clean one up.

## Decision

Each deploy is a new directory, and the phone decides what to load and what
to delete (`ios/mob_code_versions.h`, run by
`test/native/code_versions_test.c`):

- mob_dev uploads to `Documents/otp/<app>.versions/<N>/` with a plain copy,
  `N` above every entry already there (zero-padded to 10 digits), reads back
  `<app>.beam` to check it, then copies `<N>/.mob_complete` on its own. The
  marker is the commit.
- At boot `mob_beam.m` loads the highest `N` that has the marker; without one,
  the legacy `Documents/otp/<app>`; without that, the bundle. A copy that
  dies before its marker is never loaded, so the previous version keeps
  booting.
- Having chosen version `N`, it deletes every lower-numbered directory, marked
  or not (marker first, so a half-deleted one can't be chosen), and the legacy
  `Documents/otp/<app>`. Higher numbers without a marker are kept: one may be
  a deploy in progress. They go once a later deploy commits and boots.
- Development builds create `Documents/otp/<app>.versions/` at every boot.
  That is how mob_dev tells a runtime reads the layout: it uses it only when
  that directory exists on the phone *and* the project's mob has
  `ios/mob_code_versions.h` (so keep that file name). Otherwise it merges into
  `Documents/otp/<app>` without removing anything. After relaunching, mob_dev
  waits for `Documents/mob_diag_beams_dir.txt` (which every runtime since
  0.6.2 writes at boot) to name the directory it wrote, and fails the deploy
  if the app booted from another. See mob_dev's
  `decisions/2026-10-15-ios-deploy-never-empties-the-container.md`.

Rejected:

- **A pointer file naming the current version.** Rewriting it is the one write
  that has to be atomic, and devicectl doesn't say whether a copy replaces a
  file atomically; an emptied pointer would need a fallback scan anyway. The
  marker per directory is written once and only its existence matters.
- **Numbering from the Mac's clock.** Two Macs, or a clock set back, would
  deploy below the version already running. mob_dev numbers from the phone's
  own listing instead. (That serialises deploys made one after another; two
  deploys to one phone at the same moment can still pick the same `N`, as
  two concurrent deploys could always clobber each other.)
- **Collecting garbage from the Mac.** devicectl can't delete.

## Consequences

- A BEAM deploy no longer touches anything outside `Documents/otp/<app>*`
  (with mob_dev ≥ 0.7.28, whatever the runtime), and with mob ≥ 0.9.20 an
  interrupted one leaves the previous code running.
- A deploy uploads every BEAM again, as before (the old flag emptied the
  directory first). A module removed from the project is gone on the next
  versioned deploy instead of lingering.
- The `mix mob.deploy --native` run that first puts mob ≥ 0.9.20 on a phone
  still pushes to the legacy directory, because the new runtime hasn't booted
  yet to create `<app>.versions/`; its restart boots that runtime, the deploys
  after it are versioned, and the first versioned boot deletes the legacy
  directory.
- Release builds (`MOB_RELEASE`) don't create `<app>.versions/`, but still
  load what is there, as they loaded the legacy override before.
  **Corrected 2026-12-04 (MOB-581):** that was a bug, not a property to keep.
  A release installed over a dev install booted the dev deploy, its
  `mob_beam_flags` included, instead of the code it was signed with
  (GenericJam/mob#231). Release builds now always load the bundle and delete
  the deployed versions and the legacy override at boot.
- `<app>.versions/` outlives the runtime that made it. A `--native` downgrade
  below 0.9.20 is fine (the project's mob lacks the header, so mob_dev
  merges into the legacy directory the old runtime reads). Moving the
  project's mob across 0.9.20 *without* `--native` leaves the phone's runtime
  and mob_dev's choice disagreeing: a versioned upload an old runtime
  ignores, or a legacy merge a new runtime shadows with its committed version
  (and then deletes). mob_dev's boot check reports that as a failed deploy;
  the fix is `mix mob.deploy --native`.
