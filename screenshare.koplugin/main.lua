--[[--
Screen share: mirror the KOReader screen live to a web browser over Wi-Fi.

How it works
  * Whenever KOReader refreshes part of the e-ink screen, we note the
    rectangle that changed. We hook UIManager:_refresh (normal widget
    repaints) and the Screen:refresh* methods (code that pokes the screen
    directly, e.g. fast pen-stroke drawing).
  * A small non-blocking HTTP server (LuaSocket, polled by UIManager every
    loop like the built-in HTTP inspector plugin) serves viewer.html and a
    /frame endpoint.
  * The viewer long-polls /frame?since=N. As soon as anything changed after
    version N we answer with the *current* pixels of the changed rectangles,
    8-bit grayscale, zlib-compressed when zlib is available.

Frame format (little endian):
  "KSS1" u32 version, u16 canvas_w, u16 canvas_h, u16 rect_count, u8 flags
  then the payload (zlib-compressed if flags & 1):
    per rect: u16 x, u16 y, u16 w, u16 h, w*h bytes of gray (0 = black)

@module koplugin.screenshare
--]]

local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local bit = require("bit")
local ffi = require("ffi")
local logger = require("logger")
local socket = require("socket")
local _ = require("gettext")
local T = require("ffi/util").template

local Screen = Device.screen
local band, rshift = bit.band, bit.rshift
local floor, ceil, max, min = math.floor, math.ceil, math.max, math.min

local DEFAULT_PORT = 8765
local HISTORY_MAX = 1024      -- dirty rectangles remembered, so a slow viewer can catch up
local MAX_RECTS = 16          -- above this many changed rectangles, send one bounding box
local LONG_POLL_SECONDS = 15  -- answer an idle /frame request after this long
local MAX_CONNECTIONS = 16
local IO_TIMEOUT_SECONDS = 30

-- zlib is optional: without it frames are just sent uncompressed.
local libz
do
    local ok, lib = pcall(function()
        require("ffi/zlib_h")
        if ffi.loadlib then return ffi.loadlib("z", 1) end
        return ffi.load("z")
    end)
    if ok then libz = lib else logger.info("ScreenShare: zlib unavailable, sending raw frames", lib) end
end

-- Module-level state. main.lua is loaded once per KOReader session, while a new
-- plugin instance is created every time you switch between the file browser and
-- a document, so the server lives here and keeps running across those switches.
local Share = {
    running = false,
    port = nil,
    server = nil,       -- object registered with UIManager:insertZMQ
    version = 0,        -- bumped for every dirty rectangle
    history = {},       -- { v = version, x0 =, y0 =, x1 =, y1 = }
    geom = nil,         -- "WxH" the last time we looked (rotation changes it)
    hooks_installed = false,
    plugin_path = nil,
}

---------------------------------------------------------------------------
-- Dirty rectangle tracking
---------------------------------------------------------------------------

local function markDirty(x, y, w, h)
    if not Share.running then return end
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    if not (x and y and w and h) then
        x, y, w, h = 0, 0, sw, sh
    end
    local x0, y0 = max(0, floor(x)), max(0, floor(y))
    local x1, y1 = min(sw, ceil(x + w)), min(sh, ceil(y + h))
    if x1 <= x0 or y1 <= y0 then return end
    Share.version = Share.version + 1
    local hist = Share.history
    hist[#hist + 1] = { v = Share.version, x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
    if #hist > HISTORY_MAX then table.remove(hist, 1) end
end

local function checkGeometry()
    local g = Screen:getWidth() .. "x" .. Screen:getHeight()
    if g ~= Share.geom then
        Share.geom = g
        markDirty() -- rotated: everyone needs a full frame
    end
end

local REFRESH_METHODS = {
    "refreshFull", "refreshPartial", "refreshNoMergePartial", "refreshFlashPartial",
    "refreshUI", "refreshNoMergeUI", "refreshFlashUI", "refreshFast", "refreshA2",
}

local function installHooks()
    if Share.hooks_installed then return end
    Share.hooks_installed = true

    -- Normal repaints: UIManager queues them here (region is in screen coordinates).
    local orig_refresh = UIManager._refresh
    UIManager._refresh = function(self, mode, region, dither)
        if mode and Share.running then
            if region then
                markDirty(region.x, region.y, region.w, region.h)
            else
                markDirty()
            end
        end
        return orig_refresh(self, mode, region, dither)
    end

    -- Direct refreshes. UIManager keeps its own references to the original
    -- functions, so wrapping these does not double-count its repaints.
    for _, name in ipairs(REFRESH_METHODS) do
        local orig = Screen[name]
        if type(orig) == "function" then
            Screen[name] = function(self, x, y, w, h, d)
                if Share.running then markDirty(x, y, w, h) end
                return orig(self, x, y, w, h, d)
            end
        end
    end
end

---------------------------------------------------------------------------
-- Capturing pixels
---------------------------------------------------------------------------

local function u16(n)
    return string.char(band(n, 0xFF), band(rshift(n, 8), 0xFF))
end

local function u32(n)
    return string.char(band(n, 0xFF), band(rshift(n, 8), 0xFF),
                       band(rshift(n, 16), 0xFF), band(rshift(n, 24), 0xFF))
end

-- Copies a screen rectangle (screen coordinates, already clamped) into 8-bit gray.
-- With scale 2, each output pixel is the darkest of a 2x2 block, so thin pen
-- strokes stay visible at half size.
-- Returns x, y, w, h in output coordinates plus the pixel string.
local function captureRect(r, scale, sw, sh)
    local ox0, oy0, ox1, oy1
    if scale == 2 then
        ox0, oy0 = floor(r.x0 / 2), floor(r.y0 / 2)
        ox1, oy1 = min(floor(sw / 2), ceil(r.x1 / 2)), min(floor(sh / 2), ceil(r.y1 / 2))
    else
        ox0, oy0, ox1, oy1 = r.x0, r.y0, r.x1, r.y1
    end
    local ow, oh = ox1 - ox0, oy1 - oy0
    if ow <= 0 or oh <= 0 then return nil end

    local sx, sy, sw_, sh_ = ox0 * scale, oy0 * scale, ow * scale, oh * scale
    -- blitFrom handles the screen's rotation, inversion and pixel format for us.
    local bb = Blitbuffer.new(sw_, sh_, Blitbuffer.TYPE_BB8)
    bb:blitFrom(Screen.bb, 0, 0, sx, sy, sw_, sh_)
    local src = ffi.cast("uint8_t*", bb.data)
    local stride = tonumber(bb.stride)

    local data
    if scale == 1 and stride == ow then
        data = ffi.string(src, ow * oh)
    else
        local out = ffi.new("uint8_t[?]", ow * oh)
        if scale == 1 then
            for row = 0, oh - 1 do
                ffi.copy(out + row * ow, src + row * stride, ow)
            end
        else
            for row = 0, oh - 1 do
                local a = src + (2 * row) * stride
                local b = a + stride
                local o = out + row * ow
                for col = 0, ow - 1 do
                    local c2 = 2 * col
                    local m = a[c2]
                    local v = a[c2 + 1]; if v < m then m = v end
                    v = b[c2];           if v < m then m = v end
                    v = b[c2 + 1];       if v < m then m = v end
                    o[col] = m
                end
            end
        end
        data = ffi.string(out, ow * oh)
    end
    bb:free()
    return ox0, oy0, ow, oh, data
end

-- Which rectangles changed after version `since`, clamped to the current screen.
local function collectRects(since, sw, sh)
    local full = { { x0 = 0, y0 = 0, x1 = sw, y1 = sh } }
    local hist = Share.history
    if since <= 0 or since > Share.version then return full end   -- new viewer, or KOReader restarted
    if #hist == 0 or hist[1].v > since + 1 then return full end    -- fell too far behind
    local rects = {}
    for i = #hist, 1, -1 do
        local r = hist[i]
        if r.v <= since then break end
        local x0, y0 = max(0, r.x0), max(0, r.y0)
        local x1, y1 = min(sw, r.x1), min(sh, r.y1)
        if x1 > x0 and y1 > y0 then
            rects[#rects + 1] = { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }
        end
    end
    if #rects > MAX_RECTS then
        local b = { x0 = sw, y0 = sh, x1 = 0, y1 = 0 }
        for _, r in ipairs(rects) do
            b.x0, b.y0 = min(b.x0, r.x0), min(b.y0, r.y0)
            b.x1, b.y1 = max(b.x1, r.x1), max(b.y1, r.y1)
        end
        rects = { b }
    end
    -- Oldest first, so newer pixels are drawn last (they are all current anyway).
    local n = #rects
    for i = 1, floor(n / 2) do rects[i], rects[n - i + 1] = rects[n - i + 1], rects[i] end
    return rects
end

local function compress(data)
    if not libz or #data < 256 then return nil end
    local bound = libz.compressBound(#data)
    local buf = ffi.new("uint8_t[?]", bound)
    local buflen = ffi.new("unsigned long[1]", bound)
    -- Level 1: e-ink screens are mostly flat white, so even the fastest level shrinks them a lot.
    if libz.compress2(buf, buflen, data, #data, 1) ~= 0 then return nil end
    return ffi.string(buf, buflen[0])
end

local function buildFrame(since, scale)
    local sw, sh = Screen:getWidth(), Screen:getHeight()
    local cw, ch = sw, sh
    if scale == 2 then cw, ch = floor(sw / 2), floor(sh / 2) end

    local parts, count = {}, 0
    if since ~= Share.version or since <= 0 then
        for _, r in ipairs(collectRects(since, sw, sh)) do
            local x, y, w, h, data = captureRect(r, scale, sw, sh)
            if x then
                count = count + 1
                parts[#parts + 1] = u16(x) .. u16(y) .. u16(w) .. u16(h)
                parts[#parts + 1] = data
            end
        end
    end
    local payload = table.concat(parts)
    local flags = 0
    local z = compress(payload)
    if z then payload, flags = z, 1 end
    return "KSS1" .. u32(Share.version) .. u16(cw) .. u16(ch) .. u16(count) .. string.char(flags) .. payload
end

---------------------------------------------------------------------------
-- Tiny non-blocking HTTP server
---------------------------------------------------------------------------

local function httpResponse(status, ctype, body)
    return table.concat{
        "HTTP/1.1 ", status, "\r\n",
        "Content-Type: ", ctype, "\r\n",
        "Content-Length: ", tostring(#body), "\r\n",
        "Cache-Control: no-store\r\n",
        "Access-Control-Allow-Origin: *\r\n",
        "Connection: close\r\n\r\n",
        body,
    }
end

local function loadViewer()
    local path = (Share.plugin_path or ".") .. "/viewer.html"
    local f = io.open(path, "rb")
    if not f then return nil end
    local html = f:read("*a")
    f:close()
    return html
end

local function jsonEscape(s)
    return (tostring(s):gsub('[%c"\\]', function(c) return string.format("\\u%04x", c:byte()) end))
end

local Server = {}
Server.__index = Server

function Server:reply(conn, status, ctype, body)
    conn.out = httpResponse(status, ctype, body)
    conn.pos = 1
    conn.state = "write"
end

function Server:route(conn, method, target)
    local path, query = target:match("^([^?]*)%??(.*)$")
    if method ~= "GET" then
        return self:reply(conn, "405 Method Not Allowed", "text/plain", "GET only\n")
    end
    if path == "/" or path == "/index.html" then
        local html = loadViewer()
        if html then
            self:reply(conn, "200 OK", "text/html; charset=utf-8", html)
        else
            self:reply(conn, "500 Internal Server Error", "text/plain", "viewer.html is missing from the plugin folder\n")
        end
    elseif path == "/frame" then
        conn.since = tonumber(query:match("since=(%d+)")) or 0
        conn.scale = (query:match("scale=(%d+)") == "2") and 2 or 1
        conn.deadline = socket.gettime() + LONG_POLL_SECONDS
        conn.state = "wait"
    elseif path == "/info" then
        checkGeometry()
        self:reply(conn, "200 OK", "application/json", string.format(
            '{"width":%d,"height":%d,"version":%d,"device":"%s","compressed":%s}',
            Screen:getWidth(), Screen:getHeight(), Share.version,
            jsonEscape(Device.model or "unknown"), libz and "true" or "false"))
    else
        self:reply(conn, "404 Not Found", "text/plain", "not found\n")
    end
end

-- Advances one connection; returns true when it is finished and can be closed.
function Server:step(conn, now)
    if conn.state == "read" then
        local data, err, partial = conn.sock:receive(4096)
        local chunk = data or partial
        if chunk and #chunk > 0 then conn.buf = conn.buf .. chunk end
        local head = conn.buf:match("^(.-)\r?\n\r?\n")
        if not head then
            if err == "closed" or #conn.buf > 16384 then return true end
            return now - conn.t0 > IO_TIMEOUT_SECONDS
        end
        local method, target = head:match("^(%u+)%s+(%S+)")
        self:route(conn, method, target or "/")
    end

    if conn.state == "wait" then
        checkGeometry()
        if Share.version ~= conn.since or conn.since <= 0 or now >= conn.deadline then
            self:reply(conn, "200 OK", "application/octet-stream", buildFrame(conn.since, conn.scale))
            conn.t0 = now
        else
            return false
        end
    end

    if conn.state == "write" then
        local last, err, partial_last = conn.sock:send(conn.out, conn.pos)
        local sent = last or partial_last
        if sent then conn.pos = sent + 1 end
        if conn.pos > #conn.out then return true end
        if err and err ~= "timeout" then return true end
        return now - conn.t0 > IO_TIMEOUT_SECONDS
    end
    return true
end

-- Called by UIManager on every loop iteration (at least every 50 ms while registered).
-- It is used as an iterator, so it must return nil: we never produce input events.
function Server:waitEvent()
    local now = socket.gettime()
    while #self.conns < MAX_CONNECTIONS do
        local client = self.sock:accept()
        if not client then break end
        client:settimeout(0)
        self.conns[#self.conns + 1] = { sock = client, buf = "", state = "read", t0 = now }
    end
    for i = #self.conns, 1, -1 do
        local conn = self.conns[i]
        local ok, finished = pcall(self.step, self, conn, now)
        if not ok then logger.warn("ScreenShare: request failed:", finished) end
        if not ok or finished then
            conn.sock:close()
            table.remove(self.conns, i)
        end
    end
    return nil
end

local function firewall(action, port)
    -- Kindles drop incoming connections by default; open (A) or close (D) our port,
    -- exactly like the built-in HTTP inspector plugin does.
    if not Device:isKindle() then return end
    os.execute(string.format(
        "iptables -%s INPUT -p tcp --dport %d -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT", action, port))
    os.execute(string.format(
        "iptables -%s OUTPUT -p tcp --sport %d -m conntrack --ctstate ESTABLISHED -j ACCEPT", action, port))
end

-- Also called by UIManager when KOReader exits.
function Server:stop()
    for _, conn in ipairs(self.conns) do pcall(conn.sock.close, conn.sock) end
    self.conns = {}
    pcall(self.sock.close, self.sock)
    if Share.server == self then
        Share.server = nil
        Share.running = false
        firewall("D", self.port)
        -- KOReader is quitting while in USB mode: give the port back to file transfer.
        if not self.stopping_by_us and Share.usb_mode and Share.usb_off then Share.usb_off() end
    end
end

local function startShare()
    if Share.running then return true end
    local port = tonumber(G_reader_settings:readSetting("screenshare_port")) or DEFAULT_PORT
    local sock, err = socket.bind("*", port)
    if not sock then return false, err, port end
    sock:settimeout(0)
    installHooks()
    firewall("A", port)
    Share.server = setmetatable({ sock = sock, conns = {}, port = port }, Server)
    UIManager:insertZMQ(Share.server)
    Share.port = port
    Share.history = {}
    Share.geom = nil
    Share.running = true
    markDirty()
    logger.info("ScreenShare: listening on port", port)
    return true
end

local function stopShare()
    local server = Share.server
    if server then
        UIManager:removeZMQ(server)
        server.stopping_by_us = true
        server:stop()
    end
    Share.running = false
end

local function localIP()
    -- "Connecting" a UDP socket sends nothing, but tells us which local address
    -- (i.e. the Wi-Fi one) would be used to reach the network.
    local udp = socket.udp()
    if udp then
        local ok = udp:setpeername("192.0.2.1", 9)
        local ip = ok and udp:getsockname()
        udp:close()
        if ip and ip ~= "0.0.0.0" then return ip end
    end
    local f = io.popen("ifconfig wlan0 2>/dev/null")
    if f then
        local out = f:read("*a") or ""
        f:close()
        return out:match("inet addr:(%d+%.%d+%.%d+%.%d+)") or out:match("inet (%d+%.%d+%.%d+%.%d+)")
    end
end

---------------------------------------------------------------------------
-- USB mode: the Kindle's firmware can already turn the USB port into a
-- network adapter (Amazon's volumd does it; USBNetLite just flips the same
-- switch). We do that ourselves, then give the Kindle a link-local address,
-- the same kind Windows/macOS give themselves when there is no DHCP server,
-- so the computer needs no setup.
---------------------------------------------------------------------------

local USB_IP = "169.254.15.244"
local Config = {
    usb_log = "/mnt/us/screenshare-usb.log",
    usb_timeout = 45,  -- seconds to wait for the switch to finish
}

local USB_ON_SCRIPT = [[
echo "== $(date) switching USB to network mode"
lipc-set-prop -i -- com.lab126.volumd useUsbForNetwork 1; echo "set useUsbForNetwork=1 rc=$?"
lipc-send-event -r 3 -d 2 com.lab126.hal usbUnconfigured; echo "usbUnconfigured rc=$?"
lipc-send-event -r 3 -d 2 com.lab126.hal usbPlugOut; echo "usbPlugOut rc=$?"
i=0
while [ $i -lt 20 ] && ! ifconfig usb0 >/dev/null 2>&1; do sleep 1; i=$((i+1)); done
echo "waited ${i}s for usb0"
ifconfig usb0 %s netmask 255.255.0.0 up; echo "ifconfig rc=$?"
ifconfig usb0
echo "-- modules"; lsmod 2>/dev/null | grep -iE "ether|rndis|ecm|ncm|gadget|storage|mtp"
echo "-- volumd"; lipc-get-prop -i -e -- com.lab126.volumd useUsbForNetwork
echo "== DONE"
]]

local USB_OFF_SCRIPT = [[
echo "== $(date) switching USB back to file transfer"
ifconfig usb0 down 2>/dev/null
lipc-set-prop -i -- com.lab126.volumd useUsbForNetwork 0; echo "set useUsbForNetwork=0 rc=$?"
lipc-send-event -r 3 -d 2 com.lab126.hal usbUnconfigured; echo "usbUnconfigured rc=$?"
lipc-send-event -r 3 -d 2 com.lab126.hal usbPlugOut; echo "usbPlugOut rc=$?"
echo "== DONE"
]]

-- Runs a script in the background (lipc calls retry with delays, and we must
-- not freeze KOReader meanwhile), appending its output to the log file.
local function runBackground(script)
    local f = io.open(Config.usb_log, "a")
    if f then f:close() end
    local tmp = os.tmpname()
    local sf = io.open(tmp, "w")
    sf:write(script)
    sf:close()
    os.execute(string.format("(sh '%s'; rm -f '%s') >> '%s' 2>&1 &", tmp, tmp, Config.usb_log))
end

Share.usb_off = function()
    runBackground(USB_OFF_SCRIPT)
    Share.usb_mode = false
end

local function readLogTail(marker)
    local f = io.open(Config.usb_log, "r")
    if not f then return "" end
    local all = f:read("*a") or ""
    f:close()
    local start = 1
    local pos = 0
    while true do
        local s = all:find(marker, pos + 1, true)
        if not s then break end
        start, pos = s, s
    end
    return all:sub(start)
end

---------------------------------------------------------------------------
-- Plugin (menu + gesture actions)
---------------------------------------------------------------------------

local ScreenShare = WidgetContainer:extend{
    name = "screenshare",
    is_doc_only = false,
}

function ScreenShare:init()
    Share.plugin_path = self.path
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
end

function ScreenShare:onDispatcherRegisterActions()
    Dispatcher:registerAction("screenshare_toggle", {
        category = "none", event = "ToggleScreenShare",
        title = _("Toggle screen share (Wi-Fi)"), general = true,
    })
    Dispatcher:registerAction("screenshare_usb_toggle", {
        category = "none", event = "ToggleScreenShareUSB",
        title = _("Toggle screen share (USB)"), general = true,
    })
end

function ScreenShare:showAddress()
    local url
    if Share.usb_mode then
        url = string.format("http://%s:%d", USB_IP, Share.port)
    else
        local ip = localIP()
        url = ip and string.format("http://%s:%d", ip, Share.port)
                  or string.format("http://<Kindle IP>:%d", Share.port)
    end
    local where = Share.usb_mode and _("On the computer this Kindle is plugged into, open:")
                                  or _("On a computer on the same Wi-Fi, open:")
    UIManager:show(InfoMessage:new{
        text = T(_("Screen share is on.\n\n%1\n\n%2"), where, url),
    })
end

local function showStartError(err, port)
    UIManager:show(InfoMessage:new{
        text = T(_("Could not start screen share on port %1:\n%2"), port, tostring(err)),
    })
end

function ScreenShare:start()
    local function go()
        local ok, err, port = startShare()
        if ok then self:showAddress() else showStartError(err, port) end
    end
    if NetworkMgr.runWhenConnected then
        NetworkMgr:runWhenConnected(go)
    else
        go()
    end
end

function ScreenShare:startUSB()
    if not Device:isKindle() and not Config.allow_usb_anywhere then
        UIManager:show(InfoMessage:new{ text = _("USB mode only works on Kindles.") })
        return
    end
    if Share.usb_busy then return end
    Share.usb_busy = true
    runBackground(string.format(USB_ON_SCRIPT, USB_IP))
    local waiting = InfoMessage:new{
        text = _("Switching the USB port to network mode…\n\nKeep the Kindle plugged into the computer. This takes about 10–20 seconds."),
    }
    UIManager:show(waiting)

    local started = socket.gettime()
    local function check()
        local log = readLogTail("switching USB to network mode")
        local done = log:find("== DONE", 1, true)
        if not done and socket.gettime() - started < Config.usb_timeout then
            UIManager:scheduleIn(1, check)
            return
        end
        Share.usb_busy = false
        UIManager:close(waiting)
        local has_ip = log:find("inet addr:" .. USB_IP, 1, true) or log:find("inet " .. USB_IP, 1, true)
        if not has_ip then
            UIManager:show(InfoMessage:new{
                text = T(_("USB network mode did not come up.\n\nTap \"Switch USB back to file transfer\", then send the log file screenshare-usb.log (in the Kindle's main folder) for a fix.\n\nLast output:\n%1"),
                    log:sub(-600)),
            })
            return
        end
        Share.usb_mode = true
        local ok, err, port = startShare()
        if ok then
            UIManager:show(InfoMessage:new{
                text = T(_("Screen share is on over USB.\n\nOn the computer, open:\n%1\n\nWindows can take up to a minute to set up the connection; the page connects by itself once it's ready.\n\nIf Windows shows the Kindle as a COM port instead of a network adapter, see the README."),
                    string.format("http://%s:%d", USB_IP, Share.port)),
            })
        else
            showStartError(err, port)
        end
    end
    UIManager:scheduleIn(1, check)
end

function ScreenShare:stopUSB(quiet)
    Share.usb_off()
    if not quiet then
        UIManager:show(InfoMessage:new{
            text = _("Switching USB back to file transfer.\n\nIf the computer doesn't see the Kindle's files, unplug the cable and plug it back in."),
        })
    end
end

function ScreenShare:stop()
    local was_usb = Share.usb_mode
    stopShare()
    if was_usb then
        self:stopUSB()
    else
        UIManager:show(InfoMessage:new{ text = _("Screen share stopped."), timeout = 2 })
    end
end

function ScreenShare:onToggleScreenShare()
    if Share.running then self:stop() else self:start() end
    return true
end

function ScreenShare:onToggleScreenShareUSB()
    if Share.running then self:stop() else self:startUSB() end
    return true
end

function ScreenShare:addToMainMenu(menu_items)
    menu_items.screenshare = {
        text = _("Screen share"),
        sorting_hint = "more_tools",
        sub_item_table = {
            {
                text = _("Start screen share over Wi-Fi"),
                enabled_func = function() return not Share.running and not Share.usb_busy end,
                callback = function() self:start() end,
            },
            {
                text = _("Start screen share over USB"),
                enabled_func = function() return not Share.running and not Share.usb_busy end,
                callback = function() self:startUSB() end,
            },
            {
                text = _("Stop screen share"),
                enabled_func = function() return Share.running end,
                callback = function() self:stop() end,
            },
            {
                text = _("Show address"),
                enabled_func = function() return Share.running end,
                callback = function() self:showAddress() end,
                separator = true,
            },
            {
                text = _("Switch USB back to file transfer"),
                help_text = _("Use this if the computer no longer sees the Kindle's files after using USB mode."),
                enabled_func = function() return not Share.usb_busy end,
                callback = function()
                    if Share.running and Share.usb_mode then stopShare() end
                    self:stopUSB()
                end,
            },
        },
    }
end

-- Exposed for tests.
ScreenShare._Share = Share
ScreenShare._Config = Config
ScreenShare._startShare = startShare
ScreenShare._stopShare = stopShare

return ScreenShare
