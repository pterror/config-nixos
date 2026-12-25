local ffi = require("ffi")
local bit = require("bit")
local C = ffi.C

ffi.cdef[[
struct sockaddr_un { uint16_t sun_family; char sun_path[108]; };
struct cinema_ucred { int pid; unsigned int uid, gid; };
struct cinema_timeval { long seconds, microseconds; };
struct pollfd { int fd; short events, revents; };
unsigned int getuid(void);
int socket(int, int, int);
int bind(int, const void *, unsigned int);
int listen(int, int);
int connect(int, const void *, unsigned int);
int accept4(int, void *, unsigned int *, int);
int getsockopt(int, int, int, void *, unsigned int *);
int setsockopt(int, int, int, const void *, unsigned int);
int poll(struct pollfd *, unsigned long, int);
ssize_t recv(int, void *, size_t, int);
ssize_t send(int, const void *, size_t, int);
int close(int);
int fork(void);
int setsid(void);
int open(const char *, int, ...);
int dup2(int, int);
void _exit(int);
]]

local M = {}
local SOCK_CLOEXEC, SOCK_SEQPACKET = 0x80000, 5
local SOL_SOCKET, SO_PEERCRED = 1, 17
local POLLIN, POLLOUT, POLLERR = 1, 4, 0x38

local function address()
    local runtime = os.getenv("XDG_RUNTIME_DIR") or ""
    local display = os.getenv("WAYLAND_DISPLAY") or "wayland-0"
    if display:sub(1, 1) ~= "/" then display = runtime .. "/" .. display end
    local name = ("cinema-lua/%d/%s"):format(C.getuid(), display)
    -- Linux limits AF_UNIX names to 107 bytes plus the initial NUL.
    if #name >= 108 then
        local hash = 5381
        for i = 1, #name do hash = bit.tobit(hash * 33 + name:byte(i)) end
        name = ("cinema-lua/%d/%08x"):format(C.getuid(), bit.band(hash, 0x7fffffff))
    end
    local addr = ffi.new("struct sockaddr_un[1]")
    addr[0].sun_family = 1 -- AF_UNIX
    ffi.copy(addr[0].sun_path + 1, name, #name)
    return addr, ffi.offsetof("struct sockaddr_un", "sun_path") + 1 + #name
end

local function same_user(fd)
    local peer = ffi.new("struct cinema_ucred[1]")
    local length = ffi.new("unsigned int[1]", ffi.sizeof(peer))
    return C.getsockopt(fd, SOL_SOCKET, SO_PEERCRED, peer, length) == 0 and peer[0].uid == C.getuid()
end

local function timeout(fd)
    local duration = ffi.new("struct cinema_timeval[1]", {{3, 0}})
    C.setsockopt(fd, SOL_SOCKET, 20, duration, ffi.sizeof(duration)) -- SO_RCVTIMEO
    C.setsockopt(fd, SOL_SOCKET, 21, duration, ffi.sizeof(duration)) -- SO_SNDTIMEO
end

function M.open(server)
    local addr, length = address()
    local fd = C.socket(1, bit.bor(SOCK_SEQPACKET, SOCK_CLOEXEC), 0)
    if fd < 0 then return -ffi.errno() end
    if server then
        if C.bind(fd, addr, length) == 0 and C.listen(fd, 64) == 0 then return fd end
    elseif C.connect(fd, addr, length) == 0 then
        if same_user(fd) then timeout(fd); return fd end
        ffi.errno(13) -- EACCES
    end
    local failure = ffi.errno()
    C.close(fd)
    return -failure
end

function M.accept(server, wayland)
    local fds = ffi.new("struct pollfd[2]")
    fds[0].fd, fds[0].events = server, POLLIN
    fds[1].fd = -1
    if wayland then
        if not wayland.prepare() then return -1 end
        local ok, queued = wayland.flush()
        if not ok then wayland.finish(false); return -1 end
        fds[1].fd = wayland.fd()
        fds[1].events = queued and bit.bor(POLLIN, POLLOUT) or POLLIN
    end
    local count = C.poll(fds, 2, wayland and -1 or 3000)
    local failure = ffi.errno()
    if wayland then
        local readable = bit.band(fds[1].revents, POLLIN) ~= 0
        if not wayland.finish(readable) or bit.band(fds[1].revents, POLLERR) ~= 0 then return -1 end
    end
    if count < 0 then return failure == 4 and -2 or -1 end -- EINTR
    if count == 0 then return -1 end
    if bit.band(fds[0].revents, POLLIN) == 0 then return -2 end
    local client = C.accept4(server, nil, nil, SOCK_CLOEXEC)
    if client < 0 then return ffi.errno() == 4 and -2 or -1 end
    if not same_user(client) then C.close(client); return -2 end
    timeout(client)
    return client
end

function M.background()
    local child = C.fork()
    if child ~= 0 then return child < 0 and -ffi.errno() or 1 end
    if C.setsid() < 0 then C._exit(1) end
    local null = C.open("/dev/null", bit.bor(2, SOCK_CLOEXEC))
    if null < 0 then C._exit(1) end
    for fd = 0, 2 do if C.dup2(null, fd) < 0 then C._exit(1) end end
    if null > 2 then C.close(null) end
    return 0
end

function M.read(fd)
    local buffer = ffi.new("char[4096]")
    local count = C.recv(fd, buffer, ffi.sizeof(buffer), 0x20) -- MSG_TRUNC
    if count <= 0 or count > ffi.sizeof(buffer) then return nil end
    return ffi.string(buffer, count)
end

function M.write(fd, packet)
    return C.send(fd, packet, #packet, 0x4000) == #packet -- MSG_NOSIGNAL
end

return M
