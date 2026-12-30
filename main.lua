local DataStorage = require("datastorage")
local Device = require("device")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local ButtonDialog = require("ui/widget/buttondialog")
local LuaSettings = require("luasettings")
local logger = require("logger")
local _ = require("gettext")
local json = require("json")
local Dispatcher = require("dispatcher")

local TailscalePlugin = WidgetContainer:extend{
    name = "tailscale",
    is_doc_only = false,
}

-- Login handshake: the daemon answers `tailscale status --json` immediately
-- while it waits for a login, so we poll instead of blocking on `tailscale up`.
local LOGIN_POLL_INTERVAL = 2
local LOGIN_POLL_TIMEOUT = 300

-- Each redraw would spawn a subprocess; one menu open should pay for one read.
local STATE_CACHE_TTL = 2

-- ─── platform detection ───────────────────────────────────────────

function TailscalePlugin:detectArch()
    local handle = io.popen("uname -m 2>/dev/null")
    if handle then
        local machine = handle:read("*a") or ""
        handle:close()
        machine = machine:gsub("%s+$", "")
        if machine == "aarch64" or machine == "arm64" then
            return "arm64"
        end
    end
    return "arm"
end

-- DataStorage's default is wrong under extra_plugin_paths (reMarkable), so
-- derive the dir from this module's own path (#35).
function TailscalePlugin:detectPluginDir()
    local src = debug.getinfo(1, "S").source or ""
    local dir = src:gsub("^@", ""):gsub("/main%.lua$", "")
    if dir:sub(1, 1) ~= "/" then
        -- Loader used a relative path; anchor it to the data dir.
        dir = DataStorage:getFullDataDir() .. "/" .. dir
    end
    local probe = io.open(dir .. "/bin/start_tailscale.sh", "r")
    if probe then
        probe:close()
        return dir
    end
    -- Fall back to the standard location if the derived dir has no scripts.
    return DataStorage:getFullDataDir() .. "/plugins/tailscale.koplugin"
end

function TailscalePlugin:init()
    logger.info("Tailscale plugin initializing")
    self.plugin_dir = self:detectPluginDir()

    if Device:isPocketBook() then
        self.ts_dir = "/mnt/ext1/tailscale"
    else
        self.ts_dir = self.plugin_dir
    end
    self.ts_arch = self:detectArch()
    self.ts_bin = self.ts_dir .. "/bin"
    logger.info("Tailscale: dir=" .. self.ts_dir .. " arch=" .. self.ts_arch)

    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/tailscale.lua")
    self.settings:readSetting("use_exit_node", false)
    self.settings:readSetting("exit_node", "")
    self.settings:readSetting("force_userspace", false)
    self.settings:readSetting("accept_routes", true)
    self.settings:readSetting("tailscale_ssh", false)

    -- Sign-in UI is opt-in: set when the user asks for a QR code, cleared by
    -- the login poll once it has handed the code over.
    self._want_qr = false

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end

    -- Register a Dispatcher action so the toggle appears under "System action..."
    Dispatcher:registerAction("toggle_tailscale_vpn",
      { category = "none", event = "ToggleTailscale", title = _("Toggle Tailscale VPN"), general = true })

    self:installUSBMSHook()
    if not self:resumeAfterUSBMS() then
        self:autoStartTailscale()
    end
end

--- tailscaled holds the partition exported over USB, so stop it on KO_RC_USBMS (86).
-- quit() is wrapped once: the singleton outlives both plugin instances.
function TailscalePlugin:installUSBMSHook()
    if UIManager._tailscale_usbms_hook then
        return
    end
    UIManager._tailscale_usbms_hook = true

    local ts_bin = self.ts_bin
    local plugin_dir = self.plugin_dir
    local marker = self:getRestartMarkerPath()
    local orig_quit = UIManager.quit
    UIManager.quit = function(uimgr, exit_code, ...)
        if exit_code == 86 then -- KO_RC_USBMS
            -- Standalone pgrep so this does not depend on a plugin instance.
            local handle = io.popen("pgrep tailscaled 2>/dev/null")
            local running = handle and handle:read("*a") or ""
            if handle then handle:close() end
            if running ~= "" then
                logger.info("Tailscale plugin: stopping tailscaled before USB storage mode")
                local f = io.open(marker, "w")
                if f then
                    f:write("1")
                    f:close()
                end
                -- Synchronous: the filesystem must be free before the USBMS tool unmounts it.
                os.execute("TS_BIN=" .. TailscalePlugin:shellQuote(ts_bin) .. " sh "
                    .. TailscalePlugin:shellQuote(plugin_dir .. "/bin/stop_tailscale.sh"))
            end
        end
        return orig_quit(uimgr, exit_code, ...)
    end
end

--- KOReader restarts cold after USB storage, so the quit(86) marker is the only trace.
function TailscalePlugin:resumeAfterUSBMS()
    local marker = self:getRestartMarkerPath()
    local mf = io.open(marker, "r")
    if not mf then
        return false
    end
    mf:close()
    os.remove(marker)
    logger.info("Tailscale plugin: restarting Tailscale after USB storage session")
    -- Claim the autostart slot now, not inside the timer: FileManager and
    -- ReaderUI can each instantiate the plugin, and a second one scheduled in
    -- the same window would start a second daemon.
    UIManager._tailscale_autostart_done = true
    -- Deferred so we don't block UI startup (start_tailscale.sh sleeps ~2s).
    UIManager:scheduleIn(2, function()
        self:connectTailscale()
    end)
    return true
end

--- Resume the daemon's own up/down state, so an "off" device stays off.
-- `tailscale up` would force WantRunning and undo that. The flag keeps FileManager
-- and ReaderUI from both starting a daemon. No resume hook on purpose: the kernel
-- freezes tailscaled over suspend, so it reconnects with the same PID.
function TailscalePlugin:autoStartTailscale()
    if UIManager._tailscale_autostart_done then
        return
    end
    if not self:binariesExist() then
        return
    end
    UIManager._tailscale_autostart_done = true
    UIManager:scheduleIn(3, function()
        if not self:isRunning() then
            self:startDaemon()
        end
    end)
end

-- ─── path helpers ─────────────────────────────────────────────────

function TailscalePlugin:getBinDir()
    return self.ts_bin
end

function TailscalePlugin:getAuthKeyPath()
    return self:getBinDir() .. "/auth.key"
end

function TailscalePlugin:getRestartMarkerPath()
    return self:getBinDir() .. "/restart_after_usbms"
end

function TailscalePlugin:getHeadscaleUrlPath()
    return self:getBinDir() .. "/headscale.url"
end

function TailscalePlugin:getLogPath()
    return self:getLogDir() .. "/tailscale.log"
end

function TailscalePlugin:getDaemonLogPath()
    return self:getLogDir() .. "/tailscaled.log"
end

--- Logs sit under the state dir, which is writable even when the rootfs is not.
function TailscalePlugin:getLogDir()
    return (self._state_dir or self:resolveStateDir()) .. "/logs"
end

-- ─── capability checks (Lua owns these, not shell) ────────────────

function TailscalePlugin:isRunning()
    local handle = io.popen("pgrep tailscaled 2>/dev/null")
    if not handle then return false end
    local result = handle:read("*a") or ""
    handle:close()
    return result ~= ""
end

function TailscalePlugin:binariesExist()
    local h = io.popen("test -f " .. self:shellQuote(self.ts_bin .. "/tailscale") .. " && test -f "
        .. self:shellQuote(self.ts_bin .. "/tailscaled") .. " && echo 'yes'")
    if not h then return false end
    local result = h:read("*a") or ""
    h:close()
    return result:match("yes") ~= nil
end

function TailscalePlugin:hasTunDevice()
    local h = io.popen("test -c /dev/net/tun && test -r /dev/net/tun && test -w /dev/net/tun && echo 'yes'")
    if not h then return false end
    local result = h:read("*a") or ""
    h:close()
    return result:match("yes") ~= nil
end

--- Takes effect on the next start.
function TailscalePlugin:isUserspaceForced()
    if not self.settings then return false end
    return self.settings:readSetting("force_userspace") and true or false
end

--- KOReader's LuaJIT lacks LUAJIT_ENABLE_LUA52COMPAT, so os.execute returns the
-- raw wait status rather than `true, "exit", code`. Both shapes must read as success.
local function execSucceeded(ok, code)
    if ok == true then
        return code == 0
    end
    -- LuaJIT: 0 is the only success value; -1 means the shell never ran.
    return ok == 0
end

local function run(cmd)
    local ok, _, code = os.execute(cmd)
    return execSucceeded(ok, code)
end

--- Off is for a router whose routes cover its own LAN: accepted routes outrank
-- the main table, so the device drops off that network. The next connect applies it.
function TailscalePlugin:acceptsRoutes()
    if not self.settings then return true end
    return self.settings:readSetting("accept_routes") ~= false
end

--- tailscaled's own SSH server on the tailnet, unrelated to KOReader's 2222.
function TailscalePlugin:sshEnabled()
    if not self.settings then return false end
    return self.settings:readSetting("tailscale_ssh") and true or false
end

-- ─── state directory resolution (formerly shell logic) ────────────

-- tailscaled.state holds the node's keys, so a state dir on a partition the
-- device exports over USB is readable by every computer it is plugged into.
local function isSharedFsType(fstype)
    return fstype == "vfat" or fstype == "msdos" or fstype == "exfat"
        or fstype == "ntfs" or fstype == "ntfs3" or fstype:match("^fuse") ~= nil
end

-- The filesystem type misses MTP Kindles, which export /mnt/us as ext4.
local SHARED_STORAGE_ROOTS = { "/mnt/us", "/mnt/base-us", "/mnt/onboard", "/mnt/ext1" }

local function isUnderSharedRoot(path)
    for _, root in ipairs(SHARED_STORAGE_ROOTS) do
        if path == root or path:sub(1, #root + 1) == root .. "/" then
            return true
        end
    end
    return false
end

-- Gone after a reboot, which would cost the node its identity.
local function isVolatileFsType(fstype)
    return fstype == "tmpfs" or fstype == "ramfs" or fstype == "devtmpfs"
end

-- Persistent, root-only homes off the user partition: Kindle /var/local, Kobo
-- /usr/local, then /var/lib. Named for this plugin so they never collide with a
-- system tailscaled's own state dir.
local PRIVATE_STATE_DIRS = {
    "/var/local/koreader-tailscale",
    "/usr/local/koreader-tailscale",
    "/var/lib/koreader-tailscale",
}
local STATE_FILES = { "tailscaled.state", "tailscaled.log.conf" }

-- Last resort: state on tmpfs, copied back into bin/ by stop_tailscale.sh, but
-- only while this marker says that mode is active.
local TMPFS_STATE_DIR = "/tmp/tailscale"
local TMPFS_COPY_BACK_MARKER = TMPFS_STATE_DIR .. "/.copy_back_to_bin"

--- Longest mount point in /proc/mounts that covers `path`; a tie goes to the
-- later line, which is the overmount. nil when the table cannot be read.
function TailscalePlugin:fsTypeOf(path, mounts_file)
    local f = io.open(mounts_file or "/proc/mounts", "r")
    if not f then return nil end
    local best_len, best_type = -1, nil
    for line in f:lines() do
        local mp, fstype = line:match("^%S+%s+(%S+)%s+(%S+)")
        if mp then
            -- The kernel escapes spaces and friends as \040-style octal.
            mp = mp:gsub("\\(%d%d%d)", function(o) return string.char(tonumber(o, 8)) end)
            local covers = mp == "/" or path == mp or path:sub(1, #mp + 1) == mp .. "/"
            if covers and #mp >= best_len then
                best_len, best_type = #mp, fstype
            end
        end
    end
    f:close()
    return best_type
end

--- Root-only, private and persistent, or nothing: the parent must exist, the
-- filesystem must be neither shared nor volatile, and 0700 must have stuck.
function TailscalePlugin:preparePrivateDir(dir)
    local fstype = self:fsTypeOf(dir)
    if not fstype or isSharedFsType(fstype) or isVolatileFsType(fstype) then
        return false
    end
    local q = self:shellQuote(dir)
    local parent = self:shellQuote(dir:match("^(.*)/[^/]+$"))
    local h = io.popen("umask 077 && [ -d " .. parent .. " ] && { [ -d " .. q .. " ] || mkdir " .. q
        .. "; } 2>/dev/null && chmod 700 " .. q .. " 2>/dev/null && [ -w " .. q .. " ] && ls -ld " .. q
        .. " 2>/dev/null")
    if not h then return false end
    local out = h:read("*a") or ""
    h:close()
    return out:match("^drwx%-%-%-%-%-%-") ~= nil
end

--- A copy already in `dir` is the live one, so it wins and bin/ loses its copy.
function TailscalePlugin:migrateStateOutOfBin(dir)
    for _, f in ipairs(STATE_FILES) do
        local src = self.ts_bin .. "/" .. f
        local probe = io.open(src, "r")
        if probe then
            probe:close()
            local dst = self:shellQuote(dir .. "/" .. f)
            if run("umask 077 && { [ -f " .. dst .. " ] || cp -f " .. self:shellQuote(src) .. " " .. dst
                .. "; } 2>/dev/null && chmod 600 " .. dst .. " 2>/dev/null") then
                os.remove(src)
                logger.info("Tailscale: moved " .. f .. " out of " .. self.ts_bin)
            end
        end
    end
end

--- Pick the state dir and record whether it survives a reboot
-- (`self._state_persistent`), which decides whether the auth key may be
-- deleted once the node is signed in.
function TailscalePlugin:resolveStateDir()
    self._state_persistent = true
    local bin_fs = self:fsTypeOf(self.ts_bin)
    local bin_shared = isUnderSharedRoot(self.ts_bin)

    -- bin/ is fine where it is private (reMarkable, Cervantes, ...).
    if bin_fs and not bin_shared and not isSharedFsType(bin_fs) and not isVolatileFsType(bin_fs) then
        os.remove(TMPFS_COPY_BACK_MARKER)
        self._state_dir = self.ts_bin
        return self._state_dir
    end

    if bin_fs then
        for _, dir in ipairs(PRIVATE_STATE_DIRS) do
            if self:preparePrivateDir(dir) then
                os.remove(TMPFS_COPY_BACK_MARKER)
                self:migrateStateOutOfBin(dir)
                self._state_dir = dir
                return self._state_dir
            end
        end
        logger.warn("Tailscale: no private state dir available; node keys will be copied back to " .. self.ts_bin)
    else
        -- No mount table: keep the old heuristic, bin/ if it supports chmod.
        local test_file = self:shellQuote(self.ts_bin .. "/.chmod_test")
        local usable = not bin_shared
            and run("touch " .. test_file .. " 2>/dev/null && chmod 0600 " .. test_file .. " 2>/dev/null")
        os.execute("rm -f " .. test_file .. " 2>/dev/null")
        if usable then
            os.remove(TMPFS_COPY_BACK_MARKER)
            self._state_dir = self.ts_bin
            return self._state_dir
        end
    end

    -- Use tmpfs, copy existing state so node identity is preserved
    self._state_persistent = false
    local tmpfs = self:shellQuote(TMPFS_STATE_DIR)
    os.execute("umask 077 && mkdir -p " .. tmpfs .. " 2>/dev/null")
    for _, f in ipairs(STATE_FILES) do
        local src = self:shellQuote(self.ts_bin .. "/" .. f)
        local dst = self:shellQuote(TMPFS_STATE_DIR .. "/" .. f)
        -- Only seed tmpfs when empty: after a reboot the live state may still be
        -- there and is newer than the bin/ copy stop_tailscale.sh made.
        os.execute("[ -f " .. src .. " ] && { [ -f " .. dst .. " ] || cp -f " .. src .. " " .. dst
            .. "; } 2>/dev/null || true")
    end
    local marker = io.open(TMPFS_COPY_BACK_MARKER, "w")
    if marker then
        marker:close()
    end
    self._state_dir = TMPFS_STATE_DIR
    return self._state_dir
end

-- ─── loopback setup (formerly shell logic) ────────────────────────

function TailscalePlugin:ensureLoopback()
    local h = io.popen("ifconfig lo 2>/dev/null | grep -q '127\\.0\\.0\\.1' && echo 'yes'")
    if h then
        local result = h:read("*a") or ""
        h:close()
        if result:match("yes") then return end
    end
    -- Bring up loopback — needed for SOCKS5/HTTP proxy binds
    os.execute("ifconfig lo 127.0.0.1 netmask 255.0.0.0 up 2>/dev/null || true")
    -- PocketBook NOPASSWD sudo
    os.execute("[ -x /ebrmain/cramfs/bin/sudo ] && /ebrmain/cramfs/bin/sudo /sbin/ifconfig lo 127.0.0.1 netmask 255.0.0.0 up 2>/dev/null || true")
    -- iproute2 fallback (reMarkable, Cervantes)
    os.execute("ip addr add 127.0.0.1/8 dev lo 2>/dev/null || true")
    os.execute("ip link set lo up 2>/dev/null || true")
end

-- ─── auth key / headscale url reading ─────────────────────────────

function TailscalePlugin:readAuthKey()
    local f = io.open(self:getAuthKeyPath(), "r")
    if not f then return nil end
    -- A comment line or a blank line is not a key: tskey- (Tailscale) or hskey-auth-
    -- (Headscale).
    for raw_line in f:lines() do
        local line = raw_line:gsub("^%s+", ""):gsub("%s+$", "")
        if line ~= "" and not line:match("^#") then
            if line:match("^tskey%-") or line:match("^hskey%-auth%-") then
                f:close()
                return line
            end
        end
    end
    f:close()
    return nil
end

function TailscalePlugin:readHeadscaleUrl()
    for _, path in ipairs({self:getHeadscaleUrlPath(), self.plugin_dir .. "/headscale.url"}) do
        local f = io.open(path, "r")
        if f then
            local url = f:read("*a") or ""
            f:close()
            url = url:gsub("%s+$", "")
            if url ~= "" then return url end
        end
    end
    return nil
end

-- ─── command builders (Lua owns all flag decisions) ───────────────

function TailscalePlugin:resolveTunFlag()
    -- Userspace mode terminates inbound TCP in its own netstack and re-dials
    -- 127.0.0.1:<port>, so peers look local and an exit node only works through
    -- the proxy on 1055/1056. Kernel TUN has neither limit, hence the preference.
    if self:isUserspaceForced() then
        self._tun_flag = "--tun=userspace-networking"
        self._network_mode = "userspace (forced)"
    elseif self:hasTunDevice() then
        self._tun_flag = "--tun=tailscale0"
        self._network_mode = "kernel TUN"
    else
        self._tun_flag = "--tun=userspace-networking"
        self._network_mode = "userspace (no usable /dev/net/tun)"
    end
end

--- The flag set Lua owns. DNS is not here: start_tailscale.sh carries the
-- daemon's stored CorpDNS forward, so `set --accept-dns` sticks.
function TailscalePlugin:networkingFlags()
    local flags = self:acceptsRoutes() and "--accept-routes" or "--accept-routes=false"
    flags = flags .. (self:sshEnabled() and " --ssh" or " --ssh=false")
    return flags .. " --netfilter-mode=off"
end

function TailscalePlugin:buildUpCommand()
    self._up_flags = self:networkingFlags()
    self._up_auth_key = self:readAuthKey()
    self._up_headscale_url = self:readHeadscaleUrl()
end

-- tmpfs, so a staged key never touches the user partition.
local AUTH_KEY_STAGE_DIR = "/tmp/tailscale-auth"

--- Hand the key over as a root-only file (`--auth-key=file:`): argv shows in
-- `ps`, and an env var would be inherited by tailscaled. nil when it fails.
function TailscalePlugin:stageAuthKey(key)
    local path = AUTH_KEY_STAGE_DIR .. "/authkey"
    local qdir = self:shellQuote(AUTH_KEY_STAGE_DIR)
    local qpath = self:shellQuote(path)
    -- Created empty under umask 077 first, so the key is never readable by
    -- anyone else, not even for the moment before a chmod.
    if not run("umask 077 && mkdir -p " .. qdir .. " && chmod 700 " .. qdir
            .. " && rm -f " .. qpath .. " && : > " .. qpath) then
        logger.warn("Tailscale: could not stage the auth key")
        return nil
    end
    local f = io.open(path, "w")
    if not f then
        return nil
    end
    f:write(key)
    f:close()
    return path
end

--- Once the node is signed in, its own state carries the identity; the key would
-- let anyone who touches the device enrol machines. Kept on tmpfs, where a crash
-- loses the identity. Returns true when the key was deleted.
function TailscalePlugin:forgetAuthKey()
    if not self._state_persistent then
        return false
    end
    if os.remove(self:getAuthKeyPath()) then
        logger.info("Tailscale: signed in; deleted " .. self:getAuthKeyPath())
        return true
    end
    return false
end

-- ─── thin shell executors ─────────────────────────────────────────

function TailscalePlugin:flushSettings()
    if self.settings then
        self.settings:flush()
    end
end

function TailscalePlugin:shellQuote(value)
    value = tostring(value or "")
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

--- One place that runs the CLI, with stderr folded in: the setup errors that
-- matter arrive there and callers show the text verbatim.
function TailscalePlugin:tsOutput(args, drop_stderr)
    local parts = { self:shellQuote(self.ts_bin .. "/tailscale") }
    for _, arg in ipairs(args or {}) do
        parts[#parts + 1] = self:shellQuote(arg)
    end
    -- netcheck logs to stderr; everything else fails with a message worth showing.
    local h = io.popen(table.concat(parts, " ") .. (drop_stderr and "" or " 2>&1"))
    if not h then return "" end
    local out = h:read("*a") or ""
    h:close()
    return out:gsub("^%s+", ""):gsub("%s+$", "")
end

--- Every result and every refusal in this menu is the same small box.
function TailscalePlugin:notify(text, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = timeout or 3,
    })
end

--- Empty output is normal for `set`; a row with a better message passes one.
function TailscalePlugin:showText(text, fallback)
    self:notify((text and text ~= "") and text or (fallback or _("No output.")), 15)
end

--- The one refusal for a missing install, shared by every row that needs it.
function TailscalePlugin:requireInstalled()
    if self:binariesExist() then
        return true
    end
    self:notify(_("Tailscale not installed.\nUse 'Install/Update Tailscale' first."), 4)
    return false
end

function TailscalePlugin:whenConnected()
    if not self:requireInstalled() then
        return false
    end
    if not self:isRunning() then
        self:notify(_("Connect to Tailscale first."))
        return false
    end
    return true
end

--- The rows that take one value differ only in labels. onSave gets the text with
-- the edges trimmed; an empty value is a clear.
function TailscalePlugin:promptText(opts)
    local dialog
    dialog = InputDialog:new{
        title = opts.title,
        input = opts.input or "",
        input_hint = opts.input_hint,
        description = opts.description,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = opts.action or _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local value = (dialog:getInputText() or ""):gsub("^%s+", ""):gsub("%s+$", "")
                        UIManager:close(dialog)
                        opts.onSave(value)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function TailscalePlugin:getStartEnvironment(state_dir)
    -- Logs go under the state dir, the one place a read-only rootfs leaves writable.
    local logs_dir = state_dir and (state_dir .. "/logs") or self:getLogDir()
    local env = "TS_BIN=" .. self:shellQuote(self.ts_bin)
        .. " TS_STATEDIR=" .. self:shellQuote(state_dir)
        .. " TS_LOGS_DIR=" .. self:shellQuote(logs_dir)
        .. " TS_TUN_FLAG=" .. self:shellQuote(self._tun_flag or "")
        .. " TS_NETWORK_MODE=" .. self:shellQuote(self._network_mode or "unknown")
        .. " TS_UP_FLAGS=" .. self:shellQuote(self._up_flags or "")
        .. " TS_DIR=" .. self:shellQuote(self.ts_dir)
    if self._up_headscale_url then
        env = env .. " TS_LOGIN_SERVER=" .. self:shellQuote(self._up_headscale_url)
    end
    if self._up_auth_key_file then
        env = env .. " TS_AUTH_KEY_FILE=" .. self:shellQuote(self._up_auth_key_file)
    end
    if self.settings and self.settings:readSetting("use_exit_node") then
        local exit_node = (self.settings:readSetting("exit_node") or ""):gsub("^%s+", ""):gsub("%s+$", "")
        if exit_node ~= "" then
            env = env .. " USE_EXIT_NODE=1 EXIT_NODE=" .. self:shellQuote(exit_node)
        end
    end
    return env
end

--- The launch path passes `daemon_only`, so the daemon adopts the up/down state
-- in its own state file instead of having one forced on it.
function TailscalePlugin:execStartScript(opts)
    local state_dir = self:resolveStateDir()
    self:ensureLoopback()
    self:resolveTunFlag()
    self:buildUpCommand()

    -- Only the connect path runs `tailscale up`, so only it needs the key.
    self._up_auth_key_file = nil
    if self._up_auth_key and not (opts and opts.daemon_only) then
        self._up_auth_key_file = self:stageAuthKey(self._up_auth_key)
    end

    local env = self:getStartEnvironment(state_dir)
    if opts and opts.daemon_only then
        env = env .. " TS_DAEMON_ONLY=1"
    end
    local ok, _, code = os.execute(env .. " sh " .. self:shellQuote(self.plugin_dir .. "/bin/start_tailscale.sh"))
    return execSucceeded(ok, code)
end

--- Launch path: daemon only, no `up`.
function TailscalePlugin:startDaemon()
    return self:execStartScript{ daemon_only = true }
end

function TailscalePlugin:execStopScript()
    os.execute("TS_BIN=" .. self:shellQuote(self.ts_bin) .. " sh "
        .. self:shellQuote(self.plugin_dir .. "/bin/stop_tailscale.sh"))
end

function TailscalePlugin:execInstallScript()
    return io.popen("TS_BIN=" .. self:shellQuote(self.ts_bin) .. " TS_ARCH=" .. self:shellQuote(self.ts_arch)
        .. " sh " .. self:shellQuote(self.plugin_dir .. "/bin/install-tailscale.sh") .. " 2>&1")
end

function TailscalePlugin:execUninstallScript()
    os.execute("TS_BIN=" .. self:shellQuote(self.ts_bin) .. " sh "
        .. self:shellQuote(self.plugin_dir .. "/bin/uninstall-tailscale.sh"))
end

-- ─── login (non-blocking) ─────────────────────────────────────────

--- string.match rather than the JSON library: we need two scalars, and the
-- daemon answers even while it waits for a login, so this never blocks.
function TailscalePlugin:getBackendState()
    local h = io.popen(self:shellQuote(self.ts_bin .. "/tailscale") .. " status --json 2>/dev/null")
    if not h then return nil, nil end
    local raw = h:read("*a") or ""
    h:close()
    return raw:match('"BackendState"%s*:%s*"([^"]*)"'),
        raw:match('"AuthURL"%s*:%s*"([^"]*)"')
end

--- Stored on self: UIManager:unschedule keys on the function reference, so an
-- anonymous closure could never be cancelled (KOReader #9124).
function TailscalePlugin:startLoginPolling()
    if self._poll_fn then
        return -- already polling; never stack overlapping timers
    end
    self._poll_deadline = os.time() + LOGIN_POLL_TIMEOUT
    self._sign_in_offered = false
    self._poll_fn = function()
        local state, auth_url = self:getBackendState()
        self:invalidateBackendState()
        if state == "Running" then
            self:stopLoginPolling()
            self:onLoginComplete()
        elseif os.time() >= self._poll_deadline then
            self:stopLoginPolling()
            self:onLoginTimeout()
        else
            -- Hand over the QR only when the user asked for one. This used to
            -- fire on its own, which read as a glitch: you toggled something and
            -- a dialog appeared two seconds later with no warning.
            if state == "NeedsLogin" and self._want_qr and auth_url and auth_url ~= "" then
                self._want_qr = false
                self._sign_in_offered = true
                self:showSignInQRCode(auth_url)
            end
            UIManager:scheduleIn(LOGIN_POLL_INTERVAL, self._poll_fn)
        end
    end
    UIManager:scheduleIn(LOGIN_POLL_INTERVAL, self._poll_fn)
end

--- Safe to call from inside the poll function, and when nothing is scheduled.
function TailscalePlugin:stopLoginPolling()
    local fn = self._poll_fn
    self._poll_fn = nil
    if fn then
        UIManager:unschedule(fn)
    end
end

--- Running: close any sign-in UI still on screen, then report the connection.
function TailscalePlugin:onLoginComplete()
    local signed_in_interactively = self._sign_in_offered
    if self._sign_in_qr then
        UIManager:close(self._sign_in_qr)
        self._sign_in_qr = nil
        signed_in_interactively = true
    end
    if self._up_auth_key_file and self:forgetAuthKey() then
        UIManager:show(InfoMessage:new{
            text = _("Tailscale connected.\nThe auth key was deleted from the device; it is no longer needed."),
            timeout = 5,
        })
    elseif signed_in_interactively then
        UIManager:show(InfoMessage:new{
            text = _("Tailscale connected."),
            timeout = 3,
        })
    end
end

function TailscalePlugin:onLoginTimeout()
    UIManager:show(InfoMessage:new{
        text = _("Timed out waiting for a Tailscale sign-in.\nUse Status to check the connection."),
        timeout = 8,
    })
end

--- The auth URL only exists once tailscaled has asked the control plane for one,
-- so a cold device connects first and the poll hands the code over.
function TailscalePlugin:startQRLogin()
    if not self:requireInstalled() then
        return
    end
    local state, auth_url = self:getBackendState()
    self:invalidateBackendState()
    if state == "Running" then
        UIManager:show(InfoMessage:new{
            text = _("Tailscale is already connected."),
            timeout = 3,
        })
        return
    end
    if state == "NeedsLogin" and auth_url and auth_url ~= "" then
        self._sign_in_offered = true
        self:showSignInQRCode(auth_url)
        return
    end
    -- Daemon down, or up but not yet waiting on a login. Start it and let the
    -- poll hand the code over the moment the backend has one.
    self._want_qr = true
    self:connectTailscale()
end

--- QRMessage and qrencode can be missing from a build, so the require is
-- protected and a failure falls back to text.
function TailscalePlugin:showSignInQRCode(auth_url)
    local ok, QRMessage = pcall(require, "ui/widget/qrmessage")
    if ok and QRMessage then
        local screen = Device.screen
        local built, qr = pcall(function()
            return QRMessage:new{
                text = auth_url,
                width = screen and screen:getWidth() * 2 / 3 or nil,
                height = screen and screen:getHeight() * 2 / 3 or nil,
                dismiss_callback = function() self._sign_in_qr = nil end,
            }
        end)
        if built and qr then
            self._sign_in_qr = qr
            UIManager:show(qr)
            return
        end
    end
    logger.warn("Tailscale plugin: QR widget unavailable, showing the auth URL as text")
    self:showAuthUrlText(auth_url)
end

--- No QR support: the URL still has to be readable and selectable, never an error.
function TailscalePlugin:showAuthUrlText(auth_url)
    local ok, TextViewer = pcall(require, "ui/widget/textviewer")
    if ok and TextViewer then
        UIManager:show(TextViewer:new{
            title = _("Tailscale sign-in URL"),
            text = auth_url,
            justified = false,
            add_default_buttons = true,
        })
        return
    end
    UIManager:show(InfoMessage:new{
        text = _("Open this URL to sign in:\n" .. auth_url),
        timeout = 30,
    })
end

--- Say where the key goes, and offer to re-check without a restart.
function TailscalePlugin:showAuthKeyHelp()
    local msg = InfoMessage:new{
        text = _("Save your Tailscale auth key in:\n") .. self:getAuthKeyPath()
            .. _("\n\nThe file must contain the key alone (tskey-... or hskey-auth-...)."),
    }
    UIManager:show(msg)
    local dialog
    dialog = ButtonDialog:new{
        title = _("Auth key"),
        buttons = {
            {
                {
                    text = _("Check again"),
                    callback = function()
                        UIManager:close(dialog)
                        UIManager:close(msg)
                        self:checkAuthKeyAgain()
                    end,
                },
                {
                    text = _("Close"),
                    callback = function()
                        UIManager:close(dialog)
                        UIManager:close(msg)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

--- A valid key now means Tailscale can be restarted with it.
function TailscalePlugin:checkAuthKeyAgain()
    if not self:readAuthKey() then
        UIManager:show(InfoMessage:new{
            text = _("No valid auth key found in:\n") .. self:getAuthKeyPath(),
            timeout = 6,
        })
        return
    end
    UIManager:show(InfoMessage:new{
        text = _("Auth key found. Restarting Tailscale..."),
        timeout = 3,
    })
    self:connectTailscale() -- the start script stops any old daemon first
end

-- ─── user-facing actions ──────────────────────────────────────────

--- STATE_CACHE_TTL; every action invalidates it.
function TailscalePlugin:getCachedBackendState()
    local now = os.time()
    local cached = self._state_cache
    if cached and (now - cached.at) < STATE_CACHE_TTL then
        return cached.state, cached.url
    end
    local state, url = self:getBackendState()
    self._state_cache = { at = now, state = state, url = url }
    return state, url
end

function TailscalePlugin:invalidateBackendState()
    self._state_cache = nil
end

--- Reports the connection, not the process: a daemon that is up but signed out
-- is not connected, and the checkbox this replaced said it was.
function TailscalePlugin:connectionLabel()
    if not self:binariesExist() then
        return _("Not installed")
    end
    if not self:isRunning() then
        return _("Off")
    end
    local state = self:getCachedBackendState()
    if state == "Running" then
        return _("Connected")
    end
    if state == "NeedsLogin" then
        return _("Not connected") .. " — " .. _("tap to sign in")
    end
    if state == "Stopped" then
        return _("Off")
    end
    return _("Starting…")
end

--- The label above says which of connect, disconnect and sign-in this tap does.
function TailscalePlugin:onConnectionRowTap(after)
    local done = function() if after then after() end end
    if not self:requireInstalled() then
        return done()
    end
    -- The user just asked, so read live rather than trusting the menu's cache.
    local state, auth_url = self:getBackendState()
    self:invalidateBackendState()
    if state == "Running" then
        self:disconnectTailscale()
    elseif state == "NeedsLogin" and auth_url and auth_url ~= "" then
        self._sign_in_offered = true
        self:showSignInQRCode(auth_url)
    else
        self:connectTailscale()
    end
    done()
end

--- Almost everyone is on Tailscale's own plane, so the row answers instead of asking.
function TailscalePlugin:controlPlaneLabel()
    local url = self:readHeadscaleUrl()
    if url and url ~= "" then
        return _("Control plane") .. ": " .. url
    end
    return _("Control plane") .. ": " .. _("Tailscale (default)")
end

--- One label for the one exit-node decision.
function TailscalePlugin:exitNodeLabel()
    local node = self.settings and self.settings:readSetting("exit_node") or ""
    if self.settings and self.settings:readSetting("use_exit_node") and node ~= "" then
        return _("Exit node") .. ": " .. node
    end
    return _("Exit node") .. ": " .. _("none")
end

function TailscalePlugin:onFlushSettings()
    self:flushSettings()
end

function TailscalePlugin:addToMainMenu(menu_items)
    menu_items.tailscale = {
        text = _("Tailscale VPN"),
        sorting_hint = "network",
        -- The checkbox rides on the parent row, the way SSH's does: tapping the
        -- box connects or disconnects, tapping the row opens the menu.
        checked_func = function()
            return self:isRunning() and self:getCachedBackendState() == "Running"
        end,
        checkmark_callback = function()
            self:onConnectionRowTap()
        end,
        sub_item_table = {
            {
                -- Not a checkbox: it reports the connection, not the process.
                text_func = function() return self:connectionLabel() end,
                keep_menu_open = true,
                callback = function(touchmenu_instance)
                    self:onConnectionRowTap(function()
                        if touchmenu_instance and touchmenu_instance.updateItems then
                            touchmenu_instance:updateItems()
                        end
                    end)
                end,
            },
            {
                text = _("Status"),
                sub_item_table = {
                    { text = _("Connection"), callback = function() self:showStatus() end },
                    { text = _("Ping peer…"), callback = function() self:pingPeer() end },
                    { text = _("Netcheck"), callback = function() self:netcheck() end },
                    { text = _("Bugreport"), callback = function() self:bugreport() end },
                },
            },
            {
                text = _("Taildrop"),
                sub_item_table = {
                    { text = _("Receive files"), callback = function() self:receiveFiles() end },
                    { text = _("Send file"), callback = function() self:sendFile() end },
                },
            },
            {
                text = _("Network setup"),
                sub_item_table = {
                    {
                        text = _("Scan QR code"),
                        callback = function() self:startQRLogin() end,
                    },
                    {
                        text = _("Accept DNS"),
                        keep_menu_open = true,
                        checked_func = function() return self:readAcceptDns() end,
                        callback = function() self:toggleAcceptDns() end,
                    },
                    {
                        -- The key comes from the admin console: this only says where it goes.
                        text = _("Use an auth key"),
                        callback = function() self:showAuthKeyHelp() end,
                    },
                    {
                        text_func = function() return self:controlPlaneLabel() end,
                        callback = function() self:configureHeadscale() end,
                    },
                    { text = _("Sign out"), callback = function() self:signOut() end },
                },
            },
            {
                text = _("Plugin config"),
                sub_item_table = {
                    {
                        text_func = function() return self:exitNodeLabel() end,
                        callback = function() self:configureExitNode() end,
                    },
                    {
                        text = _("Force userspace mode"),
                        keep_menu_open = true,
                        checked_func = function()
                            return self.settings and self.settings:readSetting("force_userspace")
                        end,
                        callback = function(touchmenu_instance)
                            self.settings:saveSetting("force_userspace",
                                not self.settings:readSetting("force_userspace"))
                            self:flushSettings()
                            if touchmenu_instance and touchmenu_instance.updateItems then
                                touchmenu_instance:updateItems()
                            end
                        end
                    },
                    {
                        text = _("Accept subnet routes"),
                        keep_menu_open = true,
                        checked_func = function()
                            return self:acceptsRoutes()
                        end,
                        callback = function(touchmenu_instance)
                            self.settings:saveSetting("accept_routes", not self:acceptsRoutes())
                            self:flushSettings()
                            if touchmenu_instance and touchmenu_instance.updateItems then
                                touchmenu_instance:updateItems()
                            end
                        end
                    },
                    {
                        text = _("Enable Tailscale SSH"),
                        keep_menu_open = true,
                        help_text = _("Runs tailscaled's SSH server on port 22 over the tailnet.\nIndependent of KOReader's own SSH server on 2222.\nTakes effect on the next connect."),
                        checked_func = function()
                            return self:sshEnabled()
                        end,
                        callback = function(touchmenu_instance)
                            self.settings:saveSetting("tailscale_ssh", not self:sshEnabled())
                            self:flushSettings()
                            if touchmenu_instance and touchmenu_instance.updateItems then
                                touchmenu_instance:updateItems()
                            end
                        end
                    },
                    {
                        text = _("Advertise exit node"),
                        keep_menu_open = true,
                        checked_func = function() return self:advertisingExitNode() end,
                        callback = function() self:setAdvertiseExitNode(not self:advertisingExitNode()) end,
                        help_text = _("Makes this device an exit node for others. Approve the route in the admin console."),
                    },
                    { text = _("Advertise routes"), callback = function() self:advertiseRoutes() end },
                    { text = _("Install/Update Tailscale"), callback = function() self:installTailscale() end },
                    { text = _("Uninstall Tailscale"), callback = function() self:uninstallTailscale() end },
                }
            }
        }
    }
end

-- ─── install ──────────────────────────────────────────────────────

function TailscalePlugin:installTailscale()
    if self:binariesExist() then
        UIManager:show(InfoMessage:new{
            text = _("Tailscale already installed.\nWould you like to check for updates?\nThis will download 57MB if update needed."),
            timeout = 5,
        })
        UIManager:scheduleIn(3, function()
            self.install_warning_msg = InfoMessage:new{
                text = _("Checking for updates...\nDownloading binaries (24MB+33MB)\nThis may take 5-10 minutes on slow WiFi.\nDO NOT CLOSE KOReader during installation."),
                timeout = 0,
            }
            UIManager:show(self.install_warning_msg)
            UIManager:forceRePaint()
            self:runInstallation()
        end)
        return
    end

    self.install_warning_msg = InfoMessage:new{
        text = _("Installing Tailscale...\nDownloading binaries (24MB+33MB)\nThis may take 5-10 minutes on slow WiFi.\nDO NOT CLOSE KOReader during installation."),
        timeout = 0,
    }
    UIManager:show(self.install_warning_msg)
    UIManager:forceRePaint()
    self:runInstallation()
end

function TailscalePlugin:runInstallation()
    local h = self:execInstallScript()
    if not h then
        if self.install_warning_msg then UIManager:close(self.install_warning_msg) end
        UIManager:show(InfoMessage:new{ text = _("Installation failed to start."), timeout = 6 })
        return
    end
    local result = h:read("*a") or ""
    h:close()

    if self.install_warning_msg then UIManager:close(self.install_warning_msg) end

    if result:match("Failed") or result:match("ERROR") then
        UIManager:show(InfoMessage:new{
            text = _("Installation failed.\n" .. result:sub(1, 200)),
            timeout = 8,
        })
        return
    end

    if self:binariesExist() then
        local msg = _("Installation complete!")
        msg = msg .. _("\nOpen Network setup to scan a QR code with your phone, or to use an auth key.")
        UIManager:show(InfoMessage:new{ text = msg, timeout = 8 })
    else
        UIManager:show(InfoMessage:new{ text = _("Installation may have failed. Check logs."), timeout = 6 })
    end
end


-- ─── connect / disconnect ─────────────────────────────────────────

--- No connectivity preflight: a network can block DNS or ICMP and still pass
-- control and relay traffic, and tailscaled reconnects on its own (#60).
function TailscalePlugin:connectTailscale()
    if not self:requireInstalled() then
        return
    end
    local starting_msg = InfoMessage:new{
        text = _("Starting Tailscale...\nThis may take a moment."),
        timeout = 0  -- persistent until dismissed explicitly
    }
    UIManager:show(starting_msg)
    UIManager:forceRePaint()

    local ok = self:execStartScript()
    self:invalidateBackendState()

    UIManager:close(starting_msg)
    -- Trust the process over the exit status: the daemon can serve while the
    -- script reports non-zero, and a false failure is the worse message.
    if ok or self:isRunning() then
        self:stopLoginPolling()
        self:startLoginPolling()
        UIManager:show(InfoMessage:new{
            text = _("Tailscale started\nCheck " .. self:getLogPath() .. " for status"),
            timeout = 4,
        })
    else
        UIManager:show(InfoMessage:new{
            text = _("Failed to start Tailscale.\nCheck the logs for the error:\n")
                .. self:getLogPath() .. "\n" .. self:getDaemonLogPath(),
            timeout = 8,
        })
    end
end

function TailscalePlugin:disconnectTailscale()
    -- Otherwise the poll runs against a killed daemon and can hand out a QR code
    -- for a connection that no longer exists.
    self:stopLoginPolling()
    self:execStopScript()
    self:invalidateBackendState()
    UIManager:show(InfoMessage:new{ text = _("Tailscale disconnected"), timeout = 2 })
end

--- Dispatcher entry point: the connection row's decision, minus the menu.
function TailscalePlugin:onToggleTailscale()
    self:invalidateBackendState()
    if self:getBackendState() == "Running" then
        self:disconnectTailscale()
    else
        self:connectTailscale()
    end
    return true
end

-- ─── status ───────────────────────────────────────────────────────

--- nil for an unreadable blob, and for a non-empty body that will not decode:
-- callers fall back to `tailscale ip`, and an empty summary used to hide the
-- addresses exactly when parsing was what failed.
function TailscalePlugin:summaryFromStatusJSON(raw)
    if not raw or raw == "" then return nil end
    local ok, parsed = pcall(function() return json.decode(raw) end)
    if not ok or type(parsed) ~= "table" then return nil end

    local lines = { "State: " .. tostring(parsed.BackendState or "Unknown") }
    local self_info = parsed.Self
    if type(self_info) == "table" then
        -- Newer daemons expose TailscaleIPs as a method rather than a field.
        local ips = self_info.TailscaleIPs
        if type(ips) == "function" then
            local ok2, result = pcall(ips)
            ips = ok2 and result or nil
        end
        if type(ips) == "table" and #ips > 0 then
            local parts = {}
            for _, ip in ipairs(ips) do
                parts[#parts + 1] = tostring(ip)
            end
            lines[#lines + 1] = "IPs: " .. table.concat(parts, ", ")
        end
        if self_info.HostName then
            lines[#lines + 1] = "Device: " .. tostring(self_info.HostName)
        end
    end
    return lines
end

function TailscalePlugin:showStatus()
    if not self:requireInstalled() then
        return
    end

    local lines = {}
    table.insert(lines, self:isRunning() and "Tailscale: Running" or "Tailscale: Not running")

    local h = io.popen(self:shellQuote(self.ts_bin .. "/tailscale") .. " status --json 2>/dev/null")
    if not h then
        UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n"), timeout = 8 })
        return
    end
    local jraw = h:read("*a") or ""
    h:close()

    local summary = self:summaryFromStatusJSON(jraw)
    if summary then
        for _, line in ipairs(summary) do
            table.insert(lines, line)
        end
    else
        local ip_h = io.popen(self:shellQuote(self.ts_bin .. "/tailscale") .. " ip 2>/dev/null")
        if ip_h then
            local ips = (ip_h:read("*a") or ""):gsub("%s+$", "\n"):gsub("\n+", ", ")
            ip_h:close()
            if ips ~= "" then table.insert(lines, "IPs: " .. ips) end
        end
    end

    UIManager:show(InfoMessage:new{
        text = _("Tailscale Status:\n") .. table.concat(lines, "\n"),
        timeout = 8,
    })
end

--- A pull, not a push: the daemon holds what was sent until the device asks.
-- One get per tap, into a folder the user names, never a receiver in the background.
function TailscalePlugin:receiveFiles()
    if not self:whenConnected() then return end

    self:promptText{
        title = _("Receive files"),
        input = require("apps/filemanager/filemanagerutil").getHomeFolder(),
        input_hint = _("Folder to receive into"),
        description = _("Files sent to this device with Taildrop wait in the daemon's inbox until collected here."),
        action = _("Receive"),
        onSave = function(dir) self:receiveFilesInto(dir) end,
    }
end

function TailscalePlugin:receiveFilesInto(dir)
    if dir == "" then return end
    os.execute("mkdir -p " .. self:shellQuote(dir) .. " 2>/dev/null")
    -- --conflict=rename: a second file of the same name arrives with a suffix
    -- rather than staying in the inbox as a skip error.
    self:showText(self:tsOutput({ "file", "get", "--conflict=rename", dir }), _("No files waiting."))
end

--- Unreadable JSON is an empty tailnet, not an error to report.
function TailscalePlugin:parsePeers(raw)
    local ok, parsed = pcall(function() return json.decode(raw or "") end)
    if not ok or type(parsed) ~= "table" or type(parsed.Peer) ~= "table" then
        return {}
    end

    local peers = {}
    for _, peer in pairs(parsed.Peer) do
        if type(peer) == "table" then
            -- The name MagicDNS resolves, and the one `file cp` wants; the trailing
            -- dot is DNS syntax, not part of the name.
            local name = peer.DNSName
            if type(name) == "string" and name ~= "" then
                name = name:gsub("%.$", "")
            elseif type(peer.HostName) == "string" and peer.HostName ~= "" then
                name = peer.HostName
            else
                name = nil
            end
            if name then
                peers[#peers + 1] = { name = name, online = peer.Online == true }
            end
        end
    end
    -- Peer is keyed by node key, so iteration order is arbitrary.
    table.sort(peers, function(a, b) return a.name < b.name end)
    return peers
end

--- Offline peers are listed on purpose: pinging one is how you learn it is down.
function TailscalePlugin:pickPeer(title, cb)
    local peers = self:parsePeers(self:tsOutput({ "status", "--json" }))
    if #peers == 0 then
        self:notify(_("No peers found."))
        return
    end

    local dialog
    local buttons = {}
    -- Not `for _`: the body needs gettext's _ for the offline label.
    for i, peer in ipairs(peers) do
        buttons[i] = {{
            text = peer.name .. (peer.online and "" or " " .. _("(offline)")),
            callback = function()
                UIManager:close(dialog)
                cb(peer.name)
            end,
        }}
    end
    dialog = ButtonDialog:new{
        title = title,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function TailscalePlugin:pingPeer()
    if not self:whenConnected() then return end
    self:pickPeer(_("Ping"), function(name)
        self:showText(self:tsOutput({ "ping", "--c", "3", name }))
    end)
end

function TailscalePlugin:netcheck()
    if not self:whenConnected() then return end
    -- The DERP list at the end is longer than a screen; the nearest relays come first.
    local lines = {}
    for line in (self:tsOutput({ "netcheck" }, true) or ""):gmatch("[^\n]+") do
        lines[#lines + 1] = line
        if #lines == 18 then
            lines[#lines + 1] = "…"
            break
        end
    end
    self:showText(table.concat(lines, "\n"))
end

--- The output is one short line: an ID to quote to Tailscale support.
function TailscalePlugin:bugreport()
    self:showText(self:tsOutput({ "bugreport" }))
end

--- The one command that throws state away: logout expires the node key, so the
-- next login creates a new node. Ask first.
function TailscalePlugin:signOut()
    if not self:whenConnected() then return end

    local dialog
    dialog = ButtonDialog:new{
        title = _("Sign out? This expires the device's node key; you will need to log in again."),
        buttons = {
            {
                {
                    text = _("Sign out"),
                    callback = function()
                        UIManager:close(dialog)
                        self:tsOutput({ "logout" })
                        -- The cached state still says Running until the next poll.
                        self:invalidateBackendState()
                        self:notify(_("Signed out."))
                    end,
                },
                {
                    text = _("Cancel"),
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function TailscalePlugin:buildFileCpArgs(path, peer)
    return { "file", "cp", path, peer .. ":" }
end

--- Silence from `file cp` means queued, not received: the peer pulls it later.
function TailscalePlugin:sendFile()
    if not self:whenConnected() then return end

    -- KOReader's browser, not a typed path: it knows the home folder and pages
    -- well on e-ink.
    local PathChooser = require("ui/widget/pathchooser")
    UIManager:show(PathChooser:new{
        title = _("Send file"),
        -- Without a path the chooser opens in KOReader's cwd, not the library.
        path = require("apps/filemanager/filemanagerutil").getHomeFolder(),
        select_directory = false,
        select_file = true,
        onConfirm = function(path)
            self:pickPeer(_("Send to"), function(name)
                self:showText(self:tsOutput(self:buildFileCpArgs(path, name)), _("Sent."))
            end)
        end,
    })
end

-- ─── configuration ────────────────────────────────────────────────

--- A URL in a file next to the binaries. Next start applies it.
function TailscalePlugin:configureHeadscale()
    local path = self:getHeadscaleUrlPath()
    self:promptText{
        title = _("Headscale URL"),
        input = self:readHeadscaleUrl() or "",
        input_hint = _("https://headscale.example.com"),
        description = _("Only needed if you run your own Headscale server.\nEveryone else leaves this empty."),
        onSave = function(value)
            local saved = true
            if value == "" then
                os.remove(path)
            else
                local f = io.open(path, "w")
                if f then
                    f:write(value .. "\n")
                    f:close()
                else
                    saved = false
                end
            end
            if saved then
                self:notify(_("Headscale URL saved. Restart Tailscale to apply."))
            else
                self:notify(_("Could not write ") .. path, 6)
            end
        end,
    }
end

--- `get` prints exactly "true" or "false".
function TailscalePlugin:readAcceptDns()
    return self:tsOutput({ "get", "accept-dns" }) == "true"
end

function TailscalePlugin:buildAcceptDnsArgs(enabled)
    return { "set", "--accept-dns=" .. (enabled and "true" or "false") }
end

function TailscalePlugin:toggleAcceptDns()
    if not self:whenConnected() then return end
    local enabled = not self:readAcceptDns()
    self:tsOutput(self:buildAcceptDnsArgs(enabled))
    self:notify(enabled and _("Accept DNS on.") or _("Accept DNS off."))
end

--- Best effort: a daemon that is down, signed out, or older than `exit-node list`
-- returns nothing, and the menu still offers None and manual entry.
function TailscalePlugin:listExitNodes()
    local nodes = {}
    if not self:isRunning() then return nodes end
    local h = io.popen(self:shellQuote(self.ts_bin .. "/tailscale") .. " exit-node list 2>/dev/null")
    if not h then return nodes end
    local raw = h:read("*a") or ""
    h:close()
    for line in raw:gmatch("[^\r\n]+") do
        local ip, host, rest = line:match("^(%d+%.%d+%.%d+%.%d+)%s+(%S+)%s*(.*)$")
        if ip and host then
            nodes[#nodes + 1] = { host = host, detail = (rest or ""):gsub("%s+$", "") }
        end
    end
    return nodes
end

--- Both halves of the decision move together, so "enabled but no node chosen"
-- cannot happen.
function TailscalePlugin:applyExitNode(host)
    if host and host ~= "" then
        self.settings:saveSetting("exit_node", host)
        self.settings:saveSetting("use_exit_node", true)
    else
        self.settings:saveSetting("exit_node", "")
        self.settings:saveSetting("use_exit_node", false)
    end
    self:flushSettings()
    UIManager:show(InfoMessage:new{
        text = host ~= "" and (_("Exit node set to ") .. host .. _(".\nRestart Tailscale to apply."))
            or _("Exit node cleared.\nRestart Tailscale to apply."),
        timeout = 4,
    })
end

function TailscalePlugin:configureExitNode()
    local buttons = {
        {{
            text = _("None"),
            callback = function()
                UIManager:close(self._exit_node_dialog)
                self:applyExitNode("")
            end,
        }},
    }

    for _, node in ipairs(self:listExitNodes()) do
        local label = node.host
        if node.detail ~= "" then
            label = label .. "  (" .. node.detail .. ")"
        end
        buttons[#buttons + 1] = {{
            text = label,
            callback = function()
                UIManager:close(self._exit_node_dialog)
                self:applyExitNode(node.host)
            end,
        }}
    end

    buttons[#buttons + 1] = {{
        text = _("Enter manually…"),
        callback = function()
            UIManager:close(self._exit_node_dialog)
            self:enterExitNodeManually()
        end,
    }}

    self._exit_node_dialog = ButtonDialog:new{
        title = _("Exit node"),
        buttons = buttons,
    }
    UIManager:show(self._exit_node_dialog)
end

--- For a node the daemon did not list: offline, or the daemon is not up yet.
function TailscalePlugin:enterExitNodeManually()
    self:promptText{
        title = _("Exit node"),
        input = (self.settings and self.settings:readSetting("exit_node")) or "",
        input_hint = _("Hostname, MagicDNS name, or Tailscale IP"),
        description = _("Route traffic through this Tailscale exit node."),
        onSave = function(value) self:applyExitNode(value) end,
    }
end

--- `set` takes the list as one argument, so only the commas have to be clean.
function TailscalePlugin:buildAdvertiseRoutesArgs(csv)
    local cleaned = tostring(csv or ""):gsub("%s*,%s*", ","):gsub("^%s+", ""):gsub("%s+$", "")
    return { "set", "--advertise-routes=" .. cleaned }
end

--- Only usable once an admin approves the route, which the description says.
function TailscalePlugin:advertiseRoutes()
    if not self:whenConnected() then return end
    self:promptText{
        title = _("Advertise routes"),
        input_hint = _("10.0.0.0/24, 192.168.1.0/24 — empty clears"),
        description = _("Each route must be approved in the admin console before the tailnet can use it."),
        onSave = function(csv)
            self:showText(self:tsOutput(self:buildAdvertiseRoutesArgs(csv)), _("Routes updated."))
        end,
    }
end

function TailscalePlugin:setAdvertiseExitNode(enabled)
    if not self:whenConnected() then return end
    self:tsOutput({ "set", "--advertise-exit-node=" .. (enabled and "true" or "false") })
    self:notify(enabled and _("Advertising as exit node.") or _("No longer advertising."))
end

function TailscalePlugin:advertisingExitNode()
    return self:tsOutput({ "get", "advertise-exit-node" }) == "true"
end

function TailscalePlugin:uninstallTailscale()
    UIManager:show(InfoMessage:new{
        text = _("Uninstalling Tailscale..."),
        timeout = 2,
    })
    -- Nothing must be left polling once the binaries are gone.
    self:stopLoginPolling()
    self:execUninstallScript()
    -- The uninstall script knows bin/ and /tmp; the private state dirs are ours.
    for _, dir in ipairs(PRIVATE_STATE_DIRS) do
        os.execute("rm -rf " .. self:shellQuote(dir) .. " 2>/dev/null")
    end
    UIManager:show(InfoMessage:new{
        text = _("Tailscale removed.\nRestart KOReader to finish."),
        timeout = 3,
    })
end

return TailscalePlugin
