# Adding photos and videos

`import-media.swift` turns iPhone photos (`.HEIC`) and videos (`.MOV`) into files every browser can show,
and prints the lines to add to `index.html`. It needs a Mac with the Xcode Command Line Tools
(`xcode-select --install` if `swift` isn't found).

1. Copy the new `.HEIC` and `.MOV` files into `photos/`.
2. From the slideshow folder, run:

   ```bash
   swift -suppress-warnings tools/import-media.swift
   ```

   Swift compiles the script first, so it takes a few seconds to start. A video takes a little longer to convert.
3. It prints one line for each new file, like this:

   ```js
   {"src": "photos/IMG_4071.jpg", "file": "IMG_4071", "place": "?", "date": "Dec 3", "meal": "Afternoon", "time": "14:35", "region": "?", "province": "?"},
   ```

   Paste each line into the `PHOTOS` list in `index.html`, in time order next to its neighbours, and replace
   the `?`s with the place, region and province. Copy those from a neighbouring entry for the same stop, or use
   a new `region` name to start a new stop. The date, time and meal come from the photo itself; change the
   meal if the time-of-day guess is wrong.
4. Commit only the web files. The originals are large and contain your GPS location:

   ```bash
   git add index.html photos/*.jpg photos/*.mp4
   ```

## What the conversion does

- **Photos** become `NAME.jpg`: rotated upright, 2400px on the long side, with all metadata removed.
- **Videos** become `NAME.mp4` (H.264 at 5 Mbps, standard colour, original stereo sound, no metadata) plus a
  `NAME.jpg` poster frame for the grid, the intro mosaic and the slide's blurred background.
- Files that already exist are never overwritten, and the originals are left as they are, so it's safe to run again.
- Other formats (for example `.JPG` or `.PNG` from another camera) aren't handled. Resize those by hand and give
  them a lowercase `.jpg` name that doesn't clash with the original.
