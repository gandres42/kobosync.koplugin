local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Dispatcher = require("dispatcher")
local DocSettings = require("docsettings")
local DownloadMgr = require("ui/downloadmgr")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local http = require("socket.http")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local ltn12 = require("ltn12")
local rapidjson = require("rapidjson")
local socket = require("socket")
local socketutil = require("socketutil")
local time = require("ui/time")
local _ = require("kobosync_gettext")
local ffiUtil = require("ffi/util")
local T = ffiUtil.template

local Event = require("ui/event")

local KoboApi = require("kobosync_koboapi")
local ReadingState = require("kobosync_readingstate")
local StateStore = require("kobosync_statestore")
local SyncEngine = require("kobosync_syncengine")
local SyncIndicator = require("kobosync_syncindicator")
local Wire = require("kobosync_wire")

-- Ask before bulk downloads (first sync, or mass changes later).
local BULK_CONFIRM_THRESHOLD = 10

local KoboSync = WidgetContainer:extend{
    name = "kobosync",
    is_doc_only = false,
}

-- socketutil's LARGE_* pair (10s block) is too tight for /v1/library/sync: the
-- server builds the whole page before sending anything, which on a large
-- library takes over ten seconds of silence on the socket. LuaSec reports that
-- as "wantread" rather than a timeout, so the sync just fails.
local API_BLOCK_TIMEOUT = 30
local API_TOTAL_TIMEOUT = 120
-- The check that comes before every sync. A server that is up answers it at
-- once; one that is down or unreachable must not cost the minutes the timeouts
-- above allow for a slow page.
local PROBE_BLOCK_TIMEOUT = 5
local PROBE_TOTAL_TIMEOUT = 10

-- What runInSubprocessNonModal and Wire report when the trouble is on this
-- device rather than with the server; a sync says so instead of blaming the
-- server.
local LOCAL_FAILURES = {
    ["could not start a subprocess"] = true,
    ["no output from subprocess"] = true,
    ["malformed subprocess output"] = true,
}

-- LuaSocket/LuaSec surface timeouts as opaque codes; say what they mean.
local function describe_error(status)
    if status == socketutil.TIMEOUT_CODE
        or status == socketutil.SSL_HANDSHAKE_CODE
        or status == socketutil.SINK_TIMEOUT_CODE then
        return _("the server took too long to respond")
    end
    return tostring(status or "network error")
end

-- HTTP implementation injected into KoboApi (see koboapi.lua for the shape).
local function http_request(req)
    local pieces = {}
    local request = {
        url = req.url,
        method = req.method,
        headers = req.headers or {},
        sink = req.sink or ltn12.sink.table(pieces),
        -- nil keeps luasocket's default, which follows redirects.
        redirect = req.redirect,
    }
    if req.body then
        request.source = ltn12.source.string(req.body)
        request.headers["Content-Length"] = tostring(#req.body)
    end
    if req.sink then
        socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    elseif req.probe then
        socketutil:set_timeout(PROBE_BLOCK_TIMEOUT, PROBE_TOTAL_TIMEOUT)
    else
        socketutil:set_timeout(API_BLOCK_TIMEOUT, API_TOTAL_TIMEOUT)
    end
    local code, headers, status = socket.skip(1, http.request(request))
    socketutil:reset_timeout()
    if headers == nil or type(code) ~= "number" then
        logger.warn("KoboSync: network error:", status or code)
        return nil, describe_error(status or code)
    end
    return { code = code, headers = headers, body = table.concat(pieces) }
end

-- The sync at launch starts as soon as KOReader is up. Without a network it
-- looks again every so often rather than waiting a fixed delay: the wait that
-- matters is the network coming up, and how long that takes is not something a
-- constant can know. Declared above init, which reads these: a file-level local
-- is not in scope for a function defined earlier.
local STARTUP_SYNC_POLL_SECONDS = 10
-- Behind another sync it only has a few seconds to wait at most.
local STARTUP_SYNC_BUSY_RETRY_SECONDS = 1
-- Stop looking after this long; page turns send progress from then on.
local STARTUP_SYNC_GIVE_UP_SECONDS = 300

-- Seconds offered for the wait after the last page turn before the open book's
-- position is sent; 0 turns it off. Short enough that a position is not lost
-- to a book closed soon after, long enough that leafing through a chapter is
-- one upload rather than one per page.
local PAGE_SYNC_DELAYS = { 0, 3, 5, 10, 30, 60 }
local DEFAULT_PAGE_SYNC_DELAY = 5

-- After a page-turn sync fails, page turns stop trying for a while: with the
-- server out of reach (away from the home network, say) every settled page
-- would otherwise fork a request that waits out its timeout. The wait doubles
-- with each failure up to the cap, and any success resets it.
local PAGE_SYNC_BACKOFF_FIRST = 60
local PAGE_SYNC_BACKOFF_MAX = 1800

-- How long the launch sync's "Sync complete" stays in the corner.
local SYNC_COMPLETE_SECONDS = 3

-- KOReader builds a fresh plugin instance for the file manager and for every
-- book it opens, and drops the old one -- while a sync it started may still be
-- running, since syncs no longer cover the screen. So whatever a sync touches
-- lives here, not on an instance:
--   state             -- the one StateStore. Each instance loading its own
--                        copy let one save a stale snapshot over another's
--                        finished walk.
--   syncing           -- a manual sync is running
--   progress_syncing  -- a background progress sync is running
--   sync_cancelled    -- the user asked the manual sync to stop
--   backoff_until, backoff -- see PAGE_SYNC_BACKOFF_FIRST
--   indicator         -- the bottom-left SyncIndicator on screen, if any: one
--                        for every sync, so a manual sync and the launch sync
--                        never stack two in the corner
--   open              -- the book open in the reader, while it is one from
--                        the catalog: { plugin, uuid, file, checked, held }.
--                        A sync from any instance needs it to leave that
--                        book's position alone while the user is being asked
--                        about the server's (see considerServerProgress).
-- The launch sync runs once per launch, not once per book; `live` is the
-- instance on screen, for its wait for the network to hand over to.
local shared = {
    state = nil,
    syncing = false,
    progress_syncing = false,
    sync_cancelled = false,
    backoff_until = 0,
    backoff = 0,
    indicator = nil,
    open = nil,
}
local startup_sync_started = false
-- The launch sync is waiting to run. The sync a book starts as it opens leaves
-- the server to it meanwhile: it would only make the launch sync wait.
local launch_sync_pending = false
local live = nil

function KoboSync:init()
    live = self
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/kobosync.lua")
    self.server_url = self.settings:readSetting("server_url")
    self.download_dir = self.settings:readSetting("download_dir")
        or DataStorage:getDataDir() .. "/kobosync"
    self.download_mode = self.settings:readSetting("download_mode") or "auto"
    -- Seconds without a page turn before the open book's position is sent;
    -- 0 is off.
    self.page_sync_delay = tonumber(self.settings:readSetting("page_sync_delay"))
        or DEFAULT_PAGE_SYNC_DELAY
    -- Timed syncs and the upload on close were replaced by syncs after page
    -- turns. Their settings go with them, at the next save, so the file holds
    -- only what is still in effect.
    self.settings:delSetting("sync_interval")
    self.settings:delSetting("upload_on_close")
    self.sync_on_start = self.settings:isTrue("sync_on_start")
    -- Epoch of the last sync that reached the end of the catalog; nil until one has.
    self.last_sync = tonumber(self.settings:readSetting("last_sync"))
    self.image_url_template = self.settings:readSetting("image_url_template")
    -- "off" | "grid". A cover boxed by a list row stayed too small to be worth
    -- the fetch, so the list variant was dropped; anyone left on it, or on the
    -- boolean that preceded it, lands on the grid.
    local cover_mode = self.settings:readSetting("cover_mode")
    if cover_mode == "list" or (cover_mode == nil and self.settings:isTrue("show_covers")) then
        cover_mode = "grid"
    end
    self.cover_mode = cover_mode or "off"
    self.grid_cols = tonumber(self.settings:readSetting("grid_cols")) or 3
    self.cover_dir = DataStorage:getDataDir() .. "/cache/kobosync"
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.sync_on_start and not startup_sync_started then
        startup_sync_started = true
        self:syncWhenOnline()
    end
end

-- Runs the launch sync as soon as KOReader is up, or once the network is.
-- Nothing here brings Wi-Fi up; it only notices when it is there.
--
-- The first try is on the next tick rather than right here: a book opened at
-- launch finishes opening first, so the sync can check it. Whether the device
-- is online is the cheap isConnected, not isOnline, whose DNS lookup would hold
-- up the UI thread while KOReader starts; the sync's own ping, in a subprocess,
-- finds out within seconds whether the server answers.
function KoboSync:syncWhenOnline()
    launch_sync_pending = true
    local waited = 0
    local function attempt()
        local wait = STARTUP_SYNC_POLL_SECONDS
        -- Whichever instance is on screen now does the sync: opening a book
        -- while this waits replaces the instance that started it.
        local plugin = live
        if plugin then
            -- Re-read the settings each time: the sync may have been turned
            -- off, or the server forgotten, while this was waiting.
            if not plugin.sync_on_start or not plugin.server_url then
                launch_sync_pending = false
                return
            end
            if NetworkMgr:isConnected() then
                -- A sync already running makes this one wait its turn rather
                -- than be dropped.
                if plugin:runProgressSync(true) then
                    launch_sync_pending = false
                    return
                end
                wait = STARTUP_SYNC_BUSY_RETRY_SECONDS
            end
        end
        waited = waited + wait
        if waited < STARTUP_SYNC_GIVE_UP_SECONDS then
            UIManager:scheduleIn(wait, attempt)
        else
            logger.info("KoboSync: launch sync: no network, given up")
            launch_sync_pending = false
        end
    end
    UIManager:nextTick(attempt)
end

-- Runs a reading progress sync in the background: at launch, when a book
-- opens, or once page turns have settled. None of them touches the catalog or
-- starts downloads; that stays with the sync the user starts.
--
-- One that is not the launch sync is silent whatever happens -- it comes round
-- every few pages and must never put a message in front of the book. The one
-- at launch shows that it is running in the corner, then that it finished,
-- and puts up a message only when it fails. Either may still offer the jump
-- to a newer server position for the open book: that question used to be
-- asked as the book opened, from what the last full sync knew, and is now
-- asked once the server has actually been asked.
--
-- Returns false when another sync was already running and nothing started.
function KoboSync:runProgressSync(startup)
    if shared.syncing or shared.progress_syncing then
        if not startup then
            -- Something else is talking to the server; this one waits its
            -- turn rather than losing the position.
            self:schedulePageSync()
        end
        return false
    end
    shared.progress_syncing = true
    Trapper:wrap(function()
        local indicator = startup and self:showSyncIndicator(_("Syncing with Kobo…"))
        -- `result` is whether it went through, or the error it raised.
        local ok, result = pcall(function() return self:syncProgress(startup) end)
        shared.progress_syncing = false
        if indicator then
            -- Left alone if a manual sync has put up its own meanwhile.
            if ok and result and shared.indicator == indicator then
                self:showSyncIndicator(_("Sync complete"), SYNC_COMPLETE_SECONDS)
            else
                self:hideSyncIndicator(indicator)
            end
        end
        if not ok then
            logger.warn("KoboSync: progress sync failed:", result)
            if startup then
                UIManager:show(InfoMessage:new{
                    text = T(_("Kobo Sync failed: %1"), tostring(result)),
                })
            end
        end
    end)
    return true
end

-- Whose position is on the server? A device that knows only its own clock
-- cannot tell from timestamps: calibre-web stamps a state with its own clock
-- when it arrives, so this device's upload looks newer than when it was read.
-- So each catalog book keeps, as server percentages:
--   ack_percent   -- the server position this device last acknowledged:
--                    sent, jumped to, chosen to stay away from, or found the
--                    reader already at.
--   sent_percent  -- the last one it tried to send. A reply can be lost after
--                    the server has stored the position; it is still ours.
--   left_percent  -- where this device's own reader was at that moment (a
--                    jump lands on a whole page, short of where it aimed). A
--                    sidecar still there means nothing was read here since,
--                    however new the file: KOReader rewrites it on every
--                    close.
-- A server still at a position known here has not been moved by anyone else;
-- one elsewhere has. Pulls and the progress a download is seeded with do not
-- count: they write the sidecar, but the reader still opens wherever it was.
--
-- Percentages here are the server's, 0 to 100. Closer than this is the same
-- place.
local SAME_PLACE = 0.05

-- calibre-web leaves ProgressPercent out at 0, so a state without one is at
-- the start, not silent about where it is.
local function server_percent(server_state)
    if type(server_state) ~= "table" then return nil end
    local bookmark = server_state.CurrentBookmark
    return type(bookmark) == "table" and tonumber(bookmark.ProgressPercent) or 0
end

local function same_place(a, b)
    return a ~= nil and b ~= nil and math.abs(a - b) < SAME_PLACE
end

local function moved_elsewhere(book, server_state)
    local percent = server_percent(server_state)
    if not percent then return false end
    return not (book and (same_place(percent, book.ack_percent)
        or same_place(percent, book.sent_percent)))
end

-- Whether a position this device holds is just where it already was when it
-- last acknowledged the server -- nothing read here since.
local function unread_since_ack(book, percent)
    return book ~= nil and same_place(percent, book.left_percent)
end

-- Page turns stop contacting the server for a while after it could not be
-- reached, longer each time; reaching it lifts that. A server that answers
-- but refuses one queued state (a 4xx) is reachable: holding every other
-- book's progress back for it would help nothing.
local function note_progress_sync(reachable)
    if reachable then
        shared.backoff = 0
        shared.backoff_until = 0
    else
        shared.backoff = shared.backoff == 0 and PAGE_SYNC_BACKOFF_FIRST
            or math.min(shared.backoff * 2, PAGE_SYNC_BACKOFF_MAX)
        shared.backoff_until = os.time() + shared.backoff
    end
end

local function is_refusal(err)
    return type(err) == "string" and err:match("^HTTP 4") ~= nil
end

local function is_auth_refusal(err)
    return err == "HTTP 401" or err == "HTTP 403"
end

-- Returns true when a launch sync went through without a problem to report.
function KoboSync:syncProgress(startup)
    local state = self:getState()
    local api = self:getApi()
    local up, down_err = api:ping()
    if not up then
        logger.info("KoboSync: server unreachable:", down_err)
        note_progress_sync(false)
        if startup then
            self:showServerUnreachable(down_err)
        end
        return
    end
    -- The ping is answered without the token, so at launch one request that
    -- needs it says whether the server will still take this device's
    -- progress: a token regenerated on the server gets a 401 from here on.
    -- Each book's server state is asked for at most once per run.
    local run = { fresh = false, fetched = {} }
    if startup then
        local auth_err = self:checkToken(state, api, run)
        if auth_err then
            UIManager:show(InfoMessage:new{ text = T(_("Kobo Sync failed: %1"), auth_err) })
            return
        end
    end
    local open_err = self:checkOpenBook(state, api, run)
    local pushed, pulled, failed, fail_err
    if startup then
        pushed, pulled, failed, fail_err = self:applyReadingStates(state, api, run)
    else
        pulled = 0
        pushed, failed, fail_err = self:flushPendingStates(state, api, run)
    end
    state:save()
    logger.dbg("KoboSync: progress sync:", pushed, "sent,", pulled, "received,", failed, "failed")
    if failed > 0 then
        -- Still queued, so the next sync tries again.
        logger.warn("KoboSync: reading progress not sent:", fail_err)
    end
    -- An unanswered check of the open book keeps its position back, so it is
    -- retried after the usual wait whatever the reason; a refused upload of
    -- some other book is not.
    note_progress_sync(not open_err and not (failed > 0 and not is_refusal(fail_err)))
    if not startup then
        return
    end
    if open_err then
        UIManager:show(InfoMessage:new{ text = T(_("Kobo Sync failed: %1"), open_err) })
    elseif failed > 0 then
        UIManager:show(InfoMessage:new{
            text = T(_("Kobo Sync: could not send reading progress: %1"), fail_err or _("unknown error")),
        })
    else
        logger.info("KoboSync: launch sync:", pushed, "sent,", pulled, "received")
        return true
    end
end

function KoboSync:showServerUnreachable(err)
    if LOCAL_FAILURES[err] then
        -- Nothing to do with the server: the request never left the device.
        UIManager:show(InfoMessage:new{ text = T(_("Kobo Sync failed: %1"), err) })
        return
    end
    UIManager:show(InfoMessage:new{
        text = T(_("Kobo Sync: cannot reach the server.\n%1\n\n"
            .. "Check that it is running and that this device can reach it."),
            err or _("unknown error")),
    })
end

-- The open book's catalog uuid, or nil when no book is open or it is not one
-- from the server.
function KoboSync:openBookUuid(state)
    local file = self.ui and self.ui.document and self.ui.document.file
    if not file then return nil end
    return self:uuidForPath(state or self:getState(), file)
end

-- Brings one book's server state into the catalog, unless the run says the
-- catalog is fresh (a full walk has just run) or this run already asked.
-- `run` = { fresh = bool, fetched = {} }. Returns an error message for a
-- failure, and whether the server does not know the book at all: a 404, or
-- the redirect to Kobo's store calibre-web gives a book it does not have.
-- A known book with no state yet is neither.
function KoboSync:fetchServerState(state, api, uuid, run)
    if run.fresh then return nil, false end
    local seen = run.fetched[uuid]
    if seen then return seen.err, seen.unknown end
    local response, err = api:get_state(uuid)
    local server_state = ReadingState.from_state_response(response)
    local unknown = false
    if server_state then
        state:upsert_book(uuid, { server_state = server_state })
        err = nil
    elseif err == "HTTP 404" or (err and err:match("^HTTP 3")) then
        unknown, err = true, nil
    elseif err then
        logger.info("KoboSync: could not fetch the reading state of", uuid, err)
    end
    run.fetched[uuid] = { err = err, unknown = unknown }
    return err, unknown
end

-- Asks for one book's state, for the 401 or 403 that a refused token gets;
-- any other outcome is left to the rest of the sync. Returns that refusal.
function KoboSync:checkToken(state, api, run)
    local uuid = shared.open and shared.open.uuid
    if not uuid then
        local books = state:list_books()
        uuid = books[1] and books[1].uuid
    end
    if not uuid then return nil end
    local err = self:fetchServerState(state, api, uuid, run)
    if is_auth_refusal(err) then
        return err
    end
    return nil
end

-- Looks at what the server has for the open book, and lets the user choose
-- if another device has read on. Done once a book opens, whether or not
-- anything is queued, so the question comes while it still matters; and
-- again after every full walk, which may have brought news. Returns an error
-- message when the server could not be asked.
function KoboSync:checkOpenBook(state, api, run)
    local open = shared.open
    if not open then return nil end
    if open.checked and not run.fresh then return nil end
    local err = self:fetchServerState(state, api, open.uuid, run)
    if err then return err end
    open.checked = true
    open.plugin:considerServerProgress()
    return nil
end

-- Page turns -------------------------------------------------------------

-- The book's position as a fraction, or nil when the reader cannot say yet
-- (a document still opening).
function KoboSync:currentPercent()
    local ui = self.ui
    if not (ui and ui.document) then return nil end
    local ok, percent = pcall(function()
        if ui.document.info and ui.document.info.has_pages then
            return ui.paging:getLastPercent()
        end
        return ui.rolling:getLastPercent()
    end)
    if not ok or type(percent) ~= "number" or percent ~= percent then
        return nil
    end
    return math.max(0, math.min(1, percent))
end

-- Positions are compared at the precision the server stores (hundredths of a
-- percent), so scrolling a few pixels is not a move worth sending.
local function position_key(percent)
    return percent and math.floor(percent * 10000 + 0.5)
end

-- Queues the open book's position for the server when it has moved since it
-- was last queued. Nothing here touches the network, or the disk: the queue
-- is written by the sync that sends it, or when the book closes, rather than
-- rewriting the whole catalog file after every few pages. Returns true when a
-- position was queued.
function KoboSync:queueOpenBookState()
    if not self.server_url then return false end
    local key = position_key(self:currentPercent())
    if not key then return false end
    if self.queued_position == nil then
        -- Where the book opened is not a position anybody chose. It is set
        -- when the reader is ready; this only covers a reader that could not
        -- say where it was by then.
        self.queued_position = key
        return false
    end
    if key == self.queued_position then return false end
    local state = self:getState()
    local uuid = self:openBookUuid(state)
    if not uuid then return false end
    local summary = self.ui.doc_settings and self.ui.doc_settings:readSetting("summary") or {}
    state:set_pending_state(uuid, ReadingState.to_kobo(uuid, {
        percent = key / 10000,
        status = summary.status,
        modified_time = os.time(),
    }, (state:get_book(uuid) or {}).server_state))
    self.queued_position = key
    return true
end

-- Restarts the wait on every page turn, so the sync runs once the reader has
-- stopped turning pages rather than once per page.
function KoboSync:schedulePageSync()
    if not self.server_url or self.page_sync_delay <= 0 then return end
    if not (self.ui and self.ui.document) then return end
    if not self.page_sync_task then
        self.page_sync_task = function() self:runPageSync() end
    end
    UIManager:unschedule(self.page_sync_task)
    UIManager:scheduleIn(self.page_sync_delay, self.page_sync_task)
end

function KoboSync:cancelPageSync()
    if self.page_sync_task then
        UIManager:unschedule(self.page_sync_task)
    end
end

-- Whether a background progress sync may contact the server now. Never brings
-- the network up. isConnected only asks the system whether there is a link;
-- isOnline would look a hostname up on the UI thread, which is the very wait
-- this is avoiding. Whether the server can be reached is found out off the UI
-- thread, by the check the sync starts with.
local function may_contact_server()
    return os.time() >= shared.backoff_until and NetworkMgr:isConnected()
end

function KoboSync:runPageSync()
    if not self.server_url or self.page_sync_delay <= 0 then return end
    self:queueOpenBookState()
    -- Positions that failed to go out earlier, from this book or another,
    -- ride along. With none waiting, the only reason left to call is a first
    -- look at what the server has for the open book.
    local state = self:getState()
    if next(state:pending_states()) == nil
            and not (shared.open and not shared.open.checked) then
        return
    end
    if not may_contact_server() then return end
    self:runProgressSync(false)
end

-- Both kinds of document report a page change; a scrolling one reports
-- position changes in between. Neither handler returns true: other modules
-- need these events too.
function KoboSync:onPageUpdate()
    self:schedulePageSync()
end

function KoboSync:onPosUpdate()
    self:schedulePageSync()
end

function KoboSync:pageSyncDelayText()
    if self.page_sync_delay > 0 then
        return T(_("%1 seconds"), self.page_sync_delay)
    end
    return _("Off")
end

function KoboSync:pageSyncDelayMenu()
    local items = {}
    for _idx, seconds in ipairs(PAGE_SYNC_DELAYS) do
        table.insert(items, {
            text = seconds == 0 and _("Off") or T(_("%1 seconds"), seconds),
            checked_func = function() return self.page_sync_delay == seconds end,
            radio = true,
            callback = function()
                self.page_sync_delay = seconds
                self:saveSettings()
                if seconds == 0 then
                    self:cancelPageSync()
                end
            end,
        })
    end
    return items
end

function KoboSync:onDispatcherRegisterActions()
    Dispatcher:registerAction("kobosync_sync", {
        category = "none",
        event = "KoboSyncSync",
        title = _("Kobo Sync: synchronize"),
        general = true,
    })
end

function KoboSync:saveSettings()
    self.settings:saveSetting("server_url", self.server_url)
    self.settings:saveSetting("download_dir", self.download_dir)
    self.settings:saveSetting("download_mode", self.download_mode)
    self.settings:saveSetting("page_sync_delay", self.page_sync_delay)
    self.settings:saveSetting("sync_on_start", self.sync_on_start)
    self.settings:saveSetting("last_sync", self.last_sync)
    self.settings:flush()
end

-- The tick KOReader puts on a checked menu row is the glyph U+2713, drawn in
-- the UI font. A UI font without it -- a plugin that restyles the menu with a
-- reading typeface, say -- leaves the box blank whether the setting is on or
-- off, so these rows say their state in words instead, the way the sync
-- interval row already does.
-- Writes the time of the last full sync alone. The sync may have been started
-- by an instance that has since been closed -- a book opened meanwhile -- whose
-- other settings are out of date; saving them all would undo whatever was
-- changed in the reader in the meantime. The live instance shows the new time.
function KoboSync:recordLastSync(epoch)
    local settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/kobosync.lua")
    settings:saveSetting("last_sync", epoch)
    settings:flush()
    self.last_sync = epoch
    if live then
        live.last_sync = epoch
    end
end

function KoboSync:onOffText(enabled)
    return enabled and _("On") or _("Off")
end

-- A row without checked_func gets no automatic redraw, and its label is what
-- carries the value, so the menu is asked to rebuild it. TouchMenu passes
-- itself to the callback for exactly this.
function KoboSync:refreshMenu(touchmenu_instance)
    if touchmenu_instance then
        touchmenu_instance:updateItems()
    end
end

function KoboSync:lastSyncText()
    if not self.last_sync then
        return _("never")
    end
    return os.date("%Y-%m-%d %H:%M", self.last_sync)
end

function KoboSync:getState()
    if not shared.state then
        shared.state = StateStore.new{
            path = DataStorage:getSettingsDir() .. "/kobosync_state.json",
            json = rapidjson,
        }
    end
    return shared.state
end

-- Library pages block for about ten seconds each while the server builds them.
-- Run in process, that is long enough for Android to decide the app has hung
-- and offer to close it. Trapper has a fork-and-poll runner for exactly this,
-- but it puts a TrapWidget over the screen that claims every tap -- fine for a
-- two-second lookup, and unbearable for the minutes a full walk takes, since
-- the reader underneath stops responding.
--
-- So: the same loop without that widget. The coroutine yields to UIManager
-- between checks, so the event loop keeps running and taps reach whatever is on
-- screen; the walk is stopped from the menu instead of by tapping.
local SUBPROCESS_POLL_SECONDS = 0.25

-- Reap the child so it does not linger as a zombie. It may need a moment after
-- being terminated, hence the retry.
local function collect_subprocess(pid)
    local function collect()
        if not ffiUtil.isSubProcessDone(pid) then
            UIManager:scheduleIn(5, collect)
        end
    end
    UIManager:scheduleIn(1, collect)
end

-- Runs `task` in a subprocess and returns what it wrote, as a string. Only a
-- `cancellable` task listens to "Stop synchronizing": that button belongs to
-- the manual sync, and must not kill a background progress sync instead.
function KoboSync:runInSubprocessNonModal(task, cancellable)
    local co = coroutine.running()
    if not co then
        -- Nothing to keep responsive; run it here.
        return task()
    end
    local pid, parent_read_fd = ffiUtil.runInSubProcess(function(_pid, child_write_fd)
        ffiUtil.writeToFD(child_write_fd, task() or "", true)
    end, true)
    if not pid then
        return nil, "could not start a subprocess"
    end
    while true do
        local resume = function() coroutine.resume(co, true) end
        UIManager:scheduleIn(SUBPROCESS_POLL_SECONDS, resume)
        coroutine.yield()
        -- Something else may have resumed the coroutine first -- a Trapper
        -- dialog's dismiss callback does. Left scheduled, this resume would
        -- later wake the coroutine wherever it next waits, so drop it; the
        -- loop polls again either way.
        UIManager:unschedule(resume)
        if cancellable and shared.sync_cancelled then
            ffiUtil.terminateSubProcess(pid)
            ffiUtil.readAllFromFD(parent_read_fd) -- also closes it
            collect_subprocess(pid)
            return nil, KoboApi.CANCELLED
        end
        local done = ffiUtil.isSubProcessDone(pid)
        -- A child blocked writing more than the pipe buffer holds is not done
        -- yet but already has data waiting, so both have to be checked.
        local readable = ffiUtil.getNonBlockingReadSize(parent_read_fd) ~= 0
        if done or readable then
            local output = readable and ffiUtil.readAllFromFD(parent_read_fd) or ""
            if not done then
                collect_subprocess(pid)
            end
            return output
        end
    end
end

-- A message in the corner for as long as the walk runs. A toast would say the
-- same thing but vanish after a couple of seconds, leaving no sign that
-- anything is still going on.
-- Replaces whatever indicator is up. With `seconds`, it takes itself down
-- after that long unless something has replaced it meanwhile. Returns the
-- indicator, for hideSyncIndicator.
function KoboSync:showSyncIndicator(text, seconds)
    self:hideSyncIndicator()
    local indicator = SyncIndicator:new{ text = text }
    shared.indicator = indicator
    UIManager:show(indicator)
    if seconds then
        UIManager:scheduleIn(seconds, function()
            self:hideSyncIndicator(indicator)
        end)
    end
    return indicator
end

-- With `only`, leaves alone an indicator some other sync put up since.
function KoboSync:hideSyncIndicator(only)
    local indicator = shared.indicator
    if indicator and (only == nil or only == indicator) then
        UIManager:close(indicator)
        shared.indicator = nil
    end
end

function KoboSync:syncRequest(req, cancellable)
    local output, err = self:runInSubprocessNonModal(function()
        return Wire.encode(http_request(req))
    end, cancellable)
    if not output then
        return nil, err
    end
    return Wire.decode(output)
end

-- Waits without stopping the UI. socket.sleep would freeze the whole reader
-- for the length of the wait; inside a coroutine, control goes back to
-- UIManager instead.
function KoboSync:pause(seconds)
    local co = coroutine.running()
    if not co then
        socket.sleep(seconds)
        return
    end
    local deadline = time.now() + time.s(seconds)
    while true do
        local remaining = deadline - time.now()
        if remaining <= 0 then break end
        local resume = function() coroutine.resume(co, true) end
        UIManager:scheduleIn(time.to_s(remaining), resume)
        coroutine.yield()
        -- Same care as in runInSubprocessNonModal: whoever resumed us, the
        -- wake-up must not outlive this wait.
        UIManager:unschedule(resume)
    end
end

-- `cancellable` is for the manual sync alone: its requests stop when the user
-- taps "Stop synchronizing".
function KoboSync:getApi(cancellable)
    return KoboApi.new{
        base_url = self.server_url,
        -- Every request but a download goes through a subprocess: with the
        -- server slow or gone, one made here would hold the UI for as long as
        -- its timeout. Downloads stream into a file this process has open, so
        -- they stay; a sync checks that the server is there before starting
        -- any.
        request = function(req)
            if req.sink then
                return http_request(req)
            end
            return self:syncRequest(req, cancellable)
        end,
        sync_request = function(req) return self:syncRequest(req, cancellable) end,
        json = rapidjson,
        sleep = function(seconds) self:pause(seconds) end,
    }
end

function KoboSync:addToMainMenu(menu_items)
    menu_items.kobosync = {
        text = _("Kobo Sync"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Synchronize now"),
                enabled_func = function()
                    return self.server_url ~= nil and not shared.syncing
                end,
                callback = function() self:onKoboSyncSync() end,
            },
            {
                -- The walk runs in the background with nothing covering the
                -- screen, so this is where it gets stopped.
                text = _("Stop synchronizing"),
                enabled_func = function() return shared.syncing == true end,
                callback = function()
                    shared.sync_cancelled = true
                    UIManager:show(InfoMessage:new{
                        text = _("Kobo Sync: stopping after the current page.\n\n"
                            .. "What has been synced is kept, and syncing again resumes from here."),
                    })
                end,
            },
            {
                -- Reads the in-memory setting, so opening the menu never
                -- touches the catalog file.
                text_func = function()
                    return T(_("Last synced: %1"), self:lastSyncText())
                end,
                enabled_func = function() return false end,
            },
            {
                text = _("Browse server library"),
                enabled_func = function() return self.server_url ~= nil end,
                callback = function()
                    local Browser = require("kobosync_browser")
                    Browser.show(self)
                end,
            },
            {
                text_func = function()
                    return self.server_url
                        and T(_("Server: %1"), self.server_url)
                        or _("Set server URL")
                end,
                keep_menu_open = true,
                callback = function() self:showServerDialog() end,
                separator = true,
            },
            {
                text_func = function()
                    return T(_("Download folder: %1"), self.download_dir)
                end,
                keep_menu_open = true,
                callback = function()
                    DownloadMgr:new{
                        onConfirm = function(path)
                            self.download_dir = path
                            self:saveSettings()
                        end,
                    }:chooseDir(self.download_dir)
                end,
            },
            {
                -- Named for the state it keeps rather than the action it
                -- takes: it fetches every book the catalog lists and the device
                -- lacks, which on a first sync is the entire library, not just
                -- what arrived since last time.
                text_func = function()
                    return T(_("Keep every book on this device: %1"),
                        self:onOffText(self.download_mode == "auto"))
                end,
                help_text = _("Downloads every book in the library and fetches new ones as "
                    .. "they arrive; on a first sync that means the whole library. "
                    .. "When disabled, syncing only updates the catalog and books are "
                    .. "downloaded one at a time from the server library browser."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self.download_mode = self.download_mode == "auto" and "on_demand" or "auto"
                    self:saveSettings()
                    self:refreshMenu(touchmenu_instance)
                end,
            },
            {
                text_func = function()
                    return T(_("Sync reading progress after page turns: %1"), self:pageSyncDelayText())
                end,
                help_text = _("Sends the open book's reading position to the server once you "
                    .. "have stopped turning pages for this long. Runs only while Wi-Fi is "
                    .. "already on and never shows a message; a position that could not be "
                    .. "sent goes out with a later sync."),
                sub_item_table_func = function() return self:pageSyncDelayMenu() end,
            },
            {
                text_func = function()
                    return T(_("Sync when KOReader starts: %1"), self:onOffText(self.sync_on_start))
                end,
                help_text = _("Sends reading progress once the device is online, and offers to "
                    .. "jump to a newer position the server has for the open book. Shows in "
                    .. "the corner while it runs, and says so if it fails. The library itself "
                    .. "is only synchronized when you ask for it."),
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self.sync_on_start = not self.sync_on_start
                    self:saveSettings()
                    self:refreshMenu(touchmenu_instance)
                end,
                separator = true,
            },
            {
                text = _("Reset sync"),
                keep_menu_open = true,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = _("Kobo Sync: forget the sync state and catalog?\n"
                            .. "Downloaded files are kept. The next synchronization "
                            .. "will be a full one."),
                        ok_text = _("Reset"),
                        ok_callback = function()
                            local state = self:getState()
                            state:reset()
                            state:save()
                            -- The next sync is a full one, so there is no
                            -- earlier one left to date.
                            self.last_sync = nil
                            self:saveSettings()
                            UIManager:show(InfoMessage:new{ text = _("Kobo Sync: state reset.") })
                        end,
                    })
                end,
            },
        },
    }
end

function KoboSync:showServerDialog()
    local dialog
    dialog = InputDialog:new{
        title = _("Kobo Sync server URL"),
        input = self.server_url or "",
        input_hint = "https://server/kobo/auth_token",
        description = _("Full Kobo Sync prefix including the personal token, "
            .. "as shown by your server (calibre-web: Profile → Kobo Sync Token)."),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Save"),
                is_enter_default = true,
                callback = function()
                    local url = dialog:getInputText():gsub("%s+", ""):gsub("/+$", "")
                    self.server_url = url ~= "" and url or nil
                    self:saveSettings()
                    UIManager:close(dialog)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function KoboSync:onKoboSyncSync()
    if not self.server_url then
        UIManager:show(InfoMessage:new{ text = _("Kobo Sync: set the server URL first.") })
        return true
    end
    if shared.syncing then
        UIManager:show(InfoMessage:new{ text = _("Kobo Sync: already synchronizing.") })
        return true
    end
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            shared.syncing = true
            shared.sync_cancelled = false
            -- Shown before any waiting, so the tap visibly did something.
            self:showSyncIndicator(_("Kobo Sync: contacting the server…"))
            -- A background progress sync may be mid-request. It takes seconds
            -- at most, and running alongside it would have both writing the
            -- same queue.
            while shared.progress_syncing and not shared.sync_cancelled do
                self:pause(SUBPROCESS_POLL_SECONDS)
            end
            local ok, err = true, nil
            -- Stopped while it was still waiting: there is nothing to keep.
            if not shared.sync_cancelled then
                ok, err = pcall(function() self:doSync() end)
            end
            shared.syncing = false
            -- A stop that came too late to act on must not carry over and
            -- cancel the next sync's first request.
            shared.sync_cancelled = false
            self:hideSyncIndicator()
            if not ok then
                logger.warn("KoboSync: sync failed:", err)
                UIManager:show(InfoMessage:new{
                    text = T(_("Kobo Sync failed: %1"), tostring(err)),
                })
            end
        end)
    end)
    return true
end

function KoboSync:doSync()
    local state = self:getState()
    local api = self:getApi(true)
    local first_sync = state:get_synctoken() == nil
    local result = SyncEngine.new_result()
    local seen = 0
    -- The walk's timeouts are sized for a server that is slow, and it retries
    -- on top of that: against one that is down, that is minutes of waiting to
    -- learn nothing. A quick look first says so in seconds.
    local up, down_err = api:ping()
    if not up then
        self:hideSyncIndicator()
        if down_err ~= KoboApi.CANCELLED then
            self:showServerUnreachable(down_err)
        end
        return
    end
    -- The server is back, so page turns need not keep waiting out a backoff.
    note_progress_sync(true)
    -- The protocol sends no total, so progress counts up rather than filling a
    -- bar: a response advertises a sync token and whether more pages follow,
    -- nothing more.
    self:showSyncIndicator(_("Kobo Sync: synchronizing…"))
    local token, err, partial_token = api:sync(state:get_synctoken(), function(items, page)
        SyncEngine.process_items(state, items, result)
        seen = seen + #items
        self:showSyncIndicator(T(_("Kobo Sync: %1 items, page %2…"), seen, page))
        if shared.sync_cancelled then
            return false
        end
    end)
    local cancelled = shared.sync_cancelled
    -- Keep progress from already processed pages even on a failed run.
    state:set_synctoken(token or partial_token or state:get_synctoken())
    state:save()
    if cancelled then
        -- The token covers the pages that were consumed, so the next run picks
        -- up where this one stopped rather than starting over.
        Trapper:clear()
        UIManager:show(InfoMessage:new{
            text = T(_("Kobo Sync stopped.\nNew: %1  Changed: %2\n\nThe next sync resumes from here."),
                result.new, result.changed),
        })
        return
    end
    if not token then
        Trapper:clear()
        -- A failed page keeps the token for the pages before it, so say so:
        -- "failed" alone reads as if the whole run was thrown away.
        local message
        if state:get_synctoken() then
            message = T(_("Kobo Sync interrupted: %1\nNew: %2  Changed: %3\n\nSyncing again resumes from here."),
                err or _("unknown error"), result.new, result.changed)
        else
            message = T(_("Kobo Sync failed: %1"), err or _("unknown error"))
        end
        UIManager:show(InfoMessage:new{ text = message })
        return
    end

    -- The catalog is complete at this point, so this is the moment the device
    -- and the server agreed; downloads that follow do not change it.
    self:recordLastSync(os.time())

    -- The corner indicator rather than Trapper:info: the uploads now wait on a
    -- subprocess, and a Trapper dialog tapped meanwhile would wake the sync
    -- in the middle of that wait.
    self:showSyncIndicator(_("Kobo Sync: syncing reading progress…"))
    -- The walk has just brought the catalog up to date, the open book's
    -- server state included, so the check needs no request of its own.
    local run = { fresh = true }
    self:checkOpenBook(state, api, run)
    local pushed, pulled, progress_failed, progress_err = self:applyReadingStates(state, api, run)
    state:save()
    self:hideSyncIndicator()

    -- Books deleted on the device outside the plugin would otherwise stay
    -- flagged as downloaded, and the planner would never fetch them again.
    local missing = SyncEngine.reconcile_downloads(state, function(path)
        return lfs.attributes(path, "mode") == "file"
    end)
    if missing > 0 then
        state:save()
    end

    local plan = SyncEngine.plan_downloads(state, self.download_mode)
    self:maybeConfirmDownloads(plan, first_sync, function(confirmed)
        local downloaded, failed = 0, 0
        if confirmed then
            downloaded, failed = self:downloadPlanned(state, api, plan)
            state:save()
        end
        -- Deletions held by the timed syncs of earlier versions are answered
        -- here too.
        local candidates = state:pending_deletions()
        for _idx, candidate in ipairs(result.delete_candidates) do
            table.insert(candidates, candidate)
        end
        self:confirmDeletions(state, candidates, function()
            state:clear_pending_deletions()
            state:save()
            self:reportSync(result, downloaded, failed, pushed, pulled, missing,
                progress_failed > 0 and (progress_err or _("unknown error")) or nil)
        end)
    end)
end

-- progress_err: why reading progress that is still queued was not sent.
function KoboSync:reportSync(result, downloaded, failed, pushed, pulled, missing, progress_err)
    local lines = {
        T(_("Kobo Sync finished.\nNew: %1  Changed: %2"), result.new, result.changed),
    }
    if downloaded > 0 then
        table.insert(lines, T(_("Downloaded: %1"), downloaded))
    end
    if failed > 0 then
        table.insert(lines, T(_("Failed downloads: %1"), failed))
    end
    if missing > 0 then
        table.insert(lines, T(_("Missing locally: %1"), missing))
    end
    if pushed > 0 or pulled > 0 then
        table.insert(lines, T(_("Reading progress: %1 sent, %2 received"), pushed, pulled))
    end
    if progress_err then
        table.insert(lines, T(_("Kobo Sync: could not send reading progress: %1"), progress_err))
    end
    -- The sync as a whole has one timestamp, taken when the catalog finished.
    table.insert(lines, T(_("Last synced: %1"), self:lastSyncText()))
    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
end

-- Bulk downloads are opt-in: ask on the first sync and for mass changes.
-- calls_back(confirmed) with the user's choice.
function KoboSync:maybeConfirmDownloads(plan, first_sync, callback)
    if #plan == 0 then
        callback(false)
        return
    end
    if not first_sync and #plan <= BULK_CONFIRM_THRESHOLD then
        callback(true)
        return
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Kobo Sync: download %1 book(s) to this device now?"), #plan),
        ok_text = _("Download"),
        -- Re-wrap: the dialog callback runs outside the sync coroutine.
        ok_callback = function()
            Trapper:wrap(function() callback(true) end)
        end,
        cancel_text = _("Not now"),
        cancel_callback = function() callback(false) end,
    })
end

function KoboSync:downloadPlanned(state, api, plan)
    if #plan == 0 then return 0, 0 end
    if lfs.attributes(self.download_dir, "mode") ~= "directory" then
        lfs.mkdir(self.download_dir)
    end
    local downloaded, failed = 0, 0
    for i, item in ipairs(plan) do
        local go_on = Trapper:info(T(_("Kobo Sync: downloading %1 of %2\n%3\n\nTap to cancel."),
            i, #plan, item.title or ""))
        if not go_on then break end
        local ok, dl_err = self:downloadBook(state, api, item)
        if ok then
            downloaded = downloaded + 1
        else
            failed = failed + 1
            logger.warn("KoboSync: download failed:", item.uuid, dl_err)
        end
    end
    Trapper:clear()
    return downloaded, failed
end

-- calibre-web ignores the size in the cover URL and returns its stored
-- thumbnail regardless; the values are what Kobo's own clients ask for.
local COVER_WIDTH, COVER_HEIGHT = 300, 450

function KoboSync:getCoverDir()
    if lfs.attributes(self.cover_dir, "mode") ~= "directory" then
        lfs.mkdir(DataStorage:getDataDir() .. "/cache")
        lfs.mkdir(self.cover_dir)
    end
    return self.cover_dir
end

-- The cover if it is already on disk. Never fetches: the browser calls this
-- once per visible row while drawing a page.
function KoboSync:cachedCoverPath(book)
    if not book or not book.cover_id then return nil end
    local path = self.cover_dir .. "/" .. book.cover_id .. ".jpg"
    if lfs.attributes(path, "mode") == "file" then
        return path
    end
    return nil
end

function KoboSync:setCoverMode(mode)
    self.cover_mode = mode
    self.settings:saveSetting("cover_mode", mode)
    self.settings:flush()
end

function KoboSync:setGridCols(cols)
    self.grid_cols = math.max(1, cols)
    self.settings:saveSetting("grid_cols", self.grid_cols)
    self.settings:flush()
end

-- The template is asked for once and remembered: it is a property of the
-- server, not of a book.
function KoboSync:getCoverTemplate(api)
    if self.image_url_template then
        return self.image_url_template
    end
    local init = api:get_initialization()
    local template = SyncEngine.image_url_template(init)
        or SyncEngine.default_image_url_template(self.server_url)
    if template then
        self.image_url_template = template
        self.settings:saveSetting("image_url_template", template)
        self.settings:flush()
    end
    return template
end

-- Returns the path to a locally cached cover, fetching it if needed.
function KoboSync:fetchCover(api, book)
    if not book.cover_id then
        return nil, _("this book was synced before covers were supported")
    end
    local path = self:getCoverDir() .. "/" .. book.cover_id .. ".jpg"
    if lfs.attributes(path, "mode") == "file" then
        return path
    end
    local template = self:getCoverTemplate(api)
    local url = SyncEngine.cover_url(template, book.cover_id, COVER_WIDTH, COVER_HEIGHT)
    if not url then
        return nil, _("no cover URL for this server")
    end
    local tmp_path = path .. ".part"
    local file = io.open(tmp_path, "wb")
    if not file then
        return nil, _("cannot write to the cover cache")
    end
    local ok, err = api:download(url, ltn12.sink.file(file))
    if not ok then
        os.remove(tmp_path)
        return nil, err
    end
    os.rename(tmp_path, path)
    return path
end

function KoboSync:downloadBook(state, api, item)
    local book = state:get_book(item.uuid)
    if not book then return nil, "not in catalog" end
    local base = SyncEngine.sanitize_filename(
        SyncEngine.collapse_series_title(book.title, book.series_name), book.author)
    local ext = SyncEngine.extension_for(item.format)
    local filename = SyncEngine.unique_filename(base, ext, item.uuid, function(name)
        -- Taken only when a different catalog book owns that file; an
        -- unowned leftover (e.g. after "Reset sync") is safely overwritten.
        local path = self.download_dir .. "/" .. name
        if not lfs.attributes(path, "mode") then return false end
        for _idx, other in ipairs(state:list_books()) do
            if other.local_path == path then
                return other.uuid ~= item.uuid
            end
        end
        return false
    end)
    local path = self.download_dir .. "/" .. filename
    local tmp_path = path .. ".kobosync.tmp"
    local file, io_err = io.open(tmp_path, "w")
    if not file then return nil, io_err end
    local ok, dl_err = api:download(item.url, ltn12.sink.file(file))
    if not ok then
        os.remove(tmp_path)
        return nil, dl_err
    end
    local renamed, mv_err = os.rename(tmp_path, path)
    if not renamed then
        os.remove(tmp_path)
        return nil, mv_err
    end
    state:upsert_book(item.uuid, {
        downloaded = true,
        local_path = path,
        downloaded_revision = item.revision_id,
        downloaded_size = item.size,
    })
    -- Seed KOReader's sidecar with the server's reading state, if any.
    if book.server_state then
        self:applyServerState(path, book.server_state)
        state:upsert_book(item.uuid, { applied_state_time = book.server_state.LastModified })
    end
    return true
end

-- Reads the KOReader sidecar for a closed book; nil when never opened.
function KoboSync:readLocalState(path)
    local sidecar = DocSettings:findSidecarFile(path)
    if not sidecar then return nil end
    local doc_settings = DocSettings:open(path)
    local summary = doc_settings:readSetting("summary") or {}
    return {
        percent = doc_settings:readSetting("percent_finished") or 0,
        status = summary.status,
        modified_time = lfs.attributes(sidecar, "modification"),
    }
end

-- Writes server progress into a closed book's sidecar. The reading position
-- itself cannot be restored from a percentage; ReaderReady offers the jump.
function KoboSync:applyServerState(path, server_state)
    local st = ReadingState.from_kobo(server_state)
    if not st then return end
    local doc_settings = DocSettings:open(path)
    doc_settings:saveSetting("percent_finished", st.percent)
    if st.status then
        local summary = doc_settings:readSetting("summary") or {}
        summary.status = st.status
        summary.modified = os.date("%Y-%m-%d", st.modified_time or os.time())
        doc_settings:saveSetting("summary", summary)
    end
    doc_settings:flush()
end

function KoboSync:uuidForPath(state, path)
    for _idx, book in ipairs(state:list_books()) do
        if book.local_path == path then return book.uuid end
    end
    return nil
end

-- Uploads every queued reading state; failures stay queued for next time.
-- Each is first weighed against what the server has for its book, asked for
-- here (see fetchServerState) unless a full walk has just brought the catalog
-- up to date -- otherwise the catalog's copy is only as recent as the last
-- walk, and a position read days ago would go over a newer one.
--   * Book the server no longer has: dropped.
--   * Server still at a position known here (see moved_elsewhere): sent.
--   * Open book, moved elsewhere: kept back while the user is asked whether
--     to jump there (considerServerProgress); the answer decides.
--   * Closed book, moved elsewhere: dropped if this device had not read on
--     since it last acknowledged the server; otherwise newest wins, by when
--     this position was queued against when the server took the other one.
-- Returns how many went out, how many failed, and the last failure's message.
function KoboSync:flushPendingStates(state, api, run)
    local pushed, failed, last_err = 0, 0, nil
    -- Walk a copy: each request waits on a subprocess, and a page turn may
    -- queue a new position meanwhile. Adding a key to a table being walked
    -- with pairs is an error in Lua.
    local queued = {}
    for uuid, payload in pairs(state:pending_states()) do
        queued[uuid] = payload
    end
    for uuid, payload in pairs(queued) do
        local err, unknown = self:fetchServerState(state, api, uuid, run)
        -- Read after the request, which yields: the book may have closed, or
        -- the user answered a question meanwhile.
        local open = shared.open
        local is_open = open ~= nil and open.uuid == uuid
        if is_open and not err and not unknown then
            open.checked = true
            open.plugin:considerServerProgress()
        end
        local book = state:get_book(uuid)
        local server_state = book and book.server_state
        local queued_percent = server_percent(payload)
        -- Anything that replaced or withdrew this entry while a request was
        -- out (a newer position, a jump) wins over this copy of it.
        local function still_queued() return state:pending_states()[uuid] == payload end
        local function drop()
            if still_queued() then state:clear_pending_state(uuid) end
        end
        local moved = moved_elsewhere(book, server_state)
        if err then
            failed = failed + 1
            last_err = err
        elseif unknown then
            drop()
        elseif is_open and (open.held or moved) then -- luacheck: ignore 542
            -- Left for the answer.
        elseif moved and not is_open and (unread_since_ack(book, queued_percent)
                or ReadingState.resolve({
                    modified_time = ReadingState.iso_to_epoch(payload.LastModified),
                }, server_state) == "pull") then
            drop()
        elseif still_queued() then
            state:upsert_book(uuid, { sent_percent = queued_percent })
            local ok, put_err = api:put_state(uuid, payload)
            if ok then
                if still_queued() then
                    state:clear_pending_state(uuid)
                end
                state:upsert_book(uuid, {
                    server_state = payload,
                    applied_state_time = payload.LastModified,
                    ack_percent = queued_percent,
                    left_percent = queued_percent,
                })
                pushed = pushed + 1
            else
                failed = failed + 1
                last_err = put_err
            end
        end
    end
    return pushed, failed, last_err
end

-- Two-way reading state sync: push the queue, then pull server-newer states
-- into local sidecars (skipping the currently open document).
function KoboSync:applyReadingStates(state, api, run)
    local pulled = 0
    -- Shared rather than this instance's: a sync started in the file manager
    -- may still be running when a book is opened.
    local open_file = shared.open and shared.open.file
        or self.ui and self.ui.document and self.ui.document.file
    for _idx, book in ipairs(state:list_books()) do
        -- The open document is left alone: its sidecar is written on close,
        -- and reading it mid-session would send a half-finished position.
        if book.downloaded and book.local_path and book.local_path ~= open_file then
            local local_state = self:readLocalState(book.local_path)
            local action = ReadingState.plan(local_state, book.server_state, book)
            if action == "pull" then
                self:applyServerState(book.local_path, book.server_state)
                pulled = pulled + 1
                -- Record the sidecar we just wrote, so it is not offered back
                -- to the server as a local change on the next run.
                local written = self:readLocalState(book.local_path)
                state:upsert_book(book.uuid, {
                    applied_state_time = book.server_state.LastModified,
                    pushed_local_time = written and written.modified_time,
                })
            elseif action == "push" then
                -- A newer sidecar is not necessarily newer reading: KOReader
                -- rewrites it on every close. One still where this device was
                -- when it last acknowledged the server has nothing to send.
                if not unread_since_ack(book, (local_state.percent or 0) * 100) then
                    state:set_pending_state(book.uuid,
                        ReadingState.to_kobo(book.uuid, local_state, book.server_state))
                end
                state:upsert_book(book.uuid, {
                    pushed_local_time = local_state.modified_time,
                })
            end
        end
    end
    -- Flushed after the walk so states found just now go out in this same run.
    local pushed, failed, err = self:flushPendingStates(state, api, run)
    return pushed, pulled, failed, err
end

-- Closing a book sends nothing: that is the page turns' job now. A move made
-- within the last few seconds, which their wait had not sent yet, is queued
-- for the next sync instead of being lost, and the queue is written out.
-- From here the book is an ordinary closed one, synced by newest-wins.
function KoboSync:onCloseDocument()
    self:cancelPageSync()
    if self.page_sync_delay > 0 then
        self:queueOpenBookState()
    end
    self:closeOffer()
    if shared.open and shared.open.plugin == self then
        shared.open = nil
    end
    if shared.state then
        shared.state:save()
    end
end

function KoboSync:onCloseWidget()
    self:cancelPageSync()
    self:closeOffer()
    if shared.open and shared.open.plugin == self then
        shared.open = nil
    end
    if live == self then
        live = nil
    end
end

function KoboSync:onReaderReady()
    -- Where the book opens is where it was left, not a move to send; only a
    -- page turn from here is.
    self.queued_position = position_key(self:currentPercent())
    local state = self:getState()
    local file = self.ui.document and self.ui.document.file
    local uuid = file and self:uuidForPath(state, file)
    if not uuid then
        shared.open = nil
        return
    end
    shared.open = { plugin = self, uuid = uuid, file = file, checked = false, held = false }
    -- What the last full sync knew, at once; then, if page turns are synced,
    -- what the server says now. A launch sync about to run asks it anyway.
    self:considerServerProgress()
    if self.page_sync_delay > 0 and self.server_url and not launch_sync_pending
            and may_contact_server() then
        self:runProgressSync(false)
    end
end

-- When another device has moved the open book on the server to somewhere
-- else than the reader is, offers to jump there; until the answer comes, the
-- book's queued position is held back rather than sent over the other one
-- (see flushPendingStates). Asked as the book opens, from the catalog, and
-- again whenever a sync has asked the server. Either answer acknowledges the
-- server's position, so it is not asked about again.
-- The question goes with the book: answering it once the book has closed
-- would jump a reader that is gone.
function KoboSync:closeOffer()
    if self.offer_dialog then
        UIManager:close(self.offer_dialog)
        self.offer_dialog = nil
    end
end

function KoboSync:considerServerProgress()
    if not self.server_url then return end
    local open = shared.open
    if not open or open.plugin ~= self then return end
    local state = self:getState()
    local uuid = open.uuid
    local book = state:get_book(uuid)
    local server_state = book and book.server_state
    if not moved_elsewhere(book, server_state) then return end
    local server_at = server_percent(server_state)
    local current = self:currentPercent()
    -- Already there, or nowhere to jump to: nothing to ask, and the server's
    -- position counts as seen.
    if server_at <= 0 or (current and same_place(server_at, current * 100)) then
        state:upsert_book(uuid, { ack_percent = server_at, left_percent = current and current * 100 })
        return
    end
    -- A book this device has never acknowledged a position for -- synced by
    -- an earlier version, or since "Reset sync" -- has no record to go by, so
    -- it is judged as before: by time, against when the sidecar was written.
    -- Asked about only if the server is the newer; otherwise its position is
    -- taken as seen, and this device's goes over it by newest-wins.
    if book.ack_percent == nil and book.sent_percent == nil
            and ReadingState.resolve(self:readLocalState(open.file), server_state) ~= "pull" then
        state:upsert_book(uuid, { ack_percent = server_at })
        return
    end
    -- The question about this position is already on screen.
    if self.offer_dialog and self.offered_state_time == server_state.LastModified then return end
    self.offered_state_time = server_state.LastModified
    -- A newer position replaces a question still open about an older one;
    -- two stacked dialogs would let the stale one be answered last.
    if self.offer_dialog then
        UIManager:close(self.offer_dialog)
    end
    open.held = true
    local percent = math.floor(server_at * 10 + 0.5) / 10
    self.offer_dialog = ConfirmBox:new{
        text = T(_("Kobo Sync: the server has newer reading progress (%1%). Jump there?"), percent),
        ok_text = _("Jump"),
        ok_callback = function()
            self.offer_dialog = nil
            open.held = false
            if shared.open ~= open or not (self.ui and self.ui.document) then return end
            -- What was queued here was read before the jump; the server's
            -- position wins.
            state:clear_pending_state(uuid)
            self.ui:handleEvent(Event:new("GotoPercent", percent))
            -- Landing there is not reading on: GotoPercent goes to a whole
            -- page, a little short of the other device's position, and
            -- sending that would move the other device back. A page turn from
            -- here is what gets sent; the landing page is where this device
            -- now is in step with the server.
            local landed = self:currentPercent()
            self.queued_position = position_key(landed)
            state:upsert_book(uuid, {
                applied_state_time = server_state.LastModified,
                ack_percent = server_at,
                left_percent = landed and landed * 100,
            })
            state:save()
        end,
        cancel_text = _("Stay"),
        cancel_callback = function()
            -- Staying is a choice too: what is queued goes out as usual, and
            -- the server's position is not asked about again.
            self.offer_dialog = nil
            open.held = false
            state:upsert_book(uuid, { ack_percent = server_at })
        end,
    }
    UIManager:show(self.offer_dialog)
end

-- Asks the user before deleting local files of server-removed books, then
-- calls done_callback() regardless of the choice.
function KoboSync:confirmDeletions(state, candidates, done_callback)
    if #candidates == 0 then
        done_callback()
        return
    end
    local titles = {}
    for i, c in ipairs(candidates) do
        if i > 10 then
            table.insert(titles, T(_("…and %1 more"), #candidates - 10))
            break
        end
        table.insert(titles, "• " .. (c.title or c.uuid))
    end
    UIManager:show(ConfirmBox:new{
        text = T(_("Kobo Sync: %1 book(s) were removed on the server. Delete the local files?\n\n%2"),
            #candidates, table.concat(titles, "\n")),
        ok_text = _("Delete"),
        ok_callback = function()
            for _idx, c in ipairs(candidates) do
                if c.local_path then
                    os.remove(c.local_path)
                    pcall(function()
                        DocSettings:open(c.local_path):purge()
                    end)
                end
                state:remove_book(c.uuid)
            end
            state:save()
            done_callback()
        end,
        cancel_text = _("Keep"),
        cancel_callback = function()
            -- Keep files; drop catalog entries so they are not asked again.
            for _idx, c in ipairs(candidates) do
                state:remove_book(c.uuid)
            end
            state:save()
            done_callback()
        end,
    })
end

return KoboSync
