# Publishing a beta update

Testers' apps read the signed feed in `update-feed.txt`. They only offer a version that is newer than the one installed, by SemVer order. `update-keys.json` holds only public keys. The apps trust a feed only when it is signed by the private key that matches one of them. Keep that private key on the machine that signs releases, outside the repository, and never copy it to Windows.

1. Raise `<Version>` in the app project and build on Windows with `tools\scripts\Build-Release.ps1`. It embeds the committed feed URL and refuses a version that is not newer than every line in `released-versions.txt`.
2. Copy the installer to the signing machine and sign its manifest. Use a fresh random path segment so the installer URL is never reused:

   ```sh
   python3 tools/release/publish_update.py manifest --installer <setup.exe> --version <version> --url https://<feed-host>/b/<random>/RooIndustries-OptimizationSuite-<version>-setup.exe --notes-file <notes.txt> --key <private-key.pem> --out <version>-feed.json
   python3 tools/release/publish_update.py verify --manifest <version>-feed.json --installer <setup.exe> --feed-url "$(cat tools/release/update-feed.txt)"
   ```

3. Dry run, then publish with `BLOB_READ_WRITE_TOKEN` set:

   ```sh
   python3 tools/release/publish_update.py publish --installer <setup.exe> --manifest <version>-feed.json --installer-path b/<random>/RooIndustries-OptimizationSuite-<version>-setup.exe --feed-path <feed path>
   python3 tools/release/publish_update.py publish ... --yes-publish
   ```

   Both runs stop if the version is not newer than the live beta and every version in `released-versions.txt`, or if the live feed doesn't verify (repair it with `set-feed` first). A rollback lowers the live feed but not that list, so testers who kept a rolled-back version are still offered the next publish. They save the live manifest as `<version>-feed.previous-live.json`, which is the rollback copy. After uploading, the tool reads the feed back over HTTPS until it serves the new manifest (Vercel can take up to a minute; the tool waits 90 seconds), checks the installer the same way, then adds the version to `released-versions.txt` in this checkout.
4. `publish` has already written the new line in `released-versions.txt`. Commit it to `main`. Until it is merged, publish only from this checkout: after a rollback, a checkout without the line would accept the same version again.

## Rolling back

Point the feed back at the saved manifest. If the live version isn't in `released-versions.txt` yet, add it first. `set-feed` refuses to roll back a live version newer than everything in that list, so a rebuilt copy of the bad version can't be published again. If it can't read the live feed (a server error, timeout, dropped connection or a feed cut short), it refuses before uploading; run it again. A missing feed, one over 64 KiB, a success answer other than 200 OK or one that doesn't verify can still be replaced. The tool also checks that the saved installer still downloads with the signed bytes:

```sh
python3 tools/release/publish_update.py set-feed --manifest <version>-feed.previous-live.json --feed-path <feed path>
python3 tools/release/publish_update.py set-feed --manifest <version>-feed.previous-live.json --feed-path <feed path> --yes-publish
```

This stops new downloads within about a minute. An app that already downloaded the bad version can still install it from its cache, and an app that installed it keeps it, because apps never move to a lower version. To replace a version testers already have, publish a fixed build with a higher version.

If a publish stops after the installer upload, the immutable installer path can't be uploaded again. Run `set-feed` with the new manifest to finish it, then add its version to `released-versions.txt`.

If publish stops after the feed upload, download the live feed (`curl -o live.json "$(cat tools/release/update-feed.txt)"`), check it with `verify --manifest live.json --feed-url "$(cat tools/release/update-feed.txt)"`, and if it shows the new version, add that version to `released-versions.txt`.

Before publication, run the [release upgrade rehearsal](../validation/Update/README.md#release-upgrade-rehearsal) with the signed manifest and matching installer as inputs. Run its read-only preflight first. Use an exclusive test window for `-MoveAsideExistingState`, and require `restore-verification` with `restored: true`, an empty `cleanupErrors` list and a passing invocation. Retain its ownership ledger and data archives. After publication, repeat with `-LiveFeed` to prove the real old app downloads and installs the live release.

## Removing old installers

List every file in the store with its path, size and upload time. The live feed and the installer it points at are marked. If the live feed points at an installer that is missing from the listing and the URL the feed names answers 404, it says so and prints the `set-feed` command that repairs the feed. If that URL answers 200, nothing is wrong (a publish landed while it listed); any other answer is reported with a pointer back to `list-store`:

```sh
python3 tools/release/publish_update.py list-store
```

Then dry run, and delete with `--yes-delete`, naming each installer path from the list:

```sh
python3 tools/release/publish_update.py delete-installers --path b/<random>/RooIndustries-OptimizationSuite-<version>-setup.exe --path ...
python3 tools/release/publish_update.py delete-installers --path ... --yes-delete
```

Both commands need `BLOB_READ_WRITE_TOKEN` set, as for `publish`, and send it only to the store's own API. `--path` takes a pathname exactly as `list-store` prints it. The feed's own URL and the installer URL in it are compared after decoding, so another spelling of either still counts as that file. `delete-installers` reads the live feed first and refuses, before deleting anything, if the feed doesn't verify, if it points at an installer that is missing and answers 404 (with the same repair command), if a path is the feed or the installer it points at, if a path is not a `b/<random>/RooIndustries-OptimizationSuite-<version>-setup.exe` installer of a version in `released-versions.txt`, or if the token opens a different store than the committed feed. The dry run names what it would delete and any path already gone from the store. Right before deleting it reads the feed again and refuses if it now points at one of the paths. After deleting, it downloads every URL at once and keeps retrying the ones that don't answer 404 for 90 seconds (the last try can take 20 seconds more), even when the store's answer to the delete was lost; run the same command again to finish one that stopped. Whatever those checks find, even if the run stops early (an error, or Ctrl+C while it waits for the store's answer or for the checks), it then reads the feed once more; if that read fails or is interrupted too, it says to run `list-store`. A run killed outright can't do that: run `list-store` afterwards. It fails naming each URL not confirmed gone. If a publish or rollback that ran at the same time left the feed pointing at an installer confirmed gone, it prints the `set-feed` command that repairs the feed. If the feed points at one that wasn't confirmed gone, it says what the check saw and asks you to run `list-store` before changing the feed. A deleted installer is gone for good: `set-feed` can't roll back to a manifest whose installer was deleted, so keep the installer of any version you may roll back to.
