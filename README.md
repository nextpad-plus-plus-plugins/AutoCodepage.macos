# AutoCodepage (macOS port)

Automatic character-encoding / code-page detection for **Nextpad++** (the macOS
port of Notepad++), based on user-defined **file classes**.

A file class is a group of filename extensions plus a target encoding (and,
optionally, an expected language). Whenever a file is **opened** or its **tab is
activated** (also on **rename** or **language change**), the plugin looks up the
active document's extension; if it belongs to a file class — and the optional
language requirement is met — it determines the encoding that should be set for
that document.

This is a from-scratch macOS reimplementation of the Windows
[AutoCodepage](https://github.com/andreash88/AutoCodepage) plugin by
**Andreas Heim** (GPL v3). The original is written in Delphi/Object-Pascal (VCL);
only the **feature** is reproduced here in C++/Objective-C++ — the Delphi source
is not compiled.

## ⚠️ Host limitation — the encoding is detected, not applied

On Windows the plugin applies the encoding by sending the matching
`IDM_FORMAT_*` encoding command via `NPPM_MENUCOMMAND`
(`PerformMenuCommand(FileClassCodePage[idx])`).

**This macOS host exposes no plugin-reachable way to change a document's
encoding**, so the "apply" step here is a **documented diagnostic**: the plugin
fully detects the matching file class and the encoding it *would* set, logs it
(`NSLog`, visible in **Console.app**), then records the buffer exactly as the real
version would. It does **not** mutate the document encoding. Set the encoding from
the **Encoding** menu yourself. (Detection is intentionally silent on screen — a
popup on every tab switch would be intrusive — so the log line plus the
prominent in-dialog notes are the surface.)

Why it's blocked (precisely):

- **`NPPM_SETBUFFERENCODING`** (NPPMSG+67) is *declared* in
  `NppPluginInterfaceMac.h` but **has no handler** in the host's plugin message
  switch (`NppPluginManager.mm`) → it falls through to the default and returns 0
  (no-op). (`NppEditorConfig.macos` hit the same wall.)
- **`NPPM_MENUCOMMAND`** honours only a 5-item built-in IDM whitelist
  (`IDM_FILE_NEW/OPEN/SAVE/CLOSE/CLOSEALL`). Any `IDM_FORMAT_*` id is logged
  "Unhandled" and returns 0.
- **Scintilla** offers no route either: `SCI_SETCODEPAGE` only changes how the
  editor *interprets* bytes for display, not the host buffer's saved encoding.
  (Contrast the sibling **AutoEolFormat**, where `SCI_CONVERTEOLS` *does* exist
  for line endings, so that port applies for real.)

**One-line restore** for when the host implements encoding-set: replace the body
of `applyEncoding()` in `src/AutoCodepage.mm` (marked `ONE-LINE RESTORE POINT`)
with the real call, e.g.
`nppData._sendMessage(nppData._nppHandle, NPPM_SETBUFFERENCODING, currentBufferId(), uniModeFor(idm));`
Everything else (detection, the buffer catalog, the INI, both dialogs) is already
production code.

To silence the diagnostic entirely, add `NotifyOnDetect=0` under `[Header]` in the
INI (detection and the buffer catalog still work; only the `NSLog` line is
suppressed).

## Menu commands (Plugins ▸ AutoCodepage)

| Command | What it does |
| --- | --- |
| **Settings** | Manage file classes ↔ filename extensions ↔ encoding ↔ optional language. |
| **About** | Plugin info; the "Read some infos" link opens the bundled documentation. |

## Settings dialog

- **File classes** list (left) and **Filename extensions** list (right).
- `+ / Update / -` to add, rename/retarget, or delete a file class.
- **Code page to set** popup: the full Notepad++ encoding list, grouped by region
  (category rows are non-selectable headers).
- **Expected language** popup: blank = any language, otherwise one of the host's
  languages (queried live). The class only triggers when the document's language
  matches.
- **New filename extension(s)** field — separate multiple extensions with `;`.
  Each is normalised to a leading-dot form (e.g. `bat` → `.bat`).

Settings are stored as an INI file at
`~/Library/Application Support/Nextpad++/plugins/Config/AutoCodepage.ini`,
using the **same on-disk format as the Windows plugin** (`[Header] Version=1.0`,
`[Groups]`, one `[ClassName]` section per class with `Codepage=<id>`,
`Language=<id>` and `Ext1=…`), so configs are interchangeable between platforms.
The stored `Codepage` is the Windows `IDM_FORMAT_*` id and `Language` is the
Windows `L_*` enum value.

## Behaviour reproduced from the original

- **Event flow** (`Main.pas` `DoNppn*`): `FILEBEFORELOAD`/`BEFORESAVE`/
  `BEFORESHUTDOWN` block events; `FILEOPENED`/`FILELOADFAILED`/`CANCELSHUTDOWN`
  unblock; `BUFFERACTIVATED` + `FILESAVED` check the buffer; `LANGCHANGED`
  rechecks language; `FILERENAMED` rechecks the extension; `FILEBEFORECLOSE`
  drops the buffer from the catalog; `NPPN_READY` loads settings and evaluates
  the active document.
- **Buffers catalog** (`bufferId → filename`) so a class is acted on only once per
  `(buffer, filename)` pair — the exact "switch unless key-present AND
  value-present" gate from `CheckBufferChanges`.
- **Matching**: case-insensitive extension match, first matching class wins,
  classes sorted by name; optional language gate (`MatchLangType`).

> Like the original, AutoCodepage only helps with **already-existing** documents;
> the encoding of a brand-new untitled document is up to you.

## Building

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
cmake --install build     # → ~/Library/Application Support/Nextpad++/plugins/AutoCodepage/
```

Produces a universal (`arm64;x86_64`) `AutoCodepage.dylib`.

## License

GPL v3 — see [LICENSE](LICENSE). Original plugin © 2016–2024 Andreas Heim.
