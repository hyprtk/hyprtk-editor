import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import "."
import "theme"
import "theme/util.js" as Util
import "components"

ApplicationWindow {
    id: win

    visible: true
    minimumWidth: 640
    minimumHeight: 420
    color: win.th.background

    readonly property var th: Bridge.palette
    readonly property var cfg: Bridge.config

    property var docs: []
    property var panes: ({})
    property string activeId: ""
    property int rev: 0
    property bool restoring: false
    property bool forceQuit: false
    property string pendingCloseId: ""
    property bool pendingQuit: false
    property var matches: []
    property int matchIndex: -1
    property var pendingOverwrite: null
    property string pendingReloadId: ""
    // Find state per document: {query, replacement, case, word, regex,
    // replaceMode, visible, matchIndex, matches}. The bar is one widget that
    // shows the active document's record, so switching tabs no longer leaks a
    // query into another file.
    property var find: ({})
    property bool findSyncing: false
    // Tab drag state (non-live reorder: the model is only touched on release,
    // because reordering a Repeater destroys the delegate holding the grab).
    property string dragTabId: ""
    property int dropIndex: -1
    property bool tabDragging: false
    // Dirty state is owned here, keyed by document id. QML hands the pane a
    // *copy* of the doc object, so the pane cannot mutate this map's source.
    property var dirty: ({})
    // Split view: the left host always shows primaryId, the right host shows
    // splitId ("" = no split). activeId is the *focused* document, so commands
    // (save, find, status, line ops) follow whichever pane has the caret.
    property string primaryId: ""
    property string splitId: ""
    property real splitRatio: 0.5
    // Re-entrancy guard for synchronised scrolling: writing contentY on the
    // other pane emits its own change, which must not bounce back.
    property bool syncingScroll: false

    title: win.rev >= 0 ? win.titleText() : ""

    Component {
        id: paneComponent
        EditorPane {}
    }

    // -- helpers ---------------------------------------------------------
    function bump() { rev += 1; }

    function docById(id) {
        for (var i = 0; i < docs.length; i++)
            if (docs[i].id === id)
                return docs[i];
        return null;
    }

    function docIndex(id) {
        for (var i = 0; i < docs.length; i++)
            if (docs[i].id === id)
                return i;
        return -1;
    }

    function activeDoc() { return docById(activeId); }
    function activePane() { return panes[activeId] || null; }

    // -- split view ------------------------------------------------------
    function isSplitVisible() {
        return win.splitId !== "" && win.splitId !== win.primaryId
            && !!win.panes[win.splitId] && !!win.docs.length;
    }

    function splitDocTitle() {
        var doc = win.docById(win.splitId);
        return doc ? (doc.title || "Untitled") : "";
    }

    function primaryDocTitle() {
        var doc = win.docById(win.primaryId);
        return doc ? (doc.title || "Untitled") : "";
    }

    // Keep primaryId pointing at an open document that is not the split one.
    function ensurePrimary() {
        if (win.primaryId && win.panes[win.primaryId]) {
            if (win.primaryId !== win.splitId)
                return;
        }
        var pick = "";
        for (var i = 0; i < win.docs.length; i++) {
            if (win.docs[i].id !== win.splitId) {
                pick = win.docs[i].id;
                break;
            }
        }
        if (!pick && win.docs.length > 0)
            pick = win.docs[0].id;
        win.primaryId = pick;
        // Only the split document is left: it cannot be in both hosts.
        if (win.splitId === win.primaryId)
            win.splitId = "";
    }

    // Move each pane to the host and visibility its slot implies. Panes not in
    // a slot stay parented to the left host but hidden (their undo history and
    // scroll survive).
    function placePanes() {
        win.ensurePrimary();
        var split = win.isSplitVisible();
        for (var id in win.panes) {
            var pane = win.panes[id];
            if (!pane)
                continue;
            var target = primaryPaneHost;
            var show = false;
            if (split && id === win.splitId) {
                target = splitPaneHost;
                show = true;
            } else if (id === win.primaryId) {
                target = primaryPaneHost;
                show = true;
            }
            if (pane.parent !== target)
                pane.parent = target;
            pane.visible = show;
        }
    }

    function nextDocId(id) {
        if (win.docs.length < 2)
            return "";
        var index = win.docIndex(id);
        for (var step = 1; step <= win.docs.length; step++) {
            var candidate = win.docs[(index + step) % win.docs.length].id;
            if (candidate !== id)
                return candidate;
        }
        return "";
    }

    function focusPane(which) {
        var id = which === 2 ? win.splitId : win.primaryId;
        if (!id || !win.panes[id])
            return;
        win.activeId = id;
        win.panes[id].focusEditor();
        win.bump();
        win.refreshFindForActive();
        win.scheduleSessionSave();
    }

    // Called when a pane's text area takes focus: that document becomes the
    // target for every command, keeping the split honest.
    function paneFocused(id) {
        if (!win.panes[id] || win.activeId === id)
            return;
        if (win.activeId && win.find[win.activeId])
            win.storeFindQuery();
        win.activeId = id;
        win.bump();
        win.refreshFindForActive();
        win.scheduleSessionSave();
    }

    function onPaneScrolled(id, y) {
        if (!win.cfg.split_sync_scroll || !win.isSplitVisible() || win.syncingScroll)
            return;
        var otherId = id === win.primaryId ? win.splitId : win.primaryId;
        if (!otherId || otherId === id)
            return;
        var other = win.panes[otherId];
        if (!other || !other.scroll)
            return;
        win.syncingScroll = true;
        var limit = Math.max(0, other.scroll.contentHeight - other.scroll.height);
        other.scroll.contentY = Math.min(Math.max(0, y), limit);
        syncGuard.restart();
    }

    function toggleSplit() {
        if (win.isSplitVisible())
            win.closeSplit();
        else
            win.openSplit();
    }

    function openSplit() {
        if (win.docs.length === 0 || win.isSplitVisible())
            return;
        if (!win.primaryId)
            win.primaryId = win.activeId || win.docs[0].id;
        var candidate = win.nextDocId(win.primaryId);
        if (!candidate) {
            // One document open: ask for the file to compare against.
            win.compareWithFile();
            return;
        }
        win.splitId = candidate;
        win.activeId = win.primaryId;
        win.placePanes();
        win.bump();
        win.scheduleSessionSave();
    }

    function closeSplit() {
        if (win.splitId === "")
            return;
        win.splitId = "";
        if (win.activeId !== win.primaryId)
            win.activeId = win.primaryId;
        win.placePanes();
        if (win.primaryId && win.panes[win.primaryId])
            win.panes[win.primaryId].focusEditor();
        win.bump();
        win.scheduleSessionSave();
        win.refreshFindForActive();
    }

    function swapPanes() {
        if (!win.isSplitVisible())
            return;
        var left = win.primaryId;
        win.primaryId = win.splitId;
        win.splitId = left;
        win.placePanes();
        win.bump();
        win.scheduleSessionSave();
    }

    // Load a file straight into the right-hand slot. With no split it opens
    // one against the current document; with a split it replaces the compared
    // file (the previous one stays open as a normal tab).
    function compareWithFile() {
        if (win.docs.length === 0) {
            toast.show("Open a document first", "info");
            return;
        }
        var files = Bridge.openDialog();
        if (!files || files.length === 0)
            return;
        var data = Bridge.load(files[0]);
        if (!data.ok) {
            toast.show(data.error || "Could not open " + files[0], "error");
            return;
        }
        var id = win.addDocument(data, false);
        if (!id)
            return;
        if (!win.primaryId)
            win.primaryId = win.activeId || win.docs[0].id;
        win.splitId = id;
        if (win.primaryId === win.splitId) {
            // One document lives in one pane, so the same file cannot sit on
            // both sides of the split.
            win.closeSplit();
            toast.show("That file is already open — pick another to compare", "info");
            return;
        }
        win.placePanes();
        win.bump();
        win.scheduleSessionSave();
    }

    function setDirty(id, value) {
        if (!id)
            return;
        var map = {};
        for (var key in win.dirty)
            map[key] = win.dirty[key];
        map[id] = value === true;
        win.dirty = map;
        win.rev += 1;
    }

    function isDirty(id) {
        return win.dirty[id] === true;
    }

    function tabLabel(doc) {
        return (doc.title || "Untitled") + (win.isDirty(doc.id) ? " ●" : "");
    }

    function cycleTab(step) {
        if (docs.length < 2)
            return;
        var index = win.docIndex(win.activeId);
        if (index < 0)
            index = 0;
        var next = (index + step + docs.length) % docs.length;
        win.activateTab(docs[next].id);
    }

    // -- tab strip -------------------------------------------------------
    // Insertion index for a pointer x measured in the tab row: past a tab's
    // midpoint means "after it", so dragging left and right feels symmetric.
    function indexAtX(row, x) {
        var count = win.docs.length;
        var position = 0;
        for (var i = 0; i < count; i++) {
            var child = row.children[i];
            if (!child)
                break;
            if (x < position + child.width / 2)
                return i;
            position += child.width + row.spacing;
        }
        return count;
    }

    function commitTabDrag() {
        var id = win.dragTabId;
        var target = win.dropIndex;
        win.cancelTabDrag();
        if (id && target >= 0)
            win.moveDocument(id, target);
    }

    function cancelTabDrag() {
        win.tabDragging = false;
        win.dragTabId = "";
        win.dropIndex = -1;
    }

    function moveDocument(id, target) {
        var from = win.docIndex(id);
        if (from < 0)
            return;
        var list = win.docs.slice();
        var item = list.splice(from, 1)[0];
        var to = from < target ? target - 1 : target;
        to = Math.max(0, Math.min(list.length, to));
        if (to === from)
            return;
        list.splice(to, 0, item);
        win.docs = list;
        win.bump();
        win.scheduleSessionSave();
    }

    function titleText() {
        var doc = activeDoc();
        if (!doc)
            return "Text Editor";
        return (win.isDirty(doc.id) ? "● " : "") + (doc.title || "Untitled") + " — Text Editor";
    }

    function info() {
        var doc = activeDoc();
        if (!doc)
            return { line: 0, col: 0, sel: 0, lines: 0, chars: 0, lang: "", enc: "", eol: "", size: 0, path: "", modified: false };
        var pane = panes[doc.id];
        return {
            line: pane ? pane.cursorLine + 1 : 0,
            col: pane ? pane.cursorColumn + 1 : 0,
            sel: pane ? pane.selectionLength : 0,
            lines: pane ? pane.lineCount : 0,
            chars: pane ? pane.charCount : 0,
            lang: doc.languageName || doc.language || "Plain Text",
            enc: Bridge.encodingLabel(doc.encoding),
            eol: (doc.eol || "lf").toUpperCase(),
            size: doc.size || 0,
            path: doc.path || "",
            modified: win.isDirty(doc.id)
        };
    }

    readonly property var status: win.rev >= 0 ? win.info() : ({})

    // -- documents -------------------------------------------------------
    function addDocument(data, activate) {
        if (!data)
            return "";
        if (!data.id)
            data.id = Bridge.newId();

        if (data.path) {
            for (var i = 0; i < docs.length; i++) {
                if (docs[i].path === data.path && data.path !== "") {
                    activateTab(docs[i].id);
                    return docs[i].id;
                }
            }
        }

        data.modified = data.modified === true;
        if (data.savedText === undefined)
            data.savedText = data.text || "";
        data.language = data.language || "text";
        data.languageName = data.languageName || "Plain Text";
        data.comment = Bridge.commentPrefix(data.language);
        data.cursor = data.cursor || 0;
        data.scroll = data.scroll || 0;

        docs = docs.concat([data]);
        // Assign doc *after* creation: initial properties go through QVariant
        // and hand the pane a copy, so dirty/title state would never reach the
        // tab strip. A direct JS assignment keeps the same object.
        var pane = paneComponent.createObject(primaryPaneHost);
        if (pane) {
            pane.doc = data;
            // Hidden until placePanes() decides its slot; otherwise every
            // restored document would paint on top of the previous one.
            pane.visible = false;
            // Dirty state lives in the document object: bump the revision so
            // the tab strip and title re-evaluate.
            pane.edited.connect(function () { win.bump(); });
            pane.dirtyChanged.connect(function (value) { win.setDirty(data.id, value); });
            // Commands follow the focused pane, and the other pane follows the
            // scroll when synchronised scrolling is on.
            pane.area.activeFocusChanged.connect(function () {
                if (pane.area.activeFocus)
                    win.paneFocused(data.id);
            });
            pane.scrolled.connect(function (y) { win.onPaneScrolled(data.id, y); });
            pane.initialize();
        }
        panes[data.id] = pane;
        if (data.modified === true)
            win.setDirty(data.id, true);
        if (activate !== false)
            activateTab(data.id);
        win.placePanes();
        win.bump();
        win.scheduleSessionSave();
        return data.id;
    }

    function activateTab(id) {
        if (!panes[id])
            return;
        // The bar always shows the *active* document's find record, so the
        // outgoing one is written back before the switch.
        if (win.activeId && win.activeId !== id && win.find[win.activeId]) {
            win.storeFindQuery();
            var outgoing = win.find[win.activeId];
            outgoing.matches = win.matches;
            outgoing.matchIndex = win.matchIndex;
        }

        // Selecting a tab puts that document in the left slot. If it was the
        // compared document, swap the two so the split keeps both slots full.
        if (win.splitId === id && win.primaryId !== id) {
            win.splitId = win.primaryId;
            win.primaryId = id;
        } else {
            win.primaryId = id;
        }
        activeId = id;
        win.placePanes();
        var pane = panes[id];
        pane.focusEditor();
        // Finish the switch (the pane is up, the title/status and the saved
        // session agree) *before* touching the find bar: the per-tab find
        // refresh calls back into the bridge, and a failure there must not
        // leave this tab half-activated — that is how an opened document ends
        // up invisible behind a stale welcome screen.
        win.bump();
        win.scheduleSessionSave();
        win.refreshFindForActive();
    }

    function closeTab(id) {
        var doc = docById(id);
        if (!doc)
            return;
        if (win.isDirty(id) && !doc.readonly) {
            win.pendingCloseId = id;
            closeConfirm.detail = doc.path ? doc.path : "Untitled document";
            closeConfirm.message = "Save your changes before closing?";
            closeConfirm.open();
            return;
        }
        doClose(id);
    }

    function doClose(id) {
        var pane = panes[id];
        var wasPrimary = win.primaryId === id;
        var wasActive = win.activeId === id;
        if (win.splitId === id)
            win.splitId = "";
        if (wasPrimary)
            win.primaryId = "";
        Bridge.clearDraft(id);
        Bridge.detach(id);
        if (pane)
            pane.destroy();
        delete panes[id];
        if (win.dirty[id] !== undefined) {
            var clean = {};
            for (var key in win.dirty)
                if (key !== id)
                    clean[key] = win.dirty[key];
            win.dirty = clean;
        }
        if (win.find[id] !== undefined) {
            var kept = {};
            for (var fkey in win.find)
                if (fkey !== id)
                    kept[fkey] = win.find[fkey];
            win.find = kept;
        }
        var index = docIndex(id);
        docs = docs.filter(function (item) { return item.id !== id; });
        // Refill the left slot with the nearest remaining tab that is not the
        // compared one, then keep activeId pointing at a live pane.
        if (!win.primaryId || !win.panes[win.primaryId]) {
            var pick = "";
            for (var step = 0; step < docs.length; step++) {
                var candidate = docs[(index + step) % docs.length];
                if (candidate && candidate.id !== win.splitId) {
                    pick = candidate.id;
                    break;
                }
            }
            if (!pick && docs.length > 0)
                pick = docs[0].id;
            win.primaryId = pick;
        }
        if (win.splitId === win.primaryId)
            win.splitId = "";
        if (wasActive || !win.activeId || !win.panes[win.activeId])
            win.activeId = win.primaryId;
        win.placePanes();
        win.bump();
        win.scheduleSessionSave();
    }

    function newDocument() {
        addDocument({
            id: Bridge.newId(),
            path: "",
            title: "Untitled",
            text: "",
            encoding: "utf-8",
            eol: "lf",
            bom: false,
            language: "text",
            languageName: "Plain Text",
            modified: false,
            readonly: false,
            size: 0,
            mtime: 0
        }, true);
    }

    function openPath(path) {
        if (!path)
            return;
        var data = Bridge.load(path);
        if (!data.ok) {
            toast.show(data.error || "Could not open " + path, "error");
            return;
        }
        win.addDocument(data, true);
    }

    function openFiles() {
        var files = Bridge.openDialog();
        for (var i = 0; i < files.length; i++)
            win.openPath(files[i]);
    }

    function saveDoc(id, saveAs, thenClose) {
        var doc = docById(id);
        var pane = panes[id];
        if (!doc || !pane)
            return false;

        var path = doc.path;
        if (saveAs || !path) {
            path = Bridge.saveDialog(path || (doc.title + ".txt"));
            if (!path)
                return false;
        }

        var result = Bridge.save(path, pane.area.text, doc.encoding || "utf-8",
                                 doc.eol || "lf", doc.bom === true, doc.mtime || 0);
        if (!result.ok) {
            if (result.stale) {
                win.pendingOverwrite = { id: id, path: path, thenClose: thenClose };
                overwriteConfirm.open();
                return false;
            }
            toast.show(result.error || "Save failed", "error");
            return false;
        }

        doc.path = path;
        doc.title = result.title || doc.title;
        doc.mtime = result.mtime || 0;
        doc.size = result.size || 0;
        doc.readonly = false;
        if (typeof result.text === "string")
            pane.applySavedText(result.text);
        doc.modified = false;
        win.setDirty(id, false);
        Bridge.setPath(id, path);
        Bridge.clearDraft(id);
        Bridge.addRecent(path);
        win.bump();
        win.scheduleSessionSave();
        toast.show("Saved " + doc.title, "ok");
        if (thenClose)
            win.doClose(id);
        return true;
    }

    function saveActive(saveAs) {
        if (activeId)
            saveDoc(activeId, saveAs, false);
    }

    function overwriteNow() {
        var item = win.pendingOverwrite;
        if (!item)
            return;
        var doc = docById(item.id);
        if (doc)
            doc.mtime = 0;
        win.pendingOverwrite = null;
        win.saveDoc(item.id, false, item.thenClose);
    }

    // -- session and drafts ---------------------------------------------
    function scheduleSessionSave() {
        if (!win.restoring)
            sessionTimer.restart();
    }

    function saveSession() {
        if (win.restoring)
            return;
        var list = [];
        for (var i = 0; i < docs.length; i++) {
            var doc = docs[i];
            var pane = panes[doc.id];
            list.push({
                id: doc.id,
                path: doc.path || "",
                cursor: pane ? pane.area.cursorPosition : 0,
                scroll: pane && pane.scroll ? pane.scroll.contentY : 0,
                language: doc.language || "text",
                encoding: doc.encoding || "utf-8"
            });
        }
        Bridge.saveSession({
            active: activeId,
            primary: primaryId,
            split: splitId,
            split_ratio: splitRatio,
            docs: list
        });
    }

    function autosaveDrafts() {
        var seconds = cfg.autosave_seconds || 0;
        if (seconds <= 0)
            return;
        for (var i = 0; i < docs.length; i++) {
            var doc = docs[i];
            var pane = panes[doc.id];
            if (win.isDirty(doc.id) && pane)
                Bridge.saveDraft(doc.id, doc.path || "", doc.title || "Untitled", pane.area.text);
        }
    }

    function restoreSession() {
        var session = Bridge.loadSession();
        if (!cfg.restore_session || !session.docs || session.docs.length === 0) {
            win.reportDrafts();
            return;
        }
        win.restoring = true;
        var lastActive = session.active || "";
        for (var i = 0; i < session.docs.length; i++) {
            var entry = session.docs[i];
            if (entry.path) {
                var data = Bridge.load(entry.path);
                if (!data.ok)
                    continue;
                data.id = entry.id || data.id;
                data.cursor = entry.cursor || 0;
                data.scroll = entry.scroll || 0;
                data.language = entry.language || data.language;
                data.languageName = Bridge.detect(entry.path, "").name;
                var draft = Bridge.loadDraft(data.id);
                if (draft && typeof draft.text === "string" && (draft.ts || 0) >= (data.mtime || 0)) {
                    data.savedText = data.text;
                    data.text = draft.text;
                    data.modified = true;
                }
                win.addDocument(data, false);
            } else {
                var draftOnly = Bridge.loadDraft(entry.id);
                if (!draftOnly || typeof draftOnly.text !== "string")
                    continue;
                win.addDocument({
                    id: entry.id,
                    path: "",
                    title: draftOnly.title || "Untitled",
                    text: draftOnly.text,
                    savedText: "",
                    encoding: "utf-8",
                    eol: "lf",
                    bom: false,
                    language: entry.language || "text",
                    languageName: "Plain Text",
                    modified: true,
                    readonly: false,
                    size: 0,
                    mtime: 0
                }, false);
            }
        }
        win.restoring = false;
        // Restore the slot layout from the session, then focus the document
        // that was focused. Ids that no longer exist fall back gracefully.
        var primary = (session.primary && panes[session.primary]) ? session.primary : "";
        var split = (session.split && panes[session.split]) ? session.split : "";
        if (!primary && panes[lastActive])
            primary = lastActive;
        if (!primary && docs.length > 0)
            primary = docs[0].id;
        if (split === primary)
            split = "";
        win.primaryId = primary;
        win.splitId = split;
        var ratio = session.split_ratio;
        win.splitRatio = (typeof ratio === "number" && ratio > 0.1 && ratio < 0.9) ? ratio : 0.5;
        win.activeId = panes[lastActive] ? lastActive : primary;
        win.placePanes();
        if (panes[win.activeId])
            panes[win.activeId].focusEditor();
        win.bump();
        win.refreshFindForActive();
        win.reportDrafts();
    }

    function reportDrafts() {
        var open = {};
        for (var i = 0; i < docs.length; i++)
            open[docs[i].id] = true;
        var list = Bridge.drafts;
        var extra = 0;
        for (var j = 0; j < list.length; j++)
            if (!open[list[j].id])
                extra++;
        if (extra > 0)
            toast.show(extra + " unsaved document(s) — Ctrl+K → Recover unsaved documents", "info");
    }

    function recoverDrafts() {
        var list = Bridge.drafts;
        var opened = 0;
        for (var i = 0; i < list.length; i++) {
            var entry = list[i];
            if (panes[entry.id])
                continue;
            var draft = Bridge.loadDraft(entry.id);
            if (!draft || typeof draft.text !== "string")
                continue;
            win.addDocument({
                id: entry.id,
                path: draft.path || "",
                title: draft.title || "Recovered",
                text: draft.text,
                savedText: "",
                encoding: "utf-8",
                eol: "lf",
                bom: false,
                language: "text",
                languageName: "Plain Text",
                modified: true,
                readonly: false,
                size: 0,
                mtime: 0
            }, opened === 0);
            opened++;
        }
        if (opened === 0)
            toast.show("Nothing to recover", "info");
        else
            toast.show("Recovered " + opened + " document(s)", "ok");
    }

    // -- search ----------------------------------------------------------
    // One widget, one record per document. Everything below reads and writes
    // through findRecord() so a query, its matches and the replace options
    // survive a tab switch instead of leaking into the next file.
    function findRecord(id) {
        if (!id)
            return {
                query: "", replacement: "", caseSensitive: false, wholeWord: false,
                regex: false, replaceMode: false, visible: false,
                matchIndex: -1, matches: []
            };
        var record = win.find[id];
        if (!record) {
            record = {
                query: "", replacement: "", caseSensitive: false, wholeWord: false,
                regex: false, replaceMode: false, visible: false,
                matchIndex: -1, matches: []
            };
            win.find[id] = record;
        }
        return record;
    }

    function loadFindIntoBar(id) {
        var record = win.findRecord(id);
        // Setting the field re-emits queryEdited; the guard stops that echo
        // from kicking a search and stealing the caret on a tab switch.
        win.findSyncing = true;
        findBar.query = record.query;
        findBar.replacement = record.replacement;
        findBar.caseSensitive = record.caseSensitive;
        findBar.wholeWord = record.wholeWord;
        findBar.regex = record.regex;
        findBar.replaceMode = record.replaceMode;
        findBar.matchCount = record.matches ? record.matches.length : 0;
        findBar.matchIndex = record.matchIndex;
        findBar.visible = record.visible && !!win.activePane();
        win.findSyncing = false;
    }

    function storeFindQuery() {
        if (!win.activeId)
            return;
        var record = win.findRecord(win.activeId);
        record.query = findBar.query;
        record.replacement = findBar.replacement;
        record.caseSensitive = findBar.caseSensitive;
        record.wholeWord = findBar.wholeWord;
        record.regex = findBar.regex;
        record.replaceMode = findBar.replaceMode;
        record.visible = findBar.visible;
    }

    // Called by activateTab: show this document's own search, or nothing.
    function refreshFindForActive() {
        win.matches = [];
        win.matchIndex = -1;
        var record = win.find[win.activeId];
        win.loadFindIntoBar(win.activeId);
        if (!record || !record.visible || !record.query) {
            if (win.activeId)
                Bridge.setSearch(win.activeId, []);
            var pane = win.activePane();
            if (pane)
                pane.refreshHighlight();
            return;
        }
        win.runSearch(false);
    }

    function openFind(replaceMode) {
        if (!activePane())
            return;
        var record = win.findRecord(win.activeId);
        record.visible = true;
        record.replaceMode = replaceMode;
        win.loadFindIntoBar(win.activeId);
        findBar.focusQuery();
        win.runSearch(false);
    }

    function closeFind() {
        var record = win.findRecord(win.activeId);
        record.visible = false;
        record.matches = [];
        record.matchIndex = -1;
        win.matches = [];
        win.matchIndex = -1;
        findBar.visible = false;
        findBar.matchCount = 0;
        findBar.matchIndex = -1;
        if (activeId)
            Bridge.setSearch(activeId, []);
        var pane = activePane();
        if (pane)
            pane.refreshHighlight();
    }

    function runSearch(selectFirst) {
        var pane = activePane();
        if (!pane)
            return;
        var record = win.findRecord(win.activeId);
        var query = findBar.query;
        win.storeFindQuery();
        if (!query) {
            win.matches = [];
            win.matchIndex = -1;
            findBar.matchCount = 0;
            findBar.matchIndex = -1;
            Bridge.setSearch(activeId, []);
            pane.refreshHighlight();
            return;
        }
        win.matches = Bridge.findAll(pane.area.text, query, findBar.caseSensitive,
                                     findBar.wholeWord, findBar.regex);
        // selectFirst === true means "the user is typing": jump to the first
        // match. A tab switch passes false and keeps the remembered position.
        var keep = record.matchIndex;
        if (win.matches.length === 0)
            win.matchIndex = -1;
        else if (selectFirst === true || keep < 0 || keep >= win.matches.length)
            win.matchIndex = 0;
        else
            win.matchIndex = keep;
        findBar.matchCount = win.matches.length;
        if (selectFirst !== false && win.matchIndex >= 0)
            win.selectMatch(win.matchIndex);
        win.applyMatchHighlight();
    }

    function applyMatchHighlight() {
        var ranges = [];
        for (var i = 0; i < win.matches.length; i++) {
            ranges.push({
                start: win.matches[i].start,
                length: win.matches[i].length,
                current: i === win.matchIndex
            });
        }
        Bridge.setSearch(activeId, ranges);
        findBar.matchIndex = win.matchIndex;
        var record = win.find[win.activeId];
        if (record) {
            record.matches = win.matches;
            record.matchIndex = win.matchIndex;
        }
        var pane = activePane();
        if (pane)
            pane.refreshHighlight();
    }

    function selectMatch(index) {
        var pane = activePane();
        if (!pane || win.matches.length === 0)
            return;
        win.matchIndex = ((index % win.matches.length) + win.matches.length) % win.matches.length;
        var match = win.matches[win.matchIndex];
        pane.selectRange(match.start, match.length);
        win.applyMatchHighlight();
    }

    function findStep(backwards) {
        if (!activePane())
            return;
        if (findBar.query !== "" && win.matches.length === 0)
            win.runSearch(true);
        if (win.matches.length === 0)
            return;
        win.selectMatch(win.matchIndex + (backwards ? -1 : 1));
    }

    function replaceOne() {
        var pane = activePane();
        if (!pane || win.matchIndex < 0 || win.matchIndex >= win.matches.length)
            return;
        var match = win.matches[win.matchIndex];
        pane.area.remove(match.start, match.length);
        pane.area.insert(match.start, findBar.replacement);
        win.runSearch(true);
    }

    function replaceAll() {
        var pane = activePane();
        if (!pane || findBar.query === "")
            return;
        var result = Bridge.replaceAll(pane.area.text, findBar.query, findBar.replacement,
                                       findBar.caseSensitive, findBar.wholeWord, findBar.regex);
        if (result.count > 0) {
            pane.area.text = result.text;
            toast.show("Replaced " + result.count + " occurrence(s)", "ok");
        } else {
            toast.show("No matches", "info");
        }
        win.runSearch(true);
    }

    function gotoLinePrompt() {
        linePrompt.open();
    }

    // -- editing ---------------------------------------------------------
    function lineAction(op) {
        var pane = activePane();
        if (!pane)
            return;
        pane.lineAction(op);
    }

    function setLanguage(alias, name) {
        var pane = activePane();
        if (!pane)
            return;
        pane.setLanguage(alias, name);
        win.bump();
    }

    function setEncoding(encoding) {
        var doc = activeDoc();
        if (!doc)
            return;
        doc.encoding = encoding;
        win.setDirty(doc.id, true);
        win.bump();
        toast.show("Will save as " + encoding.toUpperCase(), "info");
    }

    function setEol(eol) {
        var doc = activeDoc();
        if (!doc)
            return;
        doc.eol = eol;
        win.setDirty(doc.id, true);
        win.bump();
        toast.show("Line endings: " + eol.toUpperCase(), "info");
    }

    function zoom(delta) {
        var size = (cfg.font_size || 13) + delta;
        Bridge.updateSettings({ font_size: Math.max(9, Math.min(32, size)) });
    }

    // -- printing --------------------------------------------------------
    function exportPdf() {
        if (!activeId)
            return;
        var result = Bridge.exportPdf(activeId);
        if (result.cancelled)
            return;
        if (result.ok)
            toast.show("PDF written to " + result.path, "ok");
        else
            toast.show(result.error || "Export failed", "error");
    }

    function printDocument() {
        if (!activeId)
            return;
        var result = Bridge.printDoc(activeId);
        if (result.cancelled)
            return;
        if (result.ok)
            toast.show("Sent " + (result.title || "document") + " to the printer", "ok");
        else
            toast.show(result.error || "Printing failed", "error");
    }

    // -- quick open ------------------------------------------------------
    function quickOpenCandidates() {
        var doc = activeDoc();
        var list = Bridge.quickOpen(doc && doc.path ? doc.path : "");
        var seen = {};
        var out = [];
        // Open documents first: a buffer that is already open is more useful
        // than a duplicate recent row, and it also covers a path whose file
        // has since been deleted from disk.
        for (var i = 0; i < docs.length; i++) {
            if (!docs[i].path || seen[docs[i].path])
                continue;
            seen[docs[i].path] = true;
            out.push({
                path: docs[i].path,
                name: docs[i].title || docs[i].path,
                folder: "",
                source: "open"
            });
        }
        for (var j = 0; j < list.length; j++) {
            if (seen[list[j].path])
                continue;
            seen[list[j].path] = true;
            out.push(list[j]);
        }
        return out;
    }

    function openQuickOpen() {
        quickOpen.open(win.quickOpenCandidates());
    }

    function toggleQuickOpen() {
        if (quickOpen.visible)
            quickOpen.close();
        else
            win.openQuickOpen();
    }

    // -- command palette -------------------------------------------------
    function buildActions() {
        var doc = activeDoc();
        var pane = activePane();
        var actions = [];

        function add(label, hint, run, keywords) {
            actions.push({ label: label, hint: hint || "", run: run, keywords: keywords || "" });
        }

        add("New file", "Ctrl+N", function () { win.newDocument(); });
        add("Open file…", "Ctrl+O", function () { win.openFiles(); });
        add("Quick open…", "Ctrl+P", function () { win.openQuickOpen(); });
        add("Save", "Ctrl+S", function () { win.saveActive(false); });
        add("Save as…", "Ctrl+Shift+S", function () { win.saveActive(true); });
        add("Reload from disk", "", function () {
            if (doc && doc.path)
                win.reloadDoc(doc.id);
        });
        add("Close tab", "Ctrl+W", function () { if (activeId) win.closeTab(activeId); });
        add("Recover unsaved documents", "", function () { win.recoverDrafts(); });

        add("Split view — compare files", "Ctrl+\\", function () { win.toggleSplit(); });
        add("Compare with file…", "", function () { win.compareWithFile(); });
        add("Swap panes", "", function () { win.swapPanes(); });
        add("Close split", "", function () { win.closeSplit(); });
        add("Focus left pane", "Ctrl+1", function () { win.focusPane(1); });
        add("Focus right pane", "Ctrl+2", function () { win.focusPane(2); });
        add("Toggle synchronised scrolling", "", function () {
            Bridge.updateSettings({ split_sync_scroll: !cfg.split_sync_scroll });
        });

        add("Find", "Ctrl+F", function () { win.openFind(false); });
        add("Find and replace", "Ctrl+H", function () { win.openFind(true); });
        add("Find next", "F3", function () { win.findStep(false); });
        add("Find previous", "Shift+F3", function () { win.findStep(true); });
        add("Go to line…", "Ctrl+G", function () { win.gotoLinePrompt(); });

        add("Duplicate line", "Ctrl+Shift+D", function () { win.lineAction("duplicate"); });
        add("Move line up", "Alt+Up", function () { win.lineAction("moveUp"); });
        add("Move line down", "Alt+Down", function () { win.lineAction("moveDown"); });
        add("Delete line", "Ctrl+Shift+K", function () { win.lineAction("deleteLines"); });
        add("Toggle comment", "Ctrl+/", function () { win.lineAction("toggleComment"); });
        add("Sort lines", "", function () { win.lineAction("sortAsc"); });
        add("Sort lines descending", "", function () { win.lineAction("sortDesc"); });
        add("Remove duplicate lines", "", function () { win.lineAction("sortUnique"); });
        add("Trim trailing whitespace", "", function () { win.lineAction("trimTrailing"); });
        add("Join lines", "", function () { win.lineAction("joinLines"); });
        add("Uppercase selection", "", function () { win.lineAction("upper"); });
        add("Lowercase selection", "", function () { win.lineAction("lower"); });
        add("Indent", "Tab", function () { win.lineAction("indent"); });
        add("Outdent", "Shift+Tab", function () { win.lineAction("outdent"); });
        add("Convert indentation to spaces", "", function () { win.lineAction("toSpaces"); });
        add("Convert indentation to tabs", "", function () { win.lineAction("toTabs"); });

        add("Toggle word wrap", "Alt+Z", function () { Bridge.updateSettings({ wrap: !cfg.wrap }); });
        add("Toggle line numbers", "", function () { Bridge.updateSettings({ line_numbers: !cfg.line_numbers }); });
        add("Toggle minimap", "", function () { Bridge.updateSettings({ minimap: !cfg.minimap }); });
        add("Toggle git gutter", "", function () { Bridge.updateSettings({ git_gutter: !cfg.git_gutter }); });
        add("Toggle current-line highlight", "", function () { Bridge.updateSettings({ highlight_current_line: !cfg.highlight_current_line }); });
        add("Toggle bracket matching", "", function () { Bridge.updateSettings({ match_brackets: !cfg.match_brackets }); });
        add("Toggle syntax highlighting", "", function () { Bridge.updateSettings({ syntax: !cfg.syntax }); });
        add("Zoom in", "Ctrl+=", function () { win.zoom(1); });
        add("Zoom out", "Ctrl+-", function () { win.zoom(-1); });
        add("Reset zoom", "Ctrl+0", function () { Bridge.updateSettings({ font_size: 13 }); });

        var encodings = ["utf-8", "utf-16-le", "utf-16-be", "iso-8859-1", "cp1252"];
        function addEncoding(enc) {
            add("Encoding: " + Bridge.encodingLabel(enc), "", function () { win.setEncoding(enc); });
        }
        for (var i = 0; i < encodings.length; i++)
            addEncoding(encodings[i]);
        add("Line endings: LF", "", function () { win.setEol("lf"); });
        add("Line endings: CRLF", "", function () { win.setEol("crlf"); });
        add("Line endings: CR", "", function () { win.setEol("cr"); });

        var langs = Bridge.languages;
        function addLanguage(lang) {
            add("Language: " + lang.name, "", function () { win.setLanguage(lang.alias, lang.name); });
        }
        for (var j = 0; j < langs.length; j++)
            addLanguage(langs[j]);

        add("Open containing folder", "", function () {
            if (doc && doc.path)
                Bridge.openInFileManager(doc.path);
        });
        add("Open terminal here", "", function () {
            if (doc && doc.path)
                Bridge.openTerminal(doc.path);
        });
        add("Copy file path", "", function () {
            if (doc && doc.path)
                Bridge.copyToClipboard(doc.path);
        });
        add("Export as PDF…", "", function () { win.exportPdf(); });
        add("Print…", "", function () { win.printDocument(); });
        add("Preferences…", "Ctrl+,", function () { settingsDialog.open(); });
        add("About hyprtk-editor", "", function () {
            toast.show("hyprtk-editor " + Bridge.version + " — Qt " + Qt.application.version, "info");
        });

        return actions;
    }

    function openPalette() {
        palette.open(win.buildActions());
    }

    function openSettings() {
        settingsDialog.open();
    }

    function reloadDoc(id) {
        var doc = docById(id);
        var pane = panes[id];
        if (!doc || !pane || !doc.path)
            return;
        var data = Bridge.load(doc.path);
        if (!data.ok) {
            toast.show(data.error || "Reload failed", "error");
            return;
        }
        pane.applySavedText(data.text);
        doc.mtime = data.mtime;
        doc.size = data.size;
        doc.modified = false;
        win.setDirty(id, false);
        pane.doc.language = data.language;
        pane.doc.languageName = Bridge.detect(doc.path, "").name;
        pane.doc.comment = Bridge.commentPrefix(data.language);
        Bridge.setLanguage(id, data.language);
        Bridge.setPath(id, doc.path);
        Bridge.clearDraft(id);
        win.bump();
        toast.show("Reloaded " + doc.title, "ok");
    }

    // -- window state ----------------------------------------------------
    function anyModified() {
        for (var i = 0; i < docs.length; i++)
            if (win.isDirty(docs[i].id))
                return true;
        return false;
    }

    Component.onCompleted: {
        width = (cfg.window && cfg.window.width) || 1100;
        height = (cfg.window && cfg.window.height) || 720;
        var initial = Bridge.initialFiles;
        for (var i = 0; i < initial.length; i++)
            win.openPath(initial[i]);
        if (docs.length === 0)
            win.restoreSession();
        win.reportDrafts();
    }

    onClosing: function (close) {
        if (!win.forceQuit && win.anyModified()) {
            close.accepted = false;
            win.pendingQuit = true;
            quitConfirm.open();
            return;
        }
        win.autosaveDrafts();
        win.saveSession();
        Bridge.updateSettings({ window: { width: win.width, height: win.height } });
    }

    // -- layout ----------------------------------------------------------
    ColumnLayout {
        anchors.fill: parent
        spacing: 0

        // Tab strip
        Rectangle {
            Layout.fillWidth: true
            height: 40
            color: Util.alpha(win.th.surface, 0.72)
            visible: win.docs.length > 0

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 8
                anchors.rightMargin: 8
                spacing: 6

                Flickable {
                    Layout.fillWidth: true
                    height: 32
                    clip: true
                    contentWidth: tabsRow.implicitWidth
                    flickableDirection: Flickable.HorizontalFlick
                    boundsBehavior: Flickable.StopAtBounds

                    Row {
                        id: tabsRow
                        height: parent.height
                        spacing: 2

                        Repeater {
                            model: win.docs
                            delegate: Rectangle {
                                id: tab

                                // Drag state lives on the delegate: the row is
                                // never reordered mid-drag, so this instance
                                // keeps the mouse grab until release.
                                property bool dragArmed: false
                                property real dragStartX: 0
                                property real dragStartY: 0

                                width: Math.min(220, Math.max(110, tabLabel.implicitWidth + 46))
                                height: 32
                                radius: 7
                                opacity: win.tabDragging && modelData.id === win.dragTabId ? 0.55 : 1.0
                                color: modelData.id === win.activeId
                                    ? win.th.background
                                    : (tabMouse.containsMouse ? Util.alpha(win.th.surfaceAlt, 0.7) : "transparent")
                                border.width: modelData.id === win.activeId ? 1 : 0
                                border.color: Util.alpha(win.th.accent, 0.35)

                                Text {
                                    id: tabLabel
                                    anchors.left: parent.left
                                    anchors.leftMargin: 10
                                    anchors.verticalCenter: parent.verticalCenter
                                    width: parent.width - 44
                                    text: win.rev >= 0 ? win.tabLabel(modelData) : ""
                                    color: modelData.id === win.activeId ? win.th.foreground : win.th.muted
                                    font.pixelSize: 12
                                    elide: Text.ElideMiddle
                                }

                                // Insertion marker: a 2 px accent line between
                                // tabs, at the boundary the drop would land on.
                                Rectangle {
                                    width: 2
                                    height: parent.height - 6
                                    radius: 1
                                    anchors.verticalCenter: parent.verticalCenter
                                    x: -2
                                    color: win.th.accent
                                    visible: win.tabDragging && win.dropIndex === index
                                }
                                Rectangle {
                                    width: 2
                                    height: parent.height - 6
                                    radius: 1
                                    anchors.verticalCenter: parent.verticalCenter
                                    x: parent.width
                                    color: win.th.accent
                                    visible: win.tabDragging && index === win.docs.length - 1
                                        && win.dropIndex === win.docs.length
                                }

                                MouseArea {
                                    id: tabMouse
                                    anchors.fill: parent
                                    anchors.rightMargin: 24
                                    hoverEnabled: true
                                    cursorShape: Qt.PointingHandCursor
                                    acceptedButtons: Qt.LeftButton | Qt.MiddleButton

                                    onClicked: function (mouse) {
                                        if (mouse.button === Qt.MiddleButton)
                                            win.closeTab(modelData.id);
                                        else
                                            win.activateTab(modelData.id);
                                    }

                                    onPressed: function (mouse) {
                                        if (mouse.button !== Qt.LeftButton)
                                            return;
                                        tab.dragArmed = true;
                                        tab.dragStartX = mouse.x;
                                        tab.dragStartY = mouse.y;
                                    }

                                    onPositionChanged: function (mouse) {
                                        if (!pressed || !tab.dragArmed)
                                            return;
                                        if (!win.tabDragging
                                            && Math.abs(mouse.x - tab.dragStartX) < 8
                                            && Math.abs(mouse.y - tab.dragStartY) < 8)
                                            return;
                                        win.tabDragging = true;
                                        win.dragTabId = modelData.id;
                                        var point = tabMouse.mapToItem(tabsRow, mouse.x, mouse.y);
                                        win.dropIndex = win.indexAtX(tabsRow, point.x);
                                    }

                                    onReleased: {
                                        tab.dragArmed = false;
                                        if (win.tabDragging)
                                            win.commitTabDrag();
                                    }

                                    onCanceled: {
                                        tab.dragArmed = false;
                                        win.cancelTabDrag();
                                    }

                                    onWheel: function (wheel) {
                                        if (wheel.angleDelta.y > 0)
                                            win.cycleTab(-1);
                                        else if (wheel.angleDelta.y < 0)
                                            win.cycleTab(1);
                                    }
                                }

                                IconButton {
                                    anchors.right: parent.right
                                    anchors.rightMargin: 2
                                    anchors.verticalCenter: parent.verticalCenter
                                    glyph: Glyph.close
                                    size: 22
                                    visible: modelData.id === win.activeId || tabMouse.containsMouse
                                    onClicked: win.closeTab(modelData.id)
                                }
                            }
                        }

                        Rectangle {
                            width: 30
                            height: 30
                            radius: 6
                            color: plusMouse.containsMouse ? Util.alpha(win.th.accent2, 0.18) : "transparent"
                            Text {
                                anchors.centerIn: parent
                                text: Glyph.plus
                                color: win.th.muted
                                font.family: Glyph.family
                                font.pixelSize: 12
                            }
                            MouseArea {
                                id: plusMouse
                                anchors.fill: parent
                                hoverEnabled: true
                                cursorShape: Qt.PointingHandCursor
                                onClicked: win.newDocument()
                            }
                        }
                    }
                }

                FlatButton { text: "Save"; visible: win.docs.length > 0; onClicked: win.saveActive(false) }
                FlatButton { text: "Find"; visible: win.docs.length > 0; onClicked: win.openFind(false) }
                FlatButton { text: "Commands"; onClicked: win.openPalette() }
                IconButton { glyph: Glyph.settings; hint: "Preferences (Ctrl+,)"; onClicked: settingsDialog.open() }
            }
        }

        // Editor area — one host normally, two when the split view is on.
        Item {
            Layout.fillWidth: true
            Layout.fillHeight: true

            RowLayout {
                id: splitArea
                anchors.fill: parent
                spacing: 0

                Item {
                    id: editorHost
                    Layout.fillWidth: true
                    Layout.fillHeight: true
                    Layout.minimumWidth: 120

                    // Matching 26 px header, only while split, so both text
                    // areas start on the same line for an honest comparison.
                    Rectangle {
                        id: primaryHeader
                        visible: win.isSplitVisible()
                        anchors.top: parent.top
                        anchors.left: parent.left
                        anchors.right: parent.right
                        height: visible ? 26 : 0
                        color: Util.alpha(win.th.surface, 0.78)

                        Text {
                            anchors.left: parent.left
                            anchors.leftMargin: 10
                            anchors.right: parent.right
                            anchors.rightMargin: 10
                            anchors.verticalCenter: parent.verticalCenter
                            text: win.primaryDocTitle()
                            color: win.th.muted
                            font.pixelSize: 11
                            elide: Text.ElideMiddle
                        }
                    }

                    Item {
                        id: primaryPaneHost
                        anchors.top: primaryHeader.bottom
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                    }
                }

                // Draggable divider. A double-click recentres the split.
                Rectangle {
                    id: splitDivider
                    visible: win.isSplitVisible()
                    Layout.fillHeight: true
                    Layout.preferredWidth: visible ? 5 : 0
                    color: Util.alpha(win.th.border, 0.35)

                    Rectangle {
                        width: 1
                        height: parent.height
                        anchors.horizontalCenter: parent.horizontalCenter
                        color: Util.alpha(win.th.accent, divMouse.containsMouse ? 0.7 : 0.28)
                    }
                    MouseArea {
                        id: divMouse
                        anchors.fill: parent
                        hoverEnabled: true
                        cursorShape: Qt.SplitHCursor
                        onPositionChanged: function (mouse) {
                            if (!pressed)
                                return;
                            var total = Math.max(1, splitArea.width - 5);
                            var position = mapToItem(splitArea, mouse.x, 0).x;
                            win.splitRatio = Util.clamp(position / total, 0.2, 0.8);
                        }
                        onDoubleClicked: win.splitRatio = 0.5
                    }
                }

                Item {
                    id: splitHost
                    visible: win.isSplitVisible()
                    Layout.fillHeight: true
                    Layout.minimumWidth: visible ? 160 : 0
                    Layout.preferredWidth: visible
                        ? Math.max(160, Math.round((splitArea.width - 5) * (1 - win.splitRatio)))
                        : 0

                    Rectangle {
                        id: splitHeader
                        anchors.top: parent.top
                        anchors.left: parent.left
                        anchors.right: parent.right
                        height: 26
                        color: Util.alpha(win.th.surface, 0.78)

                        Text {
                            anchors.left: parent.left
                            anchors.leftMargin: 10
                            anchors.right: splitSync.left
                            anchors.rightMargin: 8
                            anchors.verticalCenter: parent.verticalCenter
                            text: win.splitDocTitle()
                            color: win.th.muted
                            font.pixelSize: 11
                            elide: Text.ElideMiddle
                        }

                        Text {
                            id: splitSync
                            anchors.right: splitSwap.left
                            anchors.rightMargin: 8
                            anchors.verticalCenter: parent.verticalCenter
                            text: "sync scroll"
                            color: win.cfg.split_sync_scroll ? win.th.accent : Util.alpha(win.th.muted, 0.75)
                            font.pixelSize: 10
                            MouseArea {
                                anchors.fill: parent
                                cursorShape: Qt.PointingHandCursor
                                onClicked: Bridge.updateSettings({ split_sync_scroll: !win.cfg.split_sync_scroll })
                            }
                        }

                        IconButton {
                            id: splitSwap
                            anchors.right: splitClose.left
                            anchors.verticalCenter: parent.verticalCenter
                            glyph: Glyph.arrowRight
                            hint: "Swap panes"
                            size: 22
                            onClicked: win.swapPanes()
                        }

                        IconButton {
                            id: splitClose
                            anchors.right: parent.right
                            anchors.rightMargin: 3
                            anchors.verticalCenter: parent.verticalCenter
                            glyph: Glyph.close
                            hint: "Close split"
                            size: 22
                            onClicked: win.closeSplit()
                        }
                    }

                    // Panes in the split slot are parented here, below the
                    // little header bar.
                    Item {
                        id: splitPaneHost
                        anchors.top: splitHeader.bottom
                        anchors.left: parent.left
                        anchors.right: parent.right
                        anchors.bottom: parent.bottom
                    }
                }
            }

            // The document count is the whole condition, so it stays a binding:
            // an imperative `visible = ...` here destroys it, and one missed
            // call leaves the welcome screen painted on top of a live document.
            Welcome {
                id: welcome
                anchors.fill: parent
                visible: win.docs.length === 0
                onNewRequested: win.newDocument()
                onOpenRequested: win.openFiles()
                onOpenPath: function (path) { win.openPath(path); }
                onRecoverRequested: win.recoverDrafts()
            }
        }

        // Status bar
        Rectangle {
            Layout.fillWidth: true
            height: 26
            color: Util.alpha(win.th.surface, 0.82)

            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 10
                anchors.rightMargin: 10
                spacing: 12

                Text {
                    Layout.fillWidth: true
                    text: win.status.path || "No document"
                    color: Util.alpha(win.th.muted, 0.9)
                    font.pixelSize: 10
                    elide: Text.ElideMiddle
                }

                Text {
                    visible: win.status.line > 0
                    text: "Ln " + win.status.line + ", Col " + win.status.col
                    color: win.th.muted
                    font.pixelSize: 10
                }
                Text {
                    visible: win.status.sel > 0
                    text: "Sel " + win.status.sel
                    color: win.th.accent2
                    font.pixelSize: 10
                }
                Text {
                    visible: win.status.line > 0
                    // Say when the colours are off rather than leaving the
                    // language name looking like a broken highlighter.
                    text: win.cfg.syntax === false ? win.status.lang + " · syntax off" : win.status.lang
                    color: win.cfg.syntax === false ? Util.alpha(win.th.muted, 0.9) : win.th.accent
                    font.pixelSize: 10
                }
                Text {
                    visible: win.status.line > 0
                    text: win.status.enc + " · " + win.status.eol
                    color: Util.alpha(win.th.muted, 0.85)
                    font.pixelSize: 10
                }
                Text {
                    visible: win.status.line > 0
                    text: win.status.lines + " lines"
                    color: Util.alpha(win.th.muted, 0.85)
                    font.pixelSize: 10
                }
                Text {
                    visible: win.isSplitVisible()
                    text: win.cfg.split_sync_scroll ? "split · synced" : "split"
                    color: Util.alpha(win.th.accent2, 0.85)
                    font.pixelSize: 10
                }
                Text {
                    visible: win.docs.length > 0
                    text: win.cfg.wrap ? "wrap" : "no wrap"
                    color: Util.alpha(win.th.muted, 0.7)
                    font.pixelSize: 10
                }
            }
        }
    }

    // -- overlays --------------------------------------------------------
    FindBar {
        id: findBar
        visible: false
        anchors.top: parent.top
        anchors.right: parent.right
        anchors.topMargin: 54
        anchors.rightMargin: 28
        onQueryEdited: {
            if (win.findSyncing)
                return;
            win.storeFindQuery();
            searchTimer.restart();
        }
        onNextRequested: win.findStep(false)
        onPreviousRequested: win.findStep(true)
        onReplaceOneRequested: win.replaceOne()
        onReplaceAllRequested: win.replaceAll()
        onClosed: win.closeFind()
    }

    QuickOpen {
        id: quickOpen
        anchors.fill: parent
        onChosen: function (path) { win.openPath(path); }
    }

    CommandPalette {
        id: palette
        anchors.fill: parent
    }

    SettingsDialog {
        id: settingsDialog
        anchors.fill: parent
    }

    ConfirmDialog {
        id: closeConfirm
        title: "Unsaved changes"
        acceptText: "Save"
        cancelText: "Cancel"
        onAccepted: win.saveDoc(win.pendingCloseId, false, true)
        onCancelled: win.pendingCloseId = ""
    }

    ConfirmDialog {
        id: overwriteConfirm
        title: "File changed on disk"
        message: "This file was modified by another program after you opened it."
        detail: "Saving now overwrites those changes."
        acceptText: "Overwrite"
        danger: true
        onAccepted: win.overwriteNow()
        onCancelled: win.pendingOverwrite = null
    }

    ConfirmDialog {
        id: reloadConfirm
        objectName: "reloadConfirm"
        title: "File changed on disk"
        message: "This file was modified by another program."
        detail: "Reload it and discard the buffer's current contents?"
        acceptText: "Reload"
        onAccepted: {
            if (win.pendingReloadId)
                win.reloadDoc(win.pendingReloadId);
            win.pendingReloadId = "";
        }
        onCancelled: win.pendingReloadId = ""
    }

    ConfirmDialog {
        id: quitConfirm
        title: "Quit with unsaved changes?"
        message: "Drafts are kept in the cache, so nothing is lost — but your tabs will not be restored as modified buffers."
        acceptText: "Quit"
        danger: true
        onAccepted: { win.forceQuit = true; win.close(); }
        onCancelled: win.pendingQuit = false
    }

    PromptDialog {
        id: linePrompt
        title: "Go to line"
        placeholder: "Line number"
        acceptText: "Go"
        onAccepted: function (text) {
            var number = parseInt(text, 10);
            var pane = win.activePane();
            if (pane && !isNaN(number))
                pane.gotoLine(number);
        }
    }

    Toast {
        id: toast
        anchors.horizontalCenter: parent.horizontalCenter
        anchors.bottom: parent.bottom
        anchors.bottomMargin: 44
    }

    DropArea {
        anchors.fill: parent
        onDropped: function (drop) {
            for (var i = 0; i < drop.urls.length; i++) {
                var url = drop.urls[i].toString();
                if (url.indexOf("file://") === 0)
                    win.openPath(decodeURIComponent(url.substring(7)));
            }
        }
    }

    Connections {
        target: Bridge
        function onFileChanged(path) {
            for (var i = 0; i < win.docs.length; i++) {
                var doc = win.docs[i];
                if (doc.path !== path)
                    continue;
                var current = Bridge.mtime(path);
                if (!current || Math.abs(current - (doc.mtime || 0)) < 0.001)
                    return;
                if (win.isDirty(doc.id)) {
                    toast.show("Changed on disk — save to overwrite, or Ctrl+K → Reload", "info");
                } else {
                    win.pendingReloadId = doc.id;
                    reloadConfirm.open();
                }
                return;
            }
        }
    }

    Timer {
        id: searchTimer
        interval: 140
        onTriggered: win.runSearch(true)
    }

    Timer {
        id: sessionTimer
        interval: 900
        onTriggered: win.saveSession()
    }

    // Clears the synchronised-scroll guard after the paired contentY write has
    // propagated (the write emits its own change synchronously).
    Timer {
        id: syncGuard
        interval: 0
        onTriggered: win.syncingScroll = false
    }

    Timer {
        id: autosaveTimer
        interval: Math.max(1000, (win.cfg.autosave_seconds || 0) * 1000)
        running: (win.cfg.autosave_seconds || 0) > 0
        repeat: true
        onTriggered: win.autosaveDrafts()
    }

    // -- shortcuts -------------------------------------------------------
    Shortcut { sequence: "Ctrl+N"; onActivated: win.newDocument() }
    Shortcut { sequence: "Ctrl+O"; onActivated: win.openFiles() }
    Shortcut { sequence: "Ctrl+S"; onActivated: win.saveActive(false) }
    Shortcut { sequence: "Ctrl+Shift+S"; onActivated: win.saveActive(true) }
    Shortcut { sequence: "Ctrl+W"; onActivated: { if (win.activeId) win.closeTab(win.activeId); } }
    Shortcut { sequence: "Ctrl+\\"; onActivated: win.toggleSplit() }
    Shortcut { sequence: "Ctrl+1"; onActivated: win.focusPane(1) }
    Shortcut { sequence: "Ctrl+2"; onActivated: win.focusPane(2) }
    Shortcut { sequence: "Ctrl+F"; onActivated: win.openFind(false) }
    Shortcut { sequence: "Ctrl+H"; onActivated: win.openFind(true) }
    Shortcut { sequence: "F3"; onActivated: win.findStep(false) }
    Shortcut { sequence: "Shift+F3"; onActivated: win.findStep(true) }
    Shortcut { sequence: "Ctrl+G"; onActivated: win.gotoLinePrompt() }
    Shortcut { sequence: "Ctrl+K"; onActivated: win.openPalette() }
    Shortcut { sequence: "Ctrl+Shift+P"; onActivated: win.openPalette() }
    Shortcut { sequence: "Ctrl+P"; onActivated: win.toggleQuickOpen() }
    Shortcut { sequence: "Ctrl+,"; onActivated: settingsDialog.open() }
    Shortcut { sequence: "Ctrl+Shift+D"; onActivated: win.lineAction("duplicate") }
    Shortcut { sequence: "Ctrl+Shift+K"; onActivated: win.lineAction("deleteLines") }
    Shortcut { sequence: "Ctrl+/"; onActivated: win.lineAction("toggleComment") }
    Shortcut { sequence: "Alt+Up"; onActivated: win.lineAction("moveUp") }
    Shortcut { sequence: "Alt+Down"; onActivated: win.lineAction("moveDown") }
    Shortcut { sequence: "Alt+Z"; onActivated: Bridge.updateSettings({ wrap: !win.cfg.wrap }) }
    Shortcut { sequence: "Ctrl+="; onActivated: win.zoom(1) }
    Shortcut { sequence: "Ctrl+-"; onActivated: win.zoom(-1) }
    Shortcut { sequence: "Ctrl+0"; onActivated: Bridge.updateSettings({ font_size: 13 }) }
    Shortcut { sequence: "Ctrl+Tab"; onActivated: win.cycleTab(1) }
    Shortcut { sequence: "Ctrl+Shift+Tab"; onActivated: win.cycleTab(-1) }
    Shortcut { sequence: "Esc"; enabled: findBar.visible; onActivated: win.closeFind() }
}
