-- Plays a Mechvibes "multi" sound pack for one keyboard and one mouse, read through evdev.
local ffi = require("ffi")
local C = ffi.C

local devices = { "Pebble K380s", "LOGI M240 Mouse" }
local pack = "/home/me/.local/share/keysounds" -- not in the repo: licensed for personal use
local server = "unix:/run/user/1000/pulse/native"
local volume = 1

ffi.cdef [[
int open(const char *path, int flags);
int close(int fd);
int ioctl(int fd, unsigned long request, ...);
ssize_t read(int fd, void *buffer, size_t size);
struct pollfd { int fd; short events, revents; };
int poll(struct pollfd *fds, unsigned long count, int timeout);
int inotify_init1(int flags);
int inotify_add_watch(int fd, const char *path, uint32_t mask);
int prctl(int option, unsigned long value);
struct input_event { long sec, usec; uint16_t type, code; int32_t value; };
struct input_mask { uint32_t type, codes_size; uint64_t codes_ptr; };

typedef struct { int format; uint32_t rate; uint8_t channels; } pa_sample_spec;
typedef struct { uint32_t maxlength, tlength, prebuf, minreq, fragsize; } pa_buffer_attr;
typedef struct pa_simple pa_simple;
pa_simple *pa_simple_new(const char *server, const char *name, int direction, const char *device,
    const char *stream, const pa_sample_spec *spec, const void *map, const pa_buffer_attr *attr, int *error);
int pa_simple_write(pa_simple *s, const void *data, size_t size, int *error);
void pa_simple_free(pa_simple *s);
]]
local pulse = ffi.load("libpulse-simple.so.0")

-- PR_SET_DUMPABLE = 0: other processes of this user can't ptrace this one or
-- take its keyboard descriptor, whatever kernel.yama.ptrace_scope is.
assert(C.prctl(4, 0) == 0)

-- Sounds

local rate = 44100
local chunk = 220 -- frames, 5 ms

local function read_all(path)
    local file = assert(io.open(path, "rb"))
    local data = file:read("*a")
    file:close()
    return data
end

-- Mono 16 or 32 bit integer PCM, which is what this pack has.
local function load_wav(path)
    local data = read_all(path)
    assert(data:sub(1, 4) == "RIFF" and data:sub(9, 12) == "WAVE", path)
    local function u32(at) return tonumber(ffi.cast("const uint32_t *", ffi.cast("const char *", data) + at - 1)[0]) end
    local at, bits, from = 13, nil, nil
    while at + 8 <= #data do
        local id, size = data:sub(at, at + 3), u32(at + 4)
        if id == "fmt " then
            local tag, channels = data:byte(at + 8), data:byte(at + 10)
            bits, from = data:byte(at + 22), u32(at + 12)
            assert((tag == 1 or tag == 0xfe) and channels == 1 and (bits == 16 or bits == 32), path .. ": unsupported format")
        elseif id == "data" then
            size = math.min(size, #data - at - 7)
            local source = ffi.cast(bits == 16 and "const int16_t *" or "const int32_t *", ffi.cast("const char *", data) + at + 7)
            local count, scale = size / (bits / 8), 2 ^ (bits - 1)
            local length = math.floor(count * rate / from)
            local frames = ffi.new("float[?]", length)
            for i = 0, length - 1 do frames[i] = source[math.floor(i * from / rate)] / scale end
            return { frames = frames, length = length }
        end
        at = at + 8 + size + size % 2
    end
    error(path .. ": no data")
end

local loaded = {}
local function sound(name)
    loaded[name] = loaded[name] or load_wav(pack .. "/" .. name)
    return loaded[name]
end

-- Packs number the main block as evdev does, and the other keys their own way.
local pack_code = {
    [96] = 3612, [97] = 3613, [98] = 3637, [99] = 3639, [100] = 3640, [102] = 3655, [103] = 57416,
    [104] = 3657, [105] = 57419, [106] = 57421, [107] = 3663, [108] = 57424, [109] = 3665, [110] = 3666,
    [111] = 3667, [119] = 3653, [125] = 3675, [126] = 3676, [127] = 3677,
}
local config = read_all(pack .. "/config.json")
local default = sound(assert(config:match('"sound"%s*:%s*"([^"]+)"')))
local sounds = {}
for code, name in config:gmatch('"(%d+)"%s*:%s*"([^"]+)"') do sounds[tonumber(code)] = sound(name) end

local mouse_down, mouse_up = sound("mouse0.wav"), sound("mouse1.wav")

local stream
local voices = {}
local mix = ffi.new("float[?]", chunk)
local bytes = ffi.sizeof(mix)
local failure = ffi.new("int[1]")

local function play(sound)
    -- Connecting on a key press needs no ordering against login or PipeWire.
    if not stream then
        local spec = ffi.new("pa_sample_spec", 5, rate, 1) -- PA_SAMPLE_FLOAT32LE
        -- 15 ms queued at most. prebuf > 0 restarts playback after an idle gap.
        local attr = ffi.new("pa_buffer_attr", -1, 3 * bytes, bytes, bytes, -1)
        local new = pulse.pa_simple_new(server, "keysounds", 1, nil, "keys", spec, nil, attr, failure)
        if new == nil then return end
        stream = new
    end
    voices[#voices + 1] = { sound = sound, at = 0 }
end

local function write_chunk()
    ffi.fill(mix, bytes)
    for i = #voices, 1, -1 do
        local voice = voices[i]
        local frames, at = voice.sound.frames, voice.at
        local count = math.min(chunk, voice.sound.length - at)
        for j = 0, count - 1 do mix[j] = mix[j] + frames[at + j] * volume end
        voice.at = at + count
        if voice.at >= voice.sound.length then table.remove(voices, i) end
    end
    -- Waits while the queue is full, which paces the loop during a sound.
    if pulse.pa_simple_write(stream, mix, bytes, failure) < 0 then
        pulse.pa_simple_free(stream)
        stream, voices = nil, {}
    end
end

-- value: 1 pressed, 0 released, 2 held and repeating
local function on_key(code, value)
    if code >= 0x110 and code <= 0x117 then -- BTN_LEFT to BTN_TASK
        play(value == 1 and mouse_down or mouse_up)
    elseif value == 1 then
        play(sounds[pack_code[code] or code] or default)
    end
end

-- Devices

local nonblock_cloexec = 0x80800
local watch = C.inotify_init1(nonblock_cloexec)
-- IN_CREATE | IN_ATTRIB: udev makes the node readable after creating it.
assert(watch >= 0 and C.inotify_add_watch(watch, "/dev/input", 0x104) >= 0)

-- Only EV_KEY (bit 1), so mouse movement doesn't wake this program.
local wanted_types = ffi.new("uint64_t[1]", 2)
local mask = ffi.new("struct input_mask", 0, 8, ffi.cast("uintptr_t", wanted_types))

local function open_device(name)
    for device in (read_all("/proc/bus/input/devices") .. "\n"):gmatch("(.-)\n\n") do
        local event = device:match("\nH: Handlers=[^\n]*(event%d+)")
        if event and device:find('\nN: Name="' .. name .. '"\n', 1, true) then
            local fd = C.open("/dev/input/" .. event, nonblock_cloexec)
            if fd >= 0 then C.ioctl(fd, 0x40104593, mask) end -- EVIOCSMASK
            return fd
        end
    end
    return -1
end

local fds = ffi.new("struct pollfd[?]", 1 + #devices)
fds[0].fd, fds[0].events = watch, 1
for i, name in ipairs(devices) do
    fds[i].fd, fds[i].events = open_device(name), 1 -- poll skips a negative fd
end
local events = ffi.new("struct input_event[64]")
local notices = ffi.new("char[4096]")

while true do
    C.poll(fds, 1 + #devices, #voices > 0 and 0 or -1)
    for i, name in ipairs(devices) do
        if fds[i].revents ~= 0 then
            local size = tonumber(C.read(fds[i].fd, events, ffi.sizeof(events)))
            if size <= 0 then -- unplugged or disconnected
                C.close(fds[i].fd)
                fds[i].fd = open_device(name)
            end
            for j = 0, size / 24 - 1 do
                if events[j].type == 1 and events[j].value ~= 2 then on_key(events[j].code, events[j].value) end
            end
        end
    end
    if fds[0].revents ~= 0 then
        while C.read(watch, notices, 4096) > 0 do end
        for i, name in ipairs(devices) do
            if fds[i].fd < 0 then fds[i].fd = open_device(name) end
        end
    end
    if #voices > 0 then write_chunk() end
end
