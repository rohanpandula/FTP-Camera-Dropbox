# Save a held camera original without clearing its hold

An interrupted offload can leave an image inside `.offload-hold` while a different upload reuses its public name. Keep both files. This optional helper inspects the selected date and makes a separate recovery archive of **held photos only**. It cannot clear a hold, remove an original, change the public upload or resume offload.

Use Python 3.10 or newer on Linux with the camera job stopped and no active upload to that date. Read access to the holding directory is required. Choose mounted directories by their real paths. The recovery destination needs room for the complete held images and must support hard links and directory sync.

## 1. Inspect the selected date

Run from the project root. Replace these examples with the paths for a disposable rehearsal. The hot and cold roots each contain a sorted directory.

```sh
tool=contrib/unraid/ftpdropbox-rescue.py
hot=/example/hot
cold=/example/cold
day=2026-11-07
python3 "$tool" inspect "$hot" "$day" --cold-root "$cold"
```

This step reads the held originals, the matching public files and the direct and numbered cold candidates. It prints JSON. Each path is relative to the date folder. Look for the following.

- **same-file** means the same file identity was observed twice. Treat it as one copy.
- **same-bytes** means the content hash matched at a different file identity. This alone cannot establish independent physical storage or explain which transfer created that file.
- **different** means preserve both versions. A missing public file appears as null. An empty list of cold copies means no candidate was observed.
- When the cold root is unavailable, omit `--cold-root` from both inspection and saving. Check that `cold_inspected` is false. Inspect that tier separately when it returns.

An empty hold has no image to archive. An unreadable path, link or unsupported entry requires manual inspection. A held file and a numbered cold candidate can belong to different uploads even when their names resemble each other.

## 2. Save only the reviewed held originals

Choose a new ZIP on independent storage, outside both trees. Set the inspection variable to the exact id printed in step 1. The helper checks sizes, contents and file versions, verifies the staged ZIP, checks the sources again and publishes without replacing a different output.

```sh
inspection=replace-with-reviewed-id
archive=/example/rescue/held-2026-11-07.zip
python3 "$tool" save "$hot" "$day" --cold-root "$cold" --expect "$inspection" --output "$archive"
```

If anything changed, repeat inspection and review the new evidence. If the command was interrupted, run the same save again. A matching archive is read back and returns `already-saved`. A different or incomplete file is left alone. Choose another unused name and preserve the previous one for review. A forced termination can leave an unpublished hidden temporary file beside the destination.

## 3. Check the archive on its own

```sh
python3 "$tool" verify "$archive"
```

Expect `verified`, the reviewed id, image count and byte count. The check reads every ZIP member without the camera folders. Compare this id with the inspection. It detects accidental damage using the archive’s own inventory. Use only trusted archives. The original path, content digest and modification time in nanoseconds are in Inventory.json. Numbered folders keep equal basenames separate. The standard ZIP timestamp uses UTC with two-second precision and a 1980–2107 range. Image bytes are copied exactly.

Keep the hold in place until a separate copy has been restored and checked. Open the ZIP on independent storage, confirm the expected photo by its contents, and compare any newer public image before deciding how to reconcile the folder. A verified archive never authorizes source deletion. The tool checks for changes during copying but cannot stop a later write to either storage tier.
