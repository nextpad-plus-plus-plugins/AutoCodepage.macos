// AutoCodepage — macOS port
// Original Windows plugin: "AutoCodepage" by Andreas Heim (GPL v3, 2016-2024).
// Delphi/Object-Pascal (VCL) source under nppPluginsWin64/AutoCodepage/.
//
// Automatically switches a document's character encoding / code page based on
// user-defined "file classes" — groups of filename extensions, each mapped to a
// target encoding (and, optionally, an expected NPP language) — when a file is
// opened or its tab is activated (also on rename / language change). Ships a
// Settings dialog (manage file classes ↔ extensions ↔ encoding ↔ language) and
// an About dialog.
//
// The feature is reimplemented from scratch; the Delphi sources are NOT compiled.
// What is preserved verbatim from the original behaviour:
//   • The event flow (Main.pas DoNppn* overrides): FILEBEFORELOAD/BEFORESAVE/
//     BEFORESHUTDOWN set FBlockEvents; FILEOPENED/FILELOADFAILED/CANCELSHUTDOWN
//     clear it; BUFFERACTIVATED + FILESAVED run CheckBufferChanges; LANGCHANGED
//     runs CheckLangChanges; FILERENAMED runs CheckFileChanges; FILEBEFORECLOSE
//     drops the buffer from the catalog; NPPN_READY loads settings + applies to
//     the active document.
//   • The "buffers catalog" (bufferId → filename) so the encoding is switched
//     only once per (buffer, filename) pair, exactly like TBufferCatalog. The
//     "switch unless (key present) AND (value present)" gate is reproduced bit
//     for bit (Main.pas CheckBufferChanges).
//   • Extension matching: case-insensitive, first matching file class wins;
//     classes kept sorted by name (CompareText). (DataModule.pas / Main.pas
//     GetCurFileClassIdx.)
//   • The optional language gate: a class with Language=C_NO_LANGUAGE (-1)
//     matches any language; otherwise the active document's NPPM_GETCURRENTLANGTYPE
//     must equal the stored language id. (Main.pas MatchLangType.)
//   • The INI on-disk format ([Header] Version=1.0; [Groups] Name=active; per
//     class [Name] Codepage=<IDM> Language=<L_*> Ext1=.x …) so a config produced
//     on Windows is read here and vice-versa. The stored Codepage is the Windows
//     IDM_FORMAT_* command id; Language is the Windows L_* enum value.
//     (DataModule.pas.)
//   • The Settings dialog layout & semantics (dialog_TfrmSettings.pas): two list
//     boxes (file classes | extensions), +/Update/- group buttons, a grouped
//     "Code page to set" popup (category headers are disabled), an "Expected
//     language" popup whose entries are queried live from the host, the "Group
//     name" + "New filename extension(s)" fields, and a Close button.
//
// Platform mapping (the only thing that changes):
//   ::SendMessage(npp,…)               → nppData._sendMessage(nppData._nppHandle,…)
//   GetFileNameExt (NPPM_GETEXTPART)   → NPPM_GETFULLCURRENTPATH → pathExtension
//   GetLanguageType (NPPM_GETCURRENTLANGTYPE) → same message
//   GetLanguageName (NPPM_GETLANGUAGENAME)    → same message (queried live)
//   PerformMenuCommand(IDM_FORMAT_…)   → see HOST LIMITATION below (no-op/diag)
//   TIniFile                           → plain INI reader/writer (NSString I/O)
//   VCL TfrmSettings / TfrmAbout       → programmatic AppKit modal NSWindow/NSPanel
//   GetPluginConfigDir                 → NPPM_GETPLUGINSCONFIGDIR
//
// ── HOST LIMITATION (documented, NOT worked around — NO host change) ──────────
// The Windows plugin applies the encoding with
//     PerformMenuCommand(FSettings.FileClassCodePage[idx])
// i.e. it sends the stored IDM_FORMAT_* encoding command via NPPM_MENUCOMMAND.
// On this macOS host there is NO plugin-reachable path to set a buffer's
// encoding / code page:
//   • NPPM_MENUCOMMAND (NppPluginManager.mm) honours ONLY a 5-item built-in IDM
//     whitelist (IDM_FILE_NEW/OPEN/SAVE/CLOSE/CLOSEALL = 41001/41002/41006/
//     41003/41004). Any IDM_FORMAT_* id hits the default branch, is logged
//     "Unhandled NPPM_MENUCOMMAND IDM=…", and returns 0.
//   • NPPM_SETBUFFERENCODING (NPPMSG+67) is DECLARED in NppPluginInterfaceMac.h
//     but has NO case in NppPluginManager.mm's switch → falls through to the
//     default handler and returns 0 (no-op). (NppEditorConfig.macos hit the same
//     wall — see its "Host limitations" note #2.)
//   • Scintilla offers no route either: SCI_SETCODEPAGE only changes how the
//     editor *interprets* bytes for display (UTF-8 multibyte handling); it does
//     NOT drive the host Buffer's saved-encoding / reinterpret-and-reload
//     machinery, which is what the Encoding menu does. (Contrast the sibling
//     AutoEolFormat, where SCI_CONVERTEOLS *does* exist for EOL, so that port
//     applies for real.)
//
// THEREFORE the "apply" step here is a clearly-documented DIAGNOSTIC no-op: the
// plugin fully DETECTS the matching file class and the encoding it *would* set,
// logs the intended action (NSLog, visible in Console.app), and remembers it in
// the buffer catalog exactly as the real version would — but it cannot mutate the
// buffer encoding. The log line is opt-out via the INI key NotifyOnDetect=0 under
// [Header]. (We deliberately do NOT pop a dialog/notification per detection — that
// would interrupt the user on every tab switch — so the Settings/About dialogs
// carry a prominent note instead.)
//
// ── ONE-LINE RESTORE (when the host implements encoding-set) ──────────────────
// If/when the host adds a working NPPM_SETBUFFERENCODING handler (wParam =
// bufferId, lParam = UniMode/encoding) OR widens NPPM_MENUCOMMAND to accept
// IDM_FORMAT_*, replace the body of applyEncoding() (marked below) with the real
// call, e.g.:
//     nppData._sendMessage(nppData._nppHandle, NPPM_SETBUFFERENCODING,
//                          (uintptr_t)currentBufferId(), (intptr_t)uniModeFor(idm));
// or, if NPPM_MENUCOMMAND is widened:
//     nppData._sendMessage(nppData._nppHandle, NPPM_MENUCOMMAND, 0, (intptr_t)idm);
// Nothing else in this file needs to change — detection, the catalog, the INI,
// and both dialogs are already real.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>

#include <algorithm>
#include <dlfcn.h>
#include <map>
#include <string>
#include <vector>

// ── Windows menu-command / language ids (from NppMenuCmdID.pas; IDM=40000) ────
// Stored in the INI for cross-platform config compatibility.
//   IDM_FORMAT        = IDM + 5000 = 45000
//   IDM_FORMAT_ENCODE = IDM_FORMAT + 20 = 45020
#define IDM_FORMAT_ANSI            45004   // default "Codepage" when none stored
#define IDM_FORMAT_AS_UTF_8        45008   // UTF-8 without BOM
#define IDM_FORMAT_UTF_8           45005   // UTF-8 with BOM
#define IDM_FORMAT_UTF_16BE        45006
#define IDM_FORMAT_UTF_16LE        45007

#define IDM_FORMAT_ENCODE          45020
#define IDM_FORMAT_WIN_1250        (IDM_FORMAT_ENCODE + 0)
#define IDM_FORMAT_WIN_1251        (IDM_FORMAT_ENCODE + 1)
#define IDM_FORMAT_WIN_1252        (IDM_FORMAT_ENCODE + 2)
#define IDM_FORMAT_WIN_1253        (IDM_FORMAT_ENCODE + 3)
#define IDM_FORMAT_WIN_1254        (IDM_FORMAT_ENCODE + 4)
#define IDM_FORMAT_WIN_1255        (IDM_FORMAT_ENCODE + 5)
#define IDM_FORMAT_WIN_1256        (IDM_FORMAT_ENCODE + 6)
#define IDM_FORMAT_WIN_1257        (IDM_FORMAT_ENCODE + 7)
#define IDM_FORMAT_WIN_1258        (IDM_FORMAT_ENCODE + 8)
#define IDM_FORMAT_ISO_8859_1      (IDM_FORMAT_ENCODE + 9)
#define IDM_FORMAT_ISO_8859_2      (IDM_FORMAT_ENCODE + 10)
#define IDM_FORMAT_ISO_8859_3      (IDM_FORMAT_ENCODE + 11)
#define IDM_FORMAT_ISO_8859_4      (IDM_FORMAT_ENCODE + 12)
#define IDM_FORMAT_ISO_8859_5      (IDM_FORMAT_ENCODE + 13)
#define IDM_FORMAT_ISO_8859_6      (IDM_FORMAT_ENCODE + 14)
#define IDM_FORMAT_ISO_8859_7      (IDM_FORMAT_ENCODE + 15)
#define IDM_FORMAT_ISO_8859_8      (IDM_FORMAT_ENCODE + 16)
#define IDM_FORMAT_ISO_8859_9      (IDM_FORMAT_ENCODE + 17)
#define IDM_FORMAT_ISO_8859_13     (IDM_FORMAT_ENCODE + 20)
#define IDM_FORMAT_ISO_8859_14     (IDM_FORMAT_ENCODE + 21)
#define IDM_FORMAT_ISO_8859_15     (IDM_FORMAT_ENCODE + 22)
#define IDM_FORMAT_DOS_437         (IDM_FORMAT_ENCODE + 24)
#define IDM_FORMAT_DOS_720         (IDM_FORMAT_ENCODE + 25)
#define IDM_FORMAT_DOS_737         (IDM_FORMAT_ENCODE + 26)
#define IDM_FORMAT_DOS_775         (IDM_FORMAT_ENCODE + 27)
#define IDM_FORMAT_DOS_850         (IDM_FORMAT_ENCODE + 28)
#define IDM_FORMAT_DOS_852         (IDM_FORMAT_ENCODE + 29)
#define IDM_FORMAT_DOS_855         (IDM_FORMAT_ENCODE + 30)
#define IDM_FORMAT_DOS_857         (IDM_FORMAT_ENCODE + 31)
#define IDM_FORMAT_DOS_858         (IDM_FORMAT_ENCODE + 32)
#define IDM_FORMAT_DOS_860         (IDM_FORMAT_ENCODE + 33)
#define IDM_FORMAT_DOS_861         (IDM_FORMAT_ENCODE + 34)
#define IDM_FORMAT_DOS_862         (IDM_FORMAT_ENCODE + 35)
#define IDM_FORMAT_DOS_863         (IDM_FORMAT_ENCODE + 36)
#define IDM_FORMAT_DOS_865         (IDM_FORMAT_ENCODE + 37)
#define IDM_FORMAT_DOS_866         (IDM_FORMAT_ENCODE + 38)
#define IDM_FORMAT_DOS_869         (IDM_FORMAT_ENCODE + 39)
#define IDM_FORMAT_BIG5            (IDM_FORMAT_ENCODE + 40)
#define IDM_FORMAT_GB2312          (IDM_FORMAT_ENCODE + 41)
#define IDM_FORMAT_SHIFT_JIS       (IDM_FORMAT_ENCODE + 42)
#define IDM_FORMAT_KOREAN_WIN      (IDM_FORMAT_ENCODE + 43)
#define IDM_FORMAT_EUC_KR          (IDM_FORMAT_ENCODE + 44)
#define IDM_FORMAT_TIS_620         (IDM_FORMAT_ENCODE + 45)
#define IDM_FORMAT_MAC_CYRILLIC    (IDM_FORMAT_ENCODE + 46)
#define IDM_FORMAT_KOI8U_CYRILLIC  (IDM_FORMAT_ENCODE + 47)
#define IDM_FORMAT_KOI8R_CYRILLIC  (IDM_FORMAT_ENCODE + 48)

// Sentinel used as a non-selectable combobox category header (Delphi: C_GROUP_HDR).
static const int C_GROUP_HDR  = -2;
// "Language undefined" — a class with this language matches any language.
static const int C_NO_LANGUAGE = -1;

// ── plugin-wide state ────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "AutoCodepage";
static const int   nbFunc      = 2;

NppData  nppData;          // global so the SendMessage compat layer resolves
FuncItem funcItem[nbFunc];

// Mirror of Main.pas instance state.
static std::map<intptr_t, std::string> g_buffers;       // bufferId → full path (TBufferCatalog)
static bool                            g_blockEvents = false;  // FBlockEvents
static bool                            g_notifyOnDetect = true; // diagnostic surface (opt-out)

// ── data model (mirror of DataModule.pas TFileClass / TSettings) ─────────────
struct FileClass {
    std::string              name;
    int                      codePage = IDM_FORMAT_ANSI;  // a Windows IDM_FORMAT_* id
    int                      language = C_NO_LANGUAGE;     // a Windows L_* id, or -1
    std::vector<std::string> extensions;                   // stored WITH a leading dot, e.g. ".bat"
};

struct Settings {
    bool                   valid = false;
    std::vector<FileClass> classes;        // kept sorted by name (case-insensitive)
};

static Settings g_settings;

// Mirror of GetCurFileClassIdx's result (Main.pas FCurFileClassIdx).
static int g_curFileClassIdx = -1;

// ── small string helpers ─────────────────────────────────────────────────────
static std::string trim(const std::string &s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return "";
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

static std::string toLower(const std::string &s) {
    std::string r = s;
    std::transform(r.begin(), r.end(), r.begin(),
                   [](unsigned char c) { return (char)std::tolower(c); });
    return r;
}

static bool iEquals(const std::string &a, const std::string &b) {
    return toLower(a) == toLower(b);
}

// CompareText-style ordering used by TFileClasses.Sort (case-insensitive).
static bool classLess(const FileClass &a, const FileClass &b) {
    return toLower(a.name) < toLower(b.name);
}

static void sortClasses() {
    std::stable_sort(g_settings.classes.begin(), g_settings.classes.end(), classLess);
}

// ── platform helpers ─────────────────────────────────────────────────────────
static intptr_t currentBufferId() {
    return nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTBUFFERID, 0, 0);
}

// Full path of the current document (UTF-8). Empty if the buffer is untitled.
static std::string fullCurrentPath() {
    char buf[4096] = {0};
    intptr_t ok = nppData._sendMessage(nppData._nppHandle, NPPM_GETFULLCURRENTPATH,
                                       (uintptr_t)sizeof(buf), (intptr_t)buf);
    if (ok == 0) return std::string();
    return std::string(buf);
}

// Filename extension of the current document, normalised to ".ext".
// Mirrors GetFileNameExt which returned ".ext". "" when none / untitled.
static std::string currentFileNameExt() {
    @autoreleasepool {
        std::string path = fullCurrentPath();
        if (path.empty()) return std::string();
        NSString *p   = [NSString stringWithUTF8String:path.c_str()];
        NSString *ext = [p pathExtension];        // "bat", no dot; "" if none
        if (ext.length == 0) return std::string();
        return std::string(".") + ext.UTF8String;  // → ".bat"
    }
}

// Active document's language id (Windows L_* convention). (NPPM_GETCURRENTLANGTYPE)
static int currentLangType() {
    int lang = C_NO_LANGUAGE;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&lang);
    return lang;
}

// Human-readable name for a Windows L_* language id, queried live from the host
// (NPPM_GETLANGUAGENAME). Empty if the host doesn't know that id.
static std::string languageName(int langType) {
    char buf[1024] = {0};
    intptr_t n = nppData._sendMessage(nppData._nppHandle, NPPM_GETLANGUAGENAME,
                                      (uintptr_t)langType, (intptr_t)buf);
    if (n <= 0) return std::string();
    return std::string(buf);
}

// ── settings persistence (INI under NPPM_GETPLUGINSCONFIGDIR) ─────────────────
// File name = plugin name with spaces removed + ".ini" (== Windows GetName
// stripped of spaces). "AutoCodepage" has no spaces → "AutoCodepage.ini".
static NSString *settingsFilePath() {
    @autoreleasepool {
        char buf[2048] = {0};
        nppData._sendMessage(nppData._nppHandle, NPPM_GETPLUGINSCONFIGDIR,
                             (uintptr_t)sizeof(buf), (intptr_t)buf);
        NSString *cfgRoot = (buf[0] != '\0')
            ? [NSString stringWithUTF8String:buf]
            : [[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                  NSUserDomainMask, YES).firstObject
                  stringByAppendingPathComponent:@"Nextpad++/plugins/Config"] copy];
        [[NSFileManager defaultManager] createDirectoryAtPath:cfgRoot
                                  withIntermediateDirectories:YES
                                                   attributes:nil error:nil];
        return [cfgRoot stringByAppendingPathComponent:@"AutoCodepage.ini"];
    }
}

// Parse the INI into g_settings. Mirrors TSettings.LoadSettings:
//   [Header] Version must equal "1.0" (if the file exists) else settings invalid.
//            (macOS extra, optional) NotifyOnDetect=0 silences the diagnostic.
//   [Groups] one "ClassName=active" line per file class.
//   [ClassName] Codepage=<idm>, Language=<L_*>, Ext1=.x, Ext2=.y, … (key names
//   beyond Codepage/Language are arbitrary; only the values matter — exactly like
//   the Delphi reader, which drops the Codepage/Language keys then treats every
//   remaining value as an extension).
static void loadSettings() {
    @autoreleasepool {
        g_settings.classes.clear();
        g_settings.valid = false;
        g_notifyOnDetect = true;

        NSString *path = settingsFilePath();
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path];

        // No file yet → start with an empty-but-VALID model (Windows: a missing
        // file skips the header check and is considered valid).
        if (!exists) {
            g_settings.valid = true;
            return;
        }

        NSString *content = [NSString stringWithContentsOfFile:path
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
        if (!content)
            content = [NSString stringWithContentsOfFile:path
                                                encoding:NSWindowsCP1252StringEncoding
                                                   error:nil];
        if (!content) { g_settings.valid = true; return; }

        // Parse into sections → ordered list of (key,value) pairs.
        std::map<std::string, std::vector<std::pair<std::string, std::string>>> sections;
        std::string curSection;
        for (NSString *raw in [content componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet newlineCharacterSet]]) {
            std::string line = trim(raw.UTF8String);
            if (line.empty() || line[0] == ';' || line[0] == '#') continue;
            if (line.front() == '[' && line.back() == ']') {
                curSection = trim(line.substr(1, line.size() - 2));
                sections[curSection];   // ensure section exists even if empty
                continue;
            }
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            std::string key = trim(line.substr(0, eq));
            std::string val = trim(line.substr(eq + 1));
            sections[curSection].emplace_back(key, val);
        }

        // Header version check + optional diagnostic toggle.
        auto headerIt = sections.find("Header");
        if (headerIt != sections.end()) {
            std::string version;
            for (auto &kv : headerIt->second) {
                if (iEquals(kv.first, "Version")) version = kv.second;
                else if (iEquals(kv.first, "NotifyOnDetect"))
                    g_notifyOnDetect = !(kv.second == "0" || iEquals(kv.second, "false") ||
                                         iEquals(kv.second, "no"));
            }
            if (!iEquals(version, "1.0")) return;   // invalid → leave classes empty
        }

        // File classes from [Groups].
        auto groupsIt = sections.find("Groups");
        if (groupsIt != sections.end()) {
            for (auto &kv : groupsIt->second) {
                const std::string &className = kv.first;
                if (className.empty()) continue;
                FileClass fc;
                fc.name = className;

                auto secIt = sections.find(className);
                if (secIt != sections.end()) {
                    for (auto &e : secIt->second) {
                        if (iEquals(e.first, "Codepage")) {
                            fc.codePage = atoi(e.second.c_str());
                        } else if (iEquals(e.first, "Language")) {
                            fc.language = atoi(e.second.c_str());
                        } else {
                            // Any other key (Ext1, Ext2, …) is a filename extension.
                            std::string ext = e.second;
                            if (!ext.empty()) fc.extensions.push_back(ext);
                        }
                    }
                }
                if (fc.codePage == 0) fc.codePage = IDM_FORMAT_ANSI;

                // De-dup extensions case-insensitively, keep sorted (TStringList).
                std::sort(fc.extensions.begin(), fc.extensions.end(),
                          [](const std::string &a, const std::string &b) { return toLower(a) < toLower(b); });
                fc.extensions.erase(std::unique(fc.extensions.begin(), fc.extensions.end(),
                                                [](const std::string &a, const std::string &b) { return iEquals(a, b); }),
                                    fc.extensions.end());
                g_settings.classes.push_back(std::move(fc));
            }
        }

        sortClasses();
        g_settings.valid = true;
    }
}

// Serialise g_settings to the INI. Mirrors TSettings.SaveSettings byte-format.
static void saveSettings() {
    @autoreleasepool {
        if (!g_settings.valid) return;

        std::string s;
        s += "[Header]\n";
        s += "Version=1.0\n";
        if (!g_notifyOnDetect) s += "NotifyOnDetect=0\n";

        if (!g_settings.classes.empty()) {
            // [Groups] block.
            s += "\n[Groups]\n";
            for (auto &fc : g_settings.classes)
                s += fc.name + "=active\n";

            // One section per file class.
            for (auto &fc : g_settings.classes) {
                s += "\n[" + fc.name + "]\n";
                s += "Codepage=" + std::to_string(fc.codePage) + "\n";
                s += "Language=" + std::to_string(fc.language) + "\n";
                int n = 1;
                for (auto &ext : fc.extensions)
                    s += "Ext" + std::to_string(n++) + "=" + ext + "\n";
            }
        }

        NSString *str = [NSString stringWithUTF8String:s.c_str()];
        [str writeToFile:settingsFilePath() atomically:YES
                encoding:NSUTF8StringEncoding error:nil];
    }
}

// ── data-model mutators used by the Settings dialog (mirror DataModule.pas) ───
static int findClassIndex(const std::string &name) {
    for (size_t i = 0; i < g_settings.classes.size(); ++i)
        if (iEquals(g_settings.classes[i].name, name)) return (int)i;
    return -1;
}

static void addFileClass(const std::string &name, int codePage, int language) {
    if (!g_settings.valid) return;
    if (findClassIndex(name) != -1) return;            // no duplicates
    FileClass fc; fc.name = name; fc.codePage = codePage; fc.language = language;
    g_settings.classes.push_back(std::move(fc));
    sortClasses();
}

static void updateFileClass(const std::string &oldName, const std::string &newName,
                            int codePage, int language) {
    if (!g_settings.valid) return;
    int idx = findClassIndex(oldName);
    if (idx == -1) return;
    g_settings.classes[idx].name     = newName;
    g_settings.classes[idx].codePage = codePage;
    g_settings.classes[idx].language = language;
    sortClasses();
}

static void deleteFileClass(const std::string &name) {
    if (!g_settings.valid) return;
    int idx = findClassIndex(name);
    if (idx == -1) return;
    g_settings.classes.erase(g_settings.classes.begin() + idx);
}

// Replace a class's whole extension list (mirrors SetExtensions). Keeps the list
// sorted + de-duplicated case-insensitively like the Delphi TStringList.
static void setExtensions(const std::string &className, const std::vector<std::string> &exts) {
    if (!g_settings.valid) return;
    int idx = findClassIndex(className);
    if (idx == -1) return;
    std::vector<std::string> v = exts;
    std::sort(v.begin(), v.end(), [](const std::string &a, const std::string &b) { return toLower(a) < toLower(b); });
    v.erase(std::unique(v.begin(), v.end(), [](const std::string &a, const std::string &b) { return iEquals(a, b); }), v.end());
    g_settings.classes[idx].extensions = std::move(v);
}

// ── encoding label lookup (for the diagnostic surface) ────────────────────────
// Maps a Windows IDM_FORMAT_* id back to the human label shown in the Settings
// popup (mirror of EncodingMappings in dialog_TfrmSettings.pas, headers omitted).
static std::string encodingLabelForIdm(int idm) {
    switch (idm) {
        case IDM_FORMAT_ANSI:          return "ANSI";
        case IDM_FORMAT_AS_UTF_8:      return "UTF-8 (no BOM)";
        case IDM_FORMAT_UTF_8:         return "UTF-8 (with BOM)";
        case IDM_FORMAT_UTF_16BE:      return "UTF-16 Big Endian";
        case IDM_FORMAT_UTF_16LE:      return "UTF-16 Little Endian";
        case IDM_FORMAT_ISO_8859_6:    return "ISO 8859-6";
        case IDM_FORMAT_DOS_720:       return "OEM 720";
        case IDM_FORMAT_WIN_1256:      return "Windows-1256";
        case IDM_FORMAT_ISO_8859_4:    return "ISO 8859-4";
        case IDM_FORMAT_ISO_8859_13:   return "ISO 8859-13";
        case IDM_FORMAT_DOS_775:       return "OEM 775";
        case IDM_FORMAT_WIN_1257:      return "Windows-1257";
        case IDM_FORMAT_ISO_8859_14:   return "ISO 8859-14";
        case IDM_FORMAT_ISO_8859_5:    return "ISO 8859-5";
        case IDM_FORMAT_KOI8R_CYRILLIC:return "KOI8-R";
        case IDM_FORMAT_KOI8U_CYRILLIC:return "KOI8-U";
        case IDM_FORMAT_MAC_CYRILLIC:  return "Macintosh (Cyrillic)";
        case IDM_FORMAT_DOS_855:       return "OEM 855";
        case IDM_FORMAT_DOS_866:       return "OEM 866";
        case IDM_FORMAT_WIN_1251:      return "Windows-1251";
        case IDM_FORMAT_DOS_852:       return "OEM 852";
        case IDM_FORMAT_WIN_1250:      return "Windows-1250";
        case IDM_FORMAT_BIG5:          return "BIG5 (traditional)";
        case IDM_FORMAT_GB2312:        return "GB2312 (simplified)";
        case IDM_FORMAT_ISO_8859_2:    return "ISO 8859-2";
        case IDM_FORMAT_ISO_8859_7:    return "ISO 8859-7";
        case IDM_FORMAT_DOS_737:       return "OEM 737";
        case IDM_FORMAT_DOS_869:       return "OEM 869";
        case IDM_FORMAT_WIN_1253:      return "Windows-1253";
        case IDM_FORMAT_ISO_8859_8:    return "ISO 8859-8";
        case IDM_FORMAT_DOS_862:       return "OEM 862";
        case IDM_FORMAT_WIN_1255:      return "Windows-1255";
        case IDM_FORMAT_SHIFT_JIS:     return "Shift-JIS";
        case IDM_FORMAT_KOREAN_WIN:    return "Windows-949";
        case IDM_FORMAT_EUC_KR:        return "EUC-KR";
        case IDM_FORMAT_DOS_861:       return "OEM 861: icelandic";
        case IDM_FORMAT_DOS_865:       return "OEM 865: nordic";
        case IDM_FORMAT_TIS_620:       return "TIS-620";
        case IDM_FORMAT_ISO_8859_3:    return "ISO 8859-3";
        case IDM_FORMAT_ISO_8859_9:    return "ISO 8859-9";
        case IDM_FORMAT_DOS_857:       return "OEM 857";
        case IDM_FORMAT_WIN_1254:      return "Windows-1254";
        case IDM_FORMAT_ISO_8859_1:    return "ISO 8859-1";
        case IDM_FORMAT_ISO_8859_15:   return "ISO 8859-15";
        case IDM_FORMAT_DOS_850:       return "OEM 850";
        case IDM_FORMAT_DOS_858:       return "OEM 858";
        case IDM_FORMAT_DOS_860:       return "OEM 860: portuguese";
        case IDM_FORMAT_DOS_863:       return "OEM 863: french";
        case IDM_FORMAT_DOS_437:       return "OEM 437: US";
        case IDM_FORMAT_WIN_1252:      return "Windows-1252";
        case IDM_FORMAT_WIN_1258:      return "Windows-1258";
        default:                       return "encoding id " + std::to_string(idm);
    }
}

// ── core matching + (would-be) encoding apply (mirror Main.pas) ───────────────
//
// GetCurFileClassIdx: index of the file class whose extension list contains the
// active document's extension, or -1. First match wins (classes are sorted).
// Sets the global g_curFileClassIdx exactly like the Delphi side effect.
static void computeCurFileClassIdx() {
    g_curFileClassIdx = -1;
    if (!g_settings.valid) return;

    std::string ext = currentFileNameExt();     // ".bat" or ""
    if (ext.empty()) return;

    for (size_t c = 0; c < g_settings.classes.size(); ++c) {
        for (auto &e : g_settings.classes[c].extensions) {
            if (iEquals(e, ext)) { g_curFileClassIdx = (int)c; return; }
        }
    }
}

// MatchFileNameExt (Main.pas): recompute the class index and report a hit.
static bool matchFileNameExt() {
    computeCurFileClassIdx();
    return g_curFileClassIdx >= 0;
}

// MatchLangType (Main.pas): a class with Language=C_NO_LANGUAGE matches any
// language; otherwise the active document's language must equal the stored id.
static bool matchLangType() {
    computeCurFileClassIdx();
    if (g_curFileClassIdx < 0) return false;
    if (g_settings.classes[g_curFileClassIdx].language == C_NO_LANGUAGE) return true;
    return currentLangType() == g_settings.classes[g_curFileClassIdx].language;
}

// SwitchToEncoding (Main.pas): on Windows this is
//     PerformMenuCommand(FileClassCodePage[idx]).
// On this host there is no plugin-reachable encoding-set path (see the HOST
// LIMITATION banner at the top of the file), so this DETECTS the target encoding
// and surfaces it as a diagnostic instead of mutating the buffer.
//
// ▸▸▸ ONE-LINE RESTORE POINT ◂◂◂ — when the host implements encoding-set, replace
//     the body below with the real call (NPPM_SETBUFFERENCODING / widened
//     NPPM_MENUCOMMAND). Detection + catalog + INI are already production code.
static void applyEncoding(int classIdx) {
    if (classIdx < 0 || classIdx >= (int)g_settings.classes.size()) return;
    int  idm   = g_settings.classes[classIdx].codePage;
    std::string label = encodingLabelForIdm(idm);
    std::string name  = g_settings.classes[classIdx].name;

    // Diagnostic (authoritative): this is exactly what PerformMenuCommand(idm)
    // would do on Windows. Visible in Console.app; opt-out via [Header]
    // NotifyOnDetect=0. We deliberately do NOT pop a modal/notification on every
    // detection — that would interrupt the user on each tab switch — so the log
    // line plus the prominent Settings/About notes are the surface.
    if (g_notifyOnDetect) {
        NSLog(@"[AutoCodepage] DETECTED class \"%s\" → would set encoding \"%s\" "
              @"(IDM_FORMAT id %d) on buffer %ld. NOT APPLIED: this host exposes no "
              @"plugin-reachable encoding-set path (NPPM_SETBUFFERENCODING is "
              @"declared-but-unimplemented; NPPM_MENUCOMMAND won't invoke IDM_FORMAT_*). "
              @"Set the encoding manually via the Encoding menu.",
              name.c_str(), label.c_str(), idm, (long)currentBufferId());
    }
}

// CheckBufferChanges (Main.pas): apply only if BOTH extension and language match,
// and only if this (buffer, filename) pair hasn't been handled before.
static void checkBufferChanges() {
    if (!matchFileNameExt() || !matchLangType()) return;

    intptr_t    bufId    = currentBufferId();
    std::string fileName = fullCurrentPath();

    auto it = g_buffers.find(bufId);
    bool sameKey = (it != g_buffers.end());
    bool sameVal = false;
    for (auto &kv : g_buffers) if (kv.second == fileName) { sameVal = true; break; }

    // Windows: switch unless (key already present) AND (value already present).
    if (!sameKey || !sameVal) {
        g_buffers[bufId] = fileName;             // AddOrSetValue
        applyEncoding(g_curFileClassIdx);
    }
}

static void removeCurrentBufferFromCatalog() {
    g_buffers.erase(currentBufferId());
}

// CheckLangChanges (Main.pas): after a language change, drop from the catalog if
// the new language no longer matches; else (re)check the buffer.
static void checkLangChanges() {
    if (!matchLangType())
        removeCurrentBufferFromCatalog();
    else
        checkBufferChanges();
}

// CheckFileChanges (Main.pas, after rename): drop from the catalog if the new
// extension no longer matches a class; else (re)check the buffer.
static void checkFileChanges() {
    if (!matchFileNameExt())
        removeCurrentBufferFromCatalog();
    else
        checkBufferChanges();
}

// Emulate DoNppnBufferActivated() — used on NPPN_READY and after the Settings
// dialog closes (Plugin.UpdateCurBuffer).
static void updateCurBuffer() {
    if (g_blockEvents) return;
    checkBufferChanges();
}

// =============================================================================
// Settings dialog (programmatic AppKit modal — replaces VCL TfrmSettings)
// =============================================================================
//
// Faithful to dialog_TfrmSettings.pas: two list boxes (file classes | filename
// extensions), the "+ / Update / -" group buttons, a grouped "Code page to set"
// popup (category headers are non-selectable), an "Expected language" popup
// whose entries are queried from the host, the "Group name" and "New filename
// extension(s)" fields, and a Close button. The data model is g_settings; edits
// persist on every action (the Delphi version saved on TSettings destruction —
// we save eagerly, equivalent and crash-safe). On close the active document is
// re-evaluated (Plugin.LoadSettings + UpdateCurBuffer).

// Encoding popup entries (mirror EncodingMappings in dialog_TfrmSettings.pas).
// Headers (C_GROUP_HDR) become disabled rows. Order preserved from the original.
struct EncodingEntry { const char *name; int idm; };
static const EncodingEntry kEncodingEntries[] = {
    {"Common",               C_GROUP_HDR},
    {"ANSI",                 IDM_FORMAT_ANSI},
    {"UTF-8 (no BOM)",       IDM_FORMAT_AS_UTF_8},
    {"UTF-8 (with BOM)",     IDM_FORMAT_UTF_8},
    {"UTF-16 Big Endian",    IDM_FORMAT_UTF_16BE},
    {"UTF-16 Little Endian", IDM_FORMAT_UTF_16LE},
    {"Arabic",               C_GROUP_HDR},
    {"ISO 8859-6",           IDM_FORMAT_ISO_8859_6},
    {"OEM 720",              IDM_FORMAT_DOS_720},
    {"Windows-1256",         IDM_FORMAT_WIN_1256},
    {"Baltic",               C_GROUP_HDR},
    {"ISO 8859-4",           IDM_FORMAT_ISO_8859_4},
    {"ISO 8859-13",          IDM_FORMAT_ISO_8859_13},
    {"OEM 775",              IDM_FORMAT_DOS_775},
    {"Windows-1257",         IDM_FORMAT_WIN_1257},
    {"Celtic",               C_GROUP_HDR},
    {"ISO 8859-14",          IDM_FORMAT_ISO_8859_14},
    {"Cyrillic",             C_GROUP_HDR},
    {"ISO 8859-5",           IDM_FORMAT_ISO_8859_5},
    {"KOI8-R",               IDM_FORMAT_KOI8R_CYRILLIC},
    {"KOI8-U",               IDM_FORMAT_KOI8U_CYRILLIC},
    {"Macintosh",            IDM_FORMAT_MAC_CYRILLIC},
    {"OEM 855",              IDM_FORMAT_DOS_855},
    {"OEM 866",              IDM_FORMAT_DOS_866},
    {"Windows-1251",         IDM_FORMAT_WIN_1251},
    {"Middle European",      C_GROUP_HDR},
    {"OEM 852",              IDM_FORMAT_DOS_852},
    {"Windows-1250",         IDM_FORMAT_WIN_1250},
    {"Chinese",              C_GROUP_HDR},
    {"BIG5 (traditional)",   IDM_FORMAT_BIG5},
    {"GB2312 (simplified)",  IDM_FORMAT_GB2312},
    {"East European",        C_GROUP_HDR},
    {"ISO 8859-2",           IDM_FORMAT_ISO_8859_2},
    {"Greek",                C_GROUP_HDR},
    {"ISO 8859-7",           IDM_FORMAT_ISO_8859_7},
    {"OEM 737",              IDM_FORMAT_DOS_737},
    {"OEM 869",              IDM_FORMAT_DOS_869},
    {"Windows-1253",         IDM_FORMAT_WIN_1253},
    {"Hebrew",               C_GROUP_HDR},
    {"ISO 8859-8",           IDM_FORMAT_ISO_8859_8},
    {"OEM 862",              IDM_FORMAT_DOS_862},
    {"Windows-1255",         IDM_FORMAT_WIN_1255},
    {"Japanese",             C_GROUP_HDR},
    {"Shift-JIS",            IDM_FORMAT_SHIFT_JIS},
    {"Korean",               C_GROUP_HDR},
    {"Windows-949",          IDM_FORMAT_KOREAN_WIN},
    {"EUC-KR",               IDM_FORMAT_EUC_KR},
    {"North European",       C_GROUP_HDR},
    {"OEM 861: icelandic",   IDM_FORMAT_DOS_861},
    {"OEM 865: nordic",      IDM_FORMAT_DOS_865},
    {"Thai",                 C_GROUP_HDR},
    {"TIS-620",              IDM_FORMAT_TIS_620},
    {"Turkish",              C_GROUP_HDR},
    {"ISO 8859-3",           IDM_FORMAT_ISO_8859_3},
    {"ISO 8859-9",           IDM_FORMAT_ISO_8859_9},
    {"OEM 857",              IDM_FORMAT_DOS_857},
    {"Windows-1254",         IDM_FORMAT_WIN_1254},
    {"West European",        C_GROUP_HDR},
    {"ISO 8859-1",           IDM_FORMAT_ISO_8859_1},
    {"ISO 8859-15",          IDM_FORMAT_ISO_8859_15},
    {"OEM 850",              IDM_FORMAT_DOS_850},
    {"OEM 858",              IDM_FORMAT_DOS_858},
    {"OEM 860: portuguese",  IDM_FORMAT_DOS_860},
    {"OEM 863: french",      IDM_FORMAT_DOS_863},
    {"OEM 437: US",          IDM_FORMAT_DOS_437},
    {"Windows-1252",         IDM_FORMAT_WIN_1252},
    {"Vietnamese",           C_GROUP_HDR},
    {"Windows-1258",         IDM_FORMAT_WIN_1258},
};
static const int kEncodingEntryCount =
    (int)(sizeof(kEncodingEntries) / sizeof(kEncodingEntries[0]));

@interface ACPSettingsController : NSObject <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
@end

@implementation ACPSettingsController {
    NSWindow      *_window;
    NSTableView   *_groupsTable;
    NSTableView   *_extTable;
    NSPopUpButton *_cpPopup;       // "Code page to set"
    NSPopUpButton *_langPopup;     // "Expected language"
    NSTextField   *_groupNameField;
    NSTextField   *_extField;
    NSButton      *_btnAddGroup;
    NSButton      *_btnUpdateGroup;
    NSButton      *_btnDeleteGroup;
    NSButton      *_btnAddExt;
    NSButton      *_btnDeleteExt;
    NSArray<NSNumber *> *_cpIdms;    // cp popup item index → IDM id (C_GROUP_HDR for headers)
    NSArray<NSNumber *> *_langIds;   // lang popup item index → L_* id (C_NO_LANGUAGE for "")
    BOOL          _inUpdateGUI;
}

// Fill the "Code page to set" popup from kEncodingEntries; disable header rows.
- (void)initCpList {
    NSMutableArray<NSNumber *> *idms = [NSMutableArray array];
    for (int i = 0; i < kEncodingEntryCount; ++i) {
        NSString *title = [NSString stringWithUTF8String:kEncodingEntries[i].name];
        [_cpPopup addItemWithTitle:title];
        NSMenuItem *item = [_cpPopup itemAtIndex:_cpPopup.numberOfItems - 1];
        if (kEncodingEntries[i].idm == C_GROUP_HDR) {
            item.enabled = NO;                       // non-selectable category header
            // Indent real entries so headers read as headers (cosmetic).
        } else {
            item.indentationLevel = 1;
        }
        [idms addObject:@(kEncodingEntries[i].idm)];
    }
    _cpIdms = idms;
    [_cpPopup selectItemAtIndex:-1];
}

// Fill the "Expected language" popup. Entry 0 is "" = C_NO_LANGUAGE (any), then
// every language the host knows (queried via NPPM_GETLANGUAGENAME), skipping
// L_USER (15) and the deprecated L_JS (19) exactly like the Delphi InitLists.
- (void)initLangList {
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];

    [_langPopup addItemWithTitle:@" "];              // represents "undefined"
    [ids addObject:@(C_NO_LANGUAGE)];

    // Collect (name,id), sort case-insensitively by name (Delphi used a sorted
    // TStringList), de-dup by name.
    std::vector<std::pair<std::string, int>> langs;
    for (int lt = 0; lt <= 93; ++lt) {               // L_TEXT(0) … L_SAS(93) range
        if (lt == 15 /*L_USER*/ || lt == 19 /*L_JS, deprecated*/) continue;
        std::string nm = languageName(lt);
        if (nm.empty()) continue;
        langs.emplace_back(nm, lt);
    }
    std::stable_sort(langs.begin(), langs.end(),
                     [](const std::pair<std::string,int> &a, const std::pair<std::string,int> &b) {
                         return toLower(a.first) < toLower(b.first);
                     });
    std::string lastLower;
    for (auto &p : langs) {
        std::string lo = toLower(p.first);
        if (lo == lastLower) continue;               // de-dup by name
        lastLower = lo;
        [_langPopup addItemWithTitle:[NSString stringWithUTF8String:p.first.c_str()]];
        [ids addObject:@(p.second)];
    }
    _langIds = ids;
    [_langPopup selectItemAtIndex:0];                // "undefined"
}

- (NSTextField *)label:(NSString *)s frame:(NSRect)f to:(NSView *)v {
    NSTextField *t = [NSTextField labelWithString:s];
    t.frame = f;
    [v addSubview:t];
    return t;
}

- (NSTableView *)scrollingTableInFrame:(NSRect)f to:(NSView *)v
                                 ident:(NSString *)ident multi:(BOOL)multi {
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:f];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    NSTableView *table = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:ident];
    col.width = f.size.width - 4;
    [table addTableColumn:col];
    table.headerView = nil;
    table.allowsMultipleSelection = multi;
    table.dataSource = self;
    table.delegate = self;
    scroll.documentView = table;
    [v addSubview:scroll];
    return table;
}

- (void)build {
    const CGFloat W = 480, H = 470;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"AutoCodepage";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    NSView *root = _window.contentView;

    const CGFloat listW = 205, listH = 200, topY = H - 20 - listH;
    const CGFloat leftX = 20, rightX = W - 20 - listW;

    // Column headers.
    [self label:@"File classes" frame:NSMakeRect(leftX, H - 18, listW, 16) to:root];
    [self label:@"Filename extensions" frame:NSMakeRect(rightX, H - 18, listW, 16) to:root];

    // The two list boxes.
    _groupsTable = [self scrollingTableInFrame:NSMakeRect(leftX, topY, listW, listH)
                                            to:root ident:@"group" multi:NO];
    _extTable    = [self scrollingTableInFrame:NSMakeRect(rightX, topY, listW, listH)
                                            to:root ident:@"ext" multi:YES];

    // ── left column: group +/Update/- buttons ──
    CGFloat btnY = topY - 34;
    _btnAddGroup = [NSButton buttonWithTitle:@"+" target:self action:@selector(addGroup:)];
    _btnAddGroup.frame = NSMakeRect(leftX, btnY, 40, 28);
    _btnAddGroup.toolTip = @"Add group";
    [root addSubview:_btnAddGroup];

    _btnUpdateGroup = [NSButton buttonWithTitle:@"Update" target:self action:@selector(updateGroup:)];
    _btnUpdateGroup.frame = NSMakeRect(leftX + 50, btnY, 80, 28);
    _btnUpdateGroup.toolTip = @"Update group";
    [root addSubview:_btnUpdateGroup];

    _btnDeleteGroup = [NSButton buttonWithTitle:@"-" target:self action:@selector(deleteGroup:)];
    _btnDeleteGroup.frame = NSMakeRect(leftX + listW - 40, btnY, 40, 28);
    _btnDeleteGroup.toolTip = @"Delete group";
    [root addSubview:_btnDeleteGroup];

    // ── right column: extension +/- buttons ──
    _btnAddExt = [NSButton buttonWithTitle:@"+" target:self action:@selector(addExtension:)];
    _btnAddExt.frame = NSMakeRect(rightX, btnY, 40, 28);
    _btnAddExt.toolTip = @"Add extension";
    [root addSubview:_btnAddExt];

    _btnDeleteExt = [NSButton buttonWithTitle:@"-" target:self action:@selector(deleteExtension:)];
    _btnDeleteExt.frame = NSMakeRect(rightX + listW - 40, btnY, 40, 28);
    _btnDeleteExt.toolTip = @"Delete extension";
    [root addSubview:_btnDeleteExt];

    // ── left column: Group name + Code page + Expected language ──
    CGFloat fieldY = btnY - 50;
    [self label:@"Group name" frame:NSMakeRect(leftX, fieldY + 22, listW, 16) to:root];
    _groupNameField = [[NSTextField alloc] initWithFrame:NSMakeRect(leftX, fieldY, listW, 22)];
    _groupNameField.delegate = (id)self;
    [root addSubview:_groupNameField];

    [self label:@"Code page to set" frame:NSMakeRect(leftX, fieldY - 28, listW, 16) to:root];
    _cpPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(leftX, fieldY - 52, listW, 24) pullsDown:NO];
    _cpPopup.target = self;
    _cpPopup.action = @selector(cpChanged:);
    [root addSubview:_cpPopup];
    [self initCpList];

    [self label:@"Expected language" frame:NSMakeRect(leftX, fieldY - 80, listW, 16) to:root];
    _langPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(leftX, fieldY - 104, listW, 24) pullsDown:NO];
    _langPopup.target = self;
    _langPopup.action = @selector(langChanged:);
    [root addSubview:_langPopup];
    [self initLangList];

    // ── right column: New filename extension(s) ──
    [self label:@"New filename extension(s)" frame:NSMakeRect(rightX, fieldY + 22, listW, 16) to:root];
    _extField = [[NSTextField alloc] initWithFrame:NSMakeRect(rightX, fieldY, listW, 22)];
    _extField.delegate = (id)self;
    _extField.toolTip = @"Separate multiple extensions by semicolon";
    [root addSubview:_extField];

    // ── Host-limitation note (this port cannot apply the encoding) ──
    NSTextField *note = [NSTextField wrappingLabelWithString:
        @"Note: this host has no plugin API to change a document's encoding yet, "
        @"so AutoCodepage detects the target encoding and tells you what it would "
        @"set — apply it via the Encoding menu."];
    note.frame = NSMakeRect(rightX, fieldY - 104, listW, 76);
    note.font = [NSFont systemFontOfSize:10];
    note.textColor = [NSColor secondaryLabelColor];
    [root addSubview:note];

    // ── Close ──
    NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(closeDialog:)];
    close.frame = NSMakeRect(W - 20 - 95, 16, 95, 30);
    close.keyEquivalent = @"\e";
    [root addSubview:close];

    // Initial state: select first class (Windows shows the first group).
    if (!g_settings.classes.empty())
        [_groupsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

// ── helpers bridging the data model to the controls ──
- (NSInteger)selectedGroupRow { return _groupsTable.selectedRow; }

- (void)refreshExtensionsForSelectedGroup {
    [_extTable reloadData];
    NSInteger g = [self selectedGroupRow];
    if (g >= 0 && g < (NSInteger)g_settings.classes.size() &&
        !g_settings.classes[g].extensions.empty())
        [_extTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
}

- (void)selectCpForIdm:(int)idm {
    NSInteger sel = -1;
    for (NSUInteger i = 0; i < _cpIdms.count; ++i)
        if (_cpIdms[i].intValue == idm) { sel = (NSInteger)i; break; }
    [_cpPopup selectItemAtIndex:sel];
}

- (void)selectLangForId:(int)lang {
    NSInteger sel = 0;   // default to "" (undefined)
    for (NSUInteger i = 0; i < _langIds.count; ++i)
        if (_langIds[i].intValue == lang) { sel = (NSInteger)i; break; }
    [_langPopup selectItemAtIndex:sel];
}

// Mirror of UpdateGUI: refresh name field + popups from the selected class and
// recompute button enablement. SkipControls excludes controls the caller already
// set (passed as string tokens "name"/"cp"/"lang").
- (void)updateGUISkipping:(NSArray<NSString *> *)skip {
    if (_inUpdateGUI) return;
    _inUpdateGUI = YES;

    NSInteger g = [self selectedGroupRow];
    BOOL hasGroup = (g >= 0 && g < (NSInteger)g_settings.classes.size());

    if (![skip containsObject:@"name"] && hasGroup)
        _groupNameField.stringValue = [NSString stringWithUTF8String:g_settings.classes[g].name.c_str()];
    if (![skip containsObject:@"cp"] && hasGroup)
        [self selectCpForIdm:g_settings.classes[g].codePage];
    if (![skip containsObject:@"lang"] && hasGroup)
        [self selectLangForId:g_settings.classes[g].language];

    std::string nameText = trim(_groupNameField.stringValue.UTF8String);
    BOOL nameNonEmpty = !nameText.empty();
    BOOL cpChosen     = (_cpPopup.indexOfSelectedItem >= 0);
    std::string selName = hasGroup ? g_settings.classes[g].name : std::string();

    _btnAddGroup.enabled    = nameNonEmpty && cpChosen &&
                              (!hasGroup || !iEquals(nameText, selName));
    _btnDeleteGroup.enabled = hasGroup;
    _btnUpdateGroup.enabled = hasGroup && nameNonEmpty && cpChosen;
    _btnAddExt.enabled      = !trim(_extField.stringValue.UTF8String).empty() && hasGroup;
    _btnDeleteExt.enabled   = (_extTable.selectedRow >= 0);

    _inUpdateGUI = NO;
}

- (int)selectedCpIdm {
    NSInteger i = _cpPopup.indexOfSelectedItem;
    if (i < 0 || i >= (NSInteger)_cpIdms.count) return IDM_FORMAT_ANSI;
    int idm = _cpIdms[(NSUInteger)i].intValue;
    return (idm == C_GROUP_HDR) ? IDM_FORMAT_ANSI : idm;   // headers aren't selectable anyway
}

- (int)selectedLangId {
    NSInteger i = _langPopup.indexOfSelectedItem;
    if (i < 0 || i >= (NSInteger)_langIds.count) return C_NO_LANGUAGE;
    return _langIds[(NSUInteger)i].intValue;
}

// Reselect a class by name after the list is re-sorted, and reload the table.
- (void)reloadGroupsSelecting:(const std::string &)name {
    [_groupsTable reloadData];
    int idx = findClassIndex(name);
    if (idx >= 0)
        [_groupsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:idx] byExtendingSelection:NO];
}

// ── button actions (mirror dialog_TfrmSettings.pas handlers) ──
- (void)addGroup:(id)sender {
    if (!g_settings.valid) return;
    std::string name = trim(_groupNameField.stringValue.UTF8String);
    if (name.empty()) return;
    if (findClassIndex(name) == -1) {           // only if not already present
        addFileClass(name, [self selectedCpIdm], [self selectedLangId]);
        saveSettings();
        [self reloadGroupsSelecting:name];
    }
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

- (void)updateGroup:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;
    std::string oldName = g_settings.classes[g].name;
    std::string newName = trim(_groupNameField.stringValue.UTF8String);
    if (newName.empty()) return;
    // Allow if the name is unchanged or no other class already uses it.
    int collide = findClassIndex(newName);
    if (iEquals(oldName, newName) || collide == -1 || collide == (int)g) {
        updateFileClass(oldName, newName, [self selectedCpIdm], [self selectedLangId]);
        saveSettings();
        [self reloadGroupsSelecting:newName];
    }
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

- (void)deleteGroup:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;
    deleteFileClass(g_settings.classes[g].name);
    saveSettings();

    [_groupsTable reloadData];
    _groupNameField.stringValue = @"";
    [_cpPopup selectItemAtIndex:-1];
    [_langPopup selectItemAtIndex:0];
    if (!g_settings.classes.empty())
        [_groupsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self refreshExtensionsForSelectedGroup];
    [self updateGUISkipping:@[]];
}

- (void)addExtension:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;

    // Start from the class's current list, add the validated new ones.
    std::vector<std::string> list = g_settings.classes[g].extensions;
    std::string firstAdded;

    NSString *text = _extField.stringValue;
    for (NSString *piece in [text componentsSeparatedByString:@";"]) {
        std::string raw = trim(piece.UTF8String);
        if (raw.empty()) continue;
        // Validate filename chars (mirror TPath.IsValidFileNameChar — reject path
        // separators and the reserved Windows set).
        bool ok = true;
        for (char c : raw) {
            if (c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' ||
                c == '"' || c == '<' || c == '>' || c == '|' || (unsigned char)c < 0x20) {
                ok = false; break;
            }
        }
        if (!ok) continue;
        // ".X" with any embedded dots removed, exactly like the Delphi version.
        std::string noDots;
        for (char c : raw) if (c != '.') noDots += c;
        if (noDots.empty()) continue;
        std::string ext = "." + noDots;
        if (firstAdded.empty()) firstAdded = ext;
        list.push_back(ext);
    }

    setExtensions(g_settings.classes[g].name, list);
    saveSettings();
    _extField.stringValue = @"";
    [_extTable reloadData];

    // Select the first newly-added extension (mirrors the Delphi selection).
    if (!firstAdded.empty()) {
        for (size_t i = 0; i < g_settings.classes[g].extensions.size(); ++i)
            if (iEquals(g_settings.classes[g].extensions[i], firstAdded)) {
                [_extTable selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
                break;
            }
    }
    [self updateGUISkipping:@[]];
}

- (void)deleteExtension:(id)sender {
    if (!g_settings.valid) return;
    NSInteger g = [self selectedGroupRow];
    if (g < 0 || g >= (NSInteger)g_settings.classes.size()) return;

    NSIndexSet *sel = _extTable.selectedRowIndexes;
    std::vector<std::string> &exts = g_settings.classes[g].extensions;
    std::vector<std::string> remaining;
    for (size_t i = 0; i < exts.size(); ++i)
        if (![sel containsIndex:i]) remaining.push_back(exts[i]);

    setExtensions(g_settings.classes[g].name, remaining);
    saveSettings();
    _extField.stringValue = @"";
    [_extTable reloadData];
    if (!g_settings.classes[g].extensions.empty())
        [_extTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [self updateGUISkipping:@[]];
}

- (void)cpChanged:(id)sender   { [self updateGUISkipping:@[@"name", @"cp", @"lang"]]; }
- (void)langChanged:(id)sender { [self updateGUISkipping:@[@"name", @"cp", @"lang"]]; }
- (void)closeDialog:(id)sender { [_window close]; }

// ── NSControl/text + table delegates ──
- (void)controlTextDidChange:(NSNotification *)n {
    if (n.object == _groupNameField || n.object == _extField)
        [self updateGUISkipping:@[@"name", @"cp", @"lang"]];
}

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    if (n.object == _groupsTable) {
        [self refreshExtensionsForSelectedGroup];
        [self updateGUISkipping:@[]];
    } else if (n.object == _extTable) {
        [self updateGUISkipping:@[]];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    if (tableView == _groupsTable) return (NSInteger)g_settings.classes.size();
    NSInteger g = [self selectedGroupRow];
    if (g >= 0 && g < (NSInteger)g_settings.classes.size())
        return (NSInteger)g_settings.classes[g].extensions.size();
    return 0;
}

- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    if (tableView == _groupsTable) {
        if (row >= 0 && row < (NSInteger)g_settings.classes.size())
            return [NSString stringWithUTF8String:g_settings.classes[row].name.c_str()];
        return @"";
    }
    NSInteger g = [self selectedGroupRow];
    if (g >= 0 && g < (NSInteger)g_settings.classes.size() &&
        row >= 0 && row < (NSInteger)g_settings.classes[g].extensions.size())
        return [NSString stringWithUTF8String:g_settings.classes[g].extensions[row].c_str()];
    return @"";
}

- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

- (void)run {
    [self build];
    [_window center];
    [NSApp runModalForWindow:_window];
    [_window orderOut:nil];
}
@end

// ShowSettings (Main.pas): discard our settings object, run modal, then reload +
// re-apply to the active document.
static void showSettings() {
    @autoreleasepool {
        loadSettings();
        ACPSettingsController *c = [[ACPSettingsController alloc] init];
        [c run];
        loadSettings();
        updateCurBuffer();
    }
}

// =============================================================================
// About dialog (programmatic AppKit modal — replaces VCL TfrmAbout)
// =============================================================================
@interface ACPAboutHelper : NSObject
+ (instancetype)shared;
- (void)readInfos:(id)sender;
- (void)closeAbout:(id)sender;
@end

@implementation ACPAboutHelper
+ (instancetype)shared {
    static ACPAboutHelper *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[ACPAboutHelper alloc] init]; });
    return s;
}
// "Read some infos" → open the bundled doc in Nextpad++ (mirror
// Plugin.OpenFile(GetPluginDocDir + 'AutoCodepage.txt')). The doc ships in the
// plugin's resources/ folder (resolved relative to the dylib via dladdr).
- (void)readInfos:(id)sender {
    @autoreleasepool {
        Dl_info info;
        NSString *docPath = nil;
        if (dladdr((const void *)&PLUGIN_NAME, &info) && info.dli_fname) {
            NSString *dylib = [NSString stringWithUTF8String:info.dli_fname];
            NSString *dir = [dylib stringByDeletingLastPathComponent];
            docPath = [[dir stringByAppendingPathComponent:@"resources"]
                          stringByAppendingPathComponent:@"AutoCodepage.txt"];
        }
        if (docPath && [[NSFileManager defaultManager] fileExistsAtPath:docPath])
            nppData._sendMessage(nppData._nppHandle, NPPM_DOOPEN, 0, (intptr_t)docPath.UTF8String);
        [NSApp stopModal];
    }
}
- (void)closeAbout:(id)sender { [NSApp stopModal]; }
@end

static void showAbout() {
    @autoreleasepool {
        NSRect frame = NSMakeRect(0, 0, 440, 220);
        NSPanel *panel = [[NSPanel alloc]
            initWithContentRect:frame
                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                        backing:NSBackingStoreBuffered defer:NO];
        panel.title = @"About";
        [panel center];
        NSView *content = panel.contentView;

        // Header (mirror "Notepad++ %s Plugin v%d.%d.%d").
        NSTextField *header = [NSTextField labelWithString:@"Nextpad++ AutoCodepage Plugin v1.0.0"];
        header.font = [NSFont boldSystemFontOfSize:14];
        header.frame = NSMakeRect(20, 170, 400, 22);
        [content addSubview:header];

        // Info / copyright (mirror lblInfo = Plugin.GetCopyRight).
        NSTextField *info = [NSTextField wrappingLabelWithString:
            @"Automatically switches a document's character encoding based on "
            @"user-defined file classes (filename extensions + optional language).\n"
            @"© 2016-2024 Andreas Heim — macOS port."];
        info.frame = NSMakeRect(20, 116, 400, 50);
        info.editable = NO; info.bordered = NO; info.drawsBackground = NO;
        [content addSubview:info];

        // Host-limitation line, so the user understands the diagnostic behaviour.
        NSTextField *limit = [NSTextField wrappingLabelWithString:
            @"This host has no plugin API to set a document's encoding yet, so the "
            @"plugin detects and reports the target encoding instead of applying it. "
            @"Set it via the Encoding menu."];
        limit.frame = NSMakeRect(20, 70, 400, 44);
        limit.font = [NSFont systemFontOfSize:10];
        limit.textColor = [NSColor secondaryLabelColor];
        [content addSubview:limit];

        // "Read some infos" clickable link (mirror lblReadInfos → opens the doc).
        NSButton *read = [NSButton buttonWithTitle:@"Read some infos"
                                            target:[ACPAboutHelper shared]
                                            action:@selector(readInfos:)];
        read.bezelStyle = NSBezelStyleInline;
        read.bordered = NO;
        read.frame = NSMakeRect(16, 44, 400, 20);
        read.contentTintColor = [NSColor linkColor];
        [content addSubview:read];

        // OK.
        NSButton *ok = [NSButton buttonWithTitle:@"OK"
                                          target:[ACPAboutHelper shared]
                                          action:@selector(closeAbout:)];
        ok.frame = NSMakeRect(340, 12, 80, 30);
        ok.bezelStyle = NSBezelStyleRounded;
        ok.keyEquivalent = @"\r";
        [content addSubview:ok];

        [NSApp runModalForWindow:panel];
        [panel close];
    }
}

// ── plugin exports ───────────────────────────────────────────────────────────
extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    loadSettings();   // Windows loads on NPPN_READY; loading eagerly is harmless.

    memset(funcItem, 0, sizeof(funcItem));
    strncpy(funcItem[0]._itemName, "Settings", NPP_MENU_ITEM_SIZE - 1);
    funcItem[0]._pFunc  = showSettings;
    funcItem[0]._pShKey = nullptr;

    strncpy(funcItem[1]._itemName, "About", NPP_MENU_ITEM_SIZE - 1);
    funcItem[1]._pFunc  = showAbout;
    funcItem[1]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName() { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) { *nbF = nbFunc; return funcItem; }

// Event handling — direct map of the DoNppn* overrides in Main.pas.
extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    switch (n->nmhdr.code) {
        case NPPN_READY:                 // DoNppnReady
            loadSettings();
            updateCurBuffer();
            break;

        case NPPN_FILEBEFORELOAD:        // DoNppnFileBeforeLoad
            g_blockEvents = true;
            break;
        case NPPN_FILELOADFAILED:        // DoNppnFileLoadFailed
            g_blockEvents = false;
            break;
        case NPPN_FILEOPENED:            // DoNppnFileOpened
            g_blockEvents = false;
            break;
        case NPPN_FILEBEFORESAVE:        // DoNppnFileBeforeSave
            g_blockEvents = true;
            break;
        case NPPN_BEFORESHUTDOWN:        // DoNppnBeforeShutDown
            g_blockEvents = true;
            break;
        case NPPN_CANCELSHUTDOWN:        // DoNppnCancelShutDown
            g_blockEvents = false;
            break;

        case NPPN_BUFFERACTIVATED:       // DoNppnBufferActivated
            if (!g_blockEvents) checkBufferChanges();
            break;
        case NPPN_FILESAVED:             // DoNppnFileSaved
            g_blockEvents = false;
            checkBufferChanges();
            break;
        case NPPN_LANGCHANGED:           // DoNppnLangChanged
            if (!g_blockEvents) checkLangChanges();
            break;
        case NPPN_FILERENAMED:           // DoNppnFileRenamed
            if (!g_blockEvents) checkFileChanges();
            break;
        case NPPN_FILEBEFORECLOSE:       // DoNppnFileBeforeClose
            if (!g_blockEvents) removeCurrentBufferFromCatalog();
            break;

        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
