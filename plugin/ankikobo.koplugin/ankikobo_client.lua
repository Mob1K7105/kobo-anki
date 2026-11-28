--[[--
Talks to the ankikobo helper program (Anki's own engine) over a Unix socket.

Why a Unix socket and not TCP: on a Kobo the loopback interface (127.0.0.1)
is down unless Wi-Fi is on, so a local TCP server can't even start.
LuaSocket in KOReader has no Unix socket support, so this uses the C calls
directly through LuaJIT's FFI.

Every step has a deadline, so a missing or stuck helper can never freeze
KOReader: at worst a request fails with an error message.

The helper is started on demand and quits by itself after a while without
requests. One request = one line of JSON, one reply = one line of JSON.
--]]

local ffi = require("ffi")
local bit = require("bit")
local JSON = require("json")
local logger = require("logger")
local time = require("ui/time")
local C = ffi.C
require("ffi/posix_h")

-- Private names (asm aliases) so these can't clash with other declarations
-- of connect/send that KOReader or another plugin may have made.
pcall(ffi.cdef, [[
struct ankikobo_sockaddr_un { unsigned short sun_family; char sun_path[108]; };
int ankikobo_connect(int, const void *, unsigned int) asm("connect");
long ankikobo_send(int, const void *, unsigned long, int) asm("send");
]])

local AF_UNIX = 1
local SOCK_STREAM = 1
local MSG_NOSIGNAL = 0x4000
local POLLIN, POLLOUT = 1, 4
local EINTR, EAGAIN = 4, 11

local Client = {
    socket_path = "/tmp/ankikobo.sock",
    idle = 600,        -- helper quits after this many idle seconds
    plugin_dir = nil,
    data_dir = nil,
}

function Client:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function Client:binary()
    return self.plugin_dir .. "/bin/ankikobo"
end

function Client:logPath()
    return self.data_dir .. "/helper.log"
end

local function errstr(e)
    return ffi.string(C.strerror(e))
end

local function msLeft(deadline)
    return math.max(0, math.floor(time.to_ms(deadline - time.now())))
end

local function sleepMs(ms)
    C.poll(nil, 0, ms)
end

--- Waits until fd is ready for `events` or the deadline passes.
local function waitFd(fd, events, deadline)
    local pfd = ffi.new("struct pollfd[1]")
    pfd[0].fd = fd
    pfd[0].events = events
    while true do
        local left = msLeft(deadline)
        local rc = C.poll(pfd, 1, left)
        if rc > 0 then return true end
        if rc == 0 or ffi.errno() ~= EINTR or left == 0 then return false end
    end
end

--- Sends one request. Returns reply table, or nil + error + not_running.
function Client:send(req, timeout)
    local deadline = time.now() + time.s(timeout or 30)
    local fd = C.socket(AF_UNIX, bit.bor(SOCK_STREAM, C.SOCK_NONBLOCK, C.SOCK_CLOEXEC), 0)
    if fd < 0 then
        return nil, "socket: " .. errstr(ffi.errno()), true
    end
    local addr = ffi.new("struct ankikobo_sockaddr_un")
    addr.sun_family = AF_UNIX
    ffi.copy(addr.sun_path, self.socket_path)

    -- connect; a full queue (EAGAIN) means the helper is busy: retry
    while C.ankikobo_connect(fd, addr, ffi.sizeof(addr)) ~= 0 do
        local e = ffi.errno()
        if (e == EAGAIN or e == EINTR) and msLeft(deadline) > 0 then
            sleepMs(20)
        else
            C.close(fd)
            if e == EAGAIN then return nil, "Anki helper is busy" end
            return nil, errstr(e), true   -- no helper listening
        end
    end

    -- send the request line
    local data = JSON.encode(req) .. "\n"
    local sent = 0
    while sent < #data do
        local n = C.ankikobo_send(fd, ffi.cast("const char *", data) + sent, #data - sent, MSG_NOSIGNAL)
        if n > 0 then
            sent = sent + n
        else
            local e = ffi.errno()
            if n < 0 and (e == EAGAIN or e == EINTR) and waitFd(fd, POLLOUT, deadline) then
                -- try again
            else
                C.close(fd)
                return nil, "could not send to Anki helper"
            end
        end
    end

    -- read until the end of the reply line
    local chunks = {}
    local buf = ffi.new("char[?]", 65536)
    local done = false
    while not done do
        local n = C.read(fd, buf, 65536)
        if n > 0 then
            local s = ffi.string(buf, n)
            table.insert(chunks, s)
            done = s:find("\n", 1, true) ~= nil
        elseif n == 0 then
            break -- helper closed the connection
        else
            local e = ffi.errno()
            if not ((e == EAGAIN or e == EINTR) and waitFd(fd, POLLIN, deadline)) then
                C.close(fd)
                return nil, msLeft(deadline) == 0 and "Anki helper took too long to answer"
                    or "no reply from Anki helper"
            end
        end
    end
    C.close(fd)

    local line = table.concat(chunks):match("^[^\n]*")
    if not line or line == "" then
        return nil, "no reply from Anki helper"
    end
    -- simple: JSON null becomes nil (by default it is a function, which
    -- counts as "true" in Lua)
    local decoded_ok, reply = pcall(JSON.decode, line, JSON.decode.simple)
    if not decoded_ok or type(reply) ~= "table" then
        return nil, "bad reply from Anki helper"
    end
    return reply
end

local function readFile(path, max)
    local f = io.open(path, "r")
    if not f then return "" end
    local s = f:read(max or 2000) or ""
    f:close()
    return s
end

--- Launches the helper in the background without waiting for it.
-- warm: also prepare the deck list and the last deck's queue right away.
function Client:spawn(warm)
    -- One shell, one fork of KOReader's (big) process. No chmod: files on the
    -- Kobo's FAT partition are always executable; see start() for the fallback.
    -- Start a fresh log here, not in the background shell, so waitReady
    -- can't read an old error before the shell gets to it. The previous
    -- one is kept as helper.log.old for troubleshooting.
    os.rename(self:logPath(), self:logPath() .. ".old")
    local f = io.open(self:logPath(), "w")
    if f then f:close() end
    local cmd = string.format("%q --dir %q serve --socket %q --idle %d%s >>%q 2>&1 &",
        self:binary(), self.data_dir, self.socket_path, self.idle,
        warm and " --warm" or "", self:logPath())
    logger.info("ankikobo: starting helper:", cmd)
    os.execute(cmd)
    self.spawned_at = time.now()
end

--- Waits until the helper answers: at most `seconds`, or up to 30 s while it
-- is up but busy opening the collection (a big one, on a slow Kobo).
-- Returns true, or false + error. Gives up at once if the helper reported an error.
function Client:waitReady(seconds)
    local started = time.now()
    local log = ""
    while true do
        local ok, _err, not_running = self:send({ cmd = "ping" }, 1)
        if ok then
            self.spawned_at = nil -- it's up; if it goes away later, start a new one
            return true
        end
        log = readFile(self:logPath())
        if log:find("rror") or log:find("denied") or log:find("not found")
                or log:find("No such file") or log:find("panicked") then
            break -- it started and gave up, or could not run at all
        end
        -- connected but no answer yet = alive and busy: allow more time
        local limit = not_running and (seconds or 8) or 30
        if time.to_s(time.since(started)) >= limit then break end
        sleepMs(50)
    end
    local msg = log:match('"error"%s*:%s*"(.-)"') or log
    if msg == "" then msg = "no answer" end
    return false, "Anki helper did not start: " .. msg
end

function Client:start(warm)
    -- don't launch a second copy if one was started a moment ago
    if not (self.spawned_at and time.to_s(time.since(self.spawned_at)) < 8) then
        self:spawn(warm)
    end
    local ok, err = self:waitReady(8)
    if not ok and err:find("ermission denied") then
        -- installed somewhere that keeps Unix permissions
        os.execute(string.format("chmod +x %q", self:binary()))
        self:spawn(warm)
        ok, err = self:waitReady(8)
    end
    return ok, err
end

--- Sends a request, starting the helper first if needed.
-- Returns reply table, or nil + error message.
function Client:call(req, timeout)
    local reply, err, not_running = self:send(req, timeout)
    if not reply and not_running then
        local ok, start_err = self:start(req.cmd == "decks")
        if not ok then return nil, start_err end
        reply, err = self:send(req, timeout)
    end
    if not reply then return nil, err end
    if reply.error then return nil, reply.error end
    return reply
end

--- Asks a running helper to close the collection and quit. Never starts one.
function Client:stop()
    self.spawned_at = nil
    self:send({ cmd = "quit" }, 5)
end

return Client
