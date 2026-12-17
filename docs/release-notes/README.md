# Release notes

One plain text file per release, named after its version: `1.0.1.txt`.

- Line 1 is one short sentence that sums up the release, for example "First public release."
  It is what the list of earlier updates shows for that version.
- Every other non-empty line is one item of the full notes, shown under "What's new in VERSION".
  A file with only line 1 shows that line as its only item.
- Plain sentences, no markdown, no em dashes. A leading "- " or "* " is dropped.

Where the files are used:

- `scripts/release.sh VERSION` passes this folder to `scripts/appcast.py`. The update's description
  in the feed is "What's new in VERSION" with its items, then "Earlier updates" with up to three
  older versions from this folder, newest first, each as its version and line 1.
- `scripts/publish-update.sh` uses `VERSION.txt` as the text of the GitHub release.
- The app bundles the files up to its own version for its "What's new" sheet.

Only files named like `1.2.3.txt` count; this README is ignored.
