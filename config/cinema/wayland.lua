local ffi = require("ffi")

ffi.cdef[[
struct wl_proxy;
struct wl_display;
struct wl_message;
struct wl_interface {
    const char *name;
    int version, method_count;
    const struct wl_message *methods;
    int event_count;
    const struct wl_message *events;
};
struct wl_message {
    const char *name, *signature;
    const struct wl_interface **types;
};
union wl_argument {
    int32_t i, f, h;
    uint32_t u, n;
    const char *s;
    struct wl_proxy *o;
    void *a;
};
typedef int (*wl_dispatcher_func_t)(const void *, void *, uint32_t, const struct wl_message *, union wl_argument *);
extern const struct wl_interface wl_registry_interface[1], wl_compositor_interface[1];
extern const struct wl_interface wl_shm_interface[1], wl_shm_pool_interface[1], wl_buffer_interface[1];
extern const struct wl_interface wl_output_interface[1], wl_surface_interface[1], wl_region_interface[1];
struct wl_display *wl_display_connect(const char *);
void wl_display_disconnect(struct wl_display *);
int wl_display_roundtrip(struct wl_display *);
int wl_display_prepare_read(struct wl_display *);
void wl_display_cancel_read(struct wl_display *);
int wl_display_read_events(struct wl_display *);
int wl_display_dispatch_pending(struct wl_display *);
int wl_display_flush(struct wl_display *);
int wl_display_get_fd(struct wl_display *);
int wl_display_get_error(struct wl_display *);
uint32_t wl_proxy_get_version(struct wl_proxy *);
int wl_proxy_add_dispatcher(struct wl_proxy *, wl_dispatcher_func_t, const void *, void *);
struct wl_proxy *wl_proxy_marshal_array_flags(struct wl_proxy *, uint32_t,
    const struct wl_interface *, uint32_t, uint32_t, union wl_argument *);
int memfd_create(const char *, unsigned int);
ssize_t write(int, const void *, size_t);
int close(int);
]]

local lib = ffi.load("libwayland-client.so.0")
local core = {
    registry = lib.wl_registry_interface,
    wl_compositor = lib.wl_compositor_interface,
    wl_shm = lib.wl_shm_interface,
    pool = lib.wl_shm_pool_interface,
    buffer = lib.wl_buffer_interface,
    wl_output = lib.wl_output_interface,
    surface = lib.wl_surface_interface,
    region = lib.wl_region_interface,
}
local display, registry, compositor, shm, viewporter, layer_shell
local globals, outputs, buffers, listeners = {}, {}, {}, {}
local callback_error

-- Keep the request and event descriptions alive for libwayland's dispatch table.
local interfaces = {
    wp_viewporter = ffi.new("struct wl_interface[1]"),
    wp_viewport = ffi.new("struct wl_interface[1]"),
    zwlr_layer_shell_v1 = ffi.new("struct wl_interface[1]"),
    zwlr_layer_surface_v1 = ffi.new("struct wl_interface[1]"),
}
local definitions = {
    wp_viewporter = {
        requests = {
            {"destroy", ""},
            {"get_viewport", "no", {interfaces.wp_viewport, core.surface}},
        },
    },
    wp_viewport = {
        requests = {{"destroy", ""}, {"set_source", "ffff"}, {"set_destination", "ii"}},
    },
    zwlr_layer_shell_v1 = {
        requests = {
            {"get_layer_surface", "no?ous", {interfaces.zwlr_layer_surface_v1, core.surface, core.wl_output}},
        },
    },
    zwlr_layer_surface_v1 = {
        requests = {
            {"set_size", "uu"}, {"set_anchor", "u"}, {"set_exclusive_zone", "i"},
            {"set_margin", "iiii"}, {"set_keyboard_interactivity", "u"},
            {"get_popup", "o"}, {"ack_configure", "u"}, {"destroy", ""},
        },
        events = {{"configure", "uuu"}, {"closed", ""}},
    },
}
local metadata = {}
local function messages(list)
    if not list then return nil, 0 end
    local result = ffi.new("struct wl_message[?]", #list)
    for i, definition in ipairs(list) do
        local types = ffi.new("const struct wl_interface *[?]", math.max(1, #definition[2]))
        for j, interface in ipairs(definition[3] or {}) do types[j - 1] = interface end
        result[i - 1].name, result[i - 1].signature = definition[1], definition[2]
        result[i - 1].types = types
        metadata[#metadata + 1] = types
    end
    metadata[#metadata + 1] = result
    return result, #list
end
for name, iface in pairs(interfaces) do
    local definition = definitions[name]
    iface[0].name, iface[0].version = name, 1
    iface[0].methods, iface[0].method_count = messages(definition.requests)
    iface[0].events, iface[0].event_count = messages(definition.events)
end

local dispatcher = ffi.cast("wl_dispatcher_func_t", function(implementation, proxy, opcode, message, args)
    local handler = listeners[tostring(proxy)]
    if handler then
        local ok, failure = pcall(handler, opcode, args)
        if not ok then callback_error = tostring(failure); return -1 end
    end
    return 0
end)

local function listen(proxy, handler)
    listeners[tostring(ffi.cast("void *", proxy))] = handler
    if lib.wl_proxy_add_dispatcher(proxy, dispatcher, nil, nil) ~= 0 then
        error("Could not register a Wayland event listener.")
    end
end

local function marshal(proxy, opcode, iface, version, flags, signature, ...)
    local args = ffi.new("union wl_argument[?]", math.max(1, #signature))
    for i = 1, #signature do args[i - 1][signature:sub(i, i)] = select(i, ...) end
    return lib.wl_proxy_marshal_array_flags(proxy, opcode, iface, version, flags, args)
end

local function request(proxy, opcode, signature, ...)
    marshal(proxy, opcode, nil, lib.wl_proxy_get_version(proxy), 0, signature or "", ...)
end

local function create(proxy, opcode, iface, signature, ...)
    local object = marshal(proxy, opcode, iface, lib.wl_proxy_get_version(proxy), 0, signature, ...)
    if object == nil then error("Could not allocate a Wayland object.") end
    return object
end

local function destroy(proxy, opcode)
    listeners[tostring(ffi.cast("void *", proxy))] = nil
    marshal(proxy, opcode, nil, lib.wl_proxy_get_version(proxy), 1, "")
end

local function bind(id, iface, version)
    local proxy = marshal(registry, 0, iface, version, 0, "usun", id, iface[0].name, version, 0)
    if proxy == nil then error("Could not bind a Wayland interface.") end
    return proxy
end

local function dismiss(out)
    if not out.surface then return end
    destroy(out.viewport, 0)
    destroy(out.layer, 7)
    destroy(out.surface, 0)
    out.surface, out.viewport, out.layer, out.configured = nil, nil, nil, false
end

local function paint(out)
    if not out.configured then return end
    request(out.surface, 1, "oii", buffers[out.amount], 0, 0) -- attach
    request(out.surface, 2, "iiii", 0, 0, 0x7fffffff, 0x7fffffff) -- damage
    request(out.surface, 6) -- commit
end

local function show(out)
    out.surface = create(compositor, 0, core.surface, "n", 0)
    out.viewport = create(viewporter, 1, interfaces.wp_viewport, "no", 0, out.surface)
    local region = create(compositor, 1, core.region, "n", 0)
    request(out.surface, 5, "o", region) -- an empty input region lets the pointer through
    destroy(region, 0)
    out.layer = create(layer_shell, 0, interfaces.zwlr_layer_surface_v1, "noous", 0, out.surface, out.proxy, 3, "cinema")
    listen(out.layer, function(opcode, args)
        if opcode == 1 then dismiss(out); return end
        local width, height = tonumber(args[1].u), tonumber(args[2].u)
        request(out.layer, 6, "u", args[0].u) -- acknowledge configure
        if width > 0 and height > 0 then
            request(out.viewport, 2, "ii", width, height)
            out.configured = true
            paint(out)
        end
    end)
    request(out.layer, 1, "u", 15) -- anchor to all four edges
    request(out.layer, 2, "i", -1) -- cover the output, including reserved panel areas
    request(out.surface, 6) -- request the initial configure
end

local function apply(out, amount)
    if amount == out.amount then return end
    out.amount = amount
    if amount == 0 then dismiss(out)
    else
        if not out.surface then show(out) end
        paint(out)
    end
end

local function registry_event(opcode, args)
    local id = tonumber(args[0].u)
    if opcode == 0 then
        local name, version = ffi.string(args[1].s), tonumber(args[2].u)
        globals[name] = id
        if name == "wl_output" and version >= 4 then
            local out = { proxy = bind(id, core.wl_output, 4), amount = 0 }
            outputs[id] = out
            listen(out.proxy, function(event, data)
                if event == 4 then out.name = ffi.string(data[0].s) end
            end)
        end
    elseif outputs[id] then
        local out = outputs[id]
        dismiss(out)
        destroy(out.proxy, 0)
        outputs[id] = nil
    end
end

local M = {}
function M.open()
    -- Also retains the descriptions and their backing arrays for the FFI.
    assert(#metadata > 0 and definitions.wp_viewport)
    display = lib.wl_display_connect(nil)
    if display == nil then return "Could not connect to a Wayland display." end
    registry = create(ffi.cast("struct wl_proxy *", display), 1, core.registry, "n", 0)
    listen(registry, registry_event)
    if lib.wl_display_roundtrip(display) < 0 or callback_error then
        return callback_error or "Could not read Wayland display protocols."
    end
    for _, name in ipairs({"wl_compositor", "wl_shm", "wp_viewporter", "zwlr_layer_shell_v1"}) do
        if not globals[name] then return "This compositor does not offer " .. name .. "." end
    end
    compositor = bind(globals.wl_compositor, core.wl_compositor, 1)
    shm = bind(globals.wl_shm, core.wl_shm, 1)
    viewporter = bind(globals.wp_viewporter, interfaces.wp_viewporter, 1)
    layer_shell = bind(globals.zwlr_layer_shell_v1, interfaces.zwlr_layer_shell_v1, 1)
    listen(shm, function() end)
    local pixels = ffi.new("uint32_t[101]")
    for level = 0, 100 do pixels[level] = math.floor((level * 255 + 50) / 100) * 0x1000000 end
    local bytes = ffi.sizeof(pixels)
    local fd = ffi.C.memfd_create("cinema-opacity", 1)
    if fd < 0 then return "Could not allocate a Wayland pixel buffer." end
    if ffi.C.write(fd, pixels, bytes) ~= bytes then
        ffi.C.close(fd)
        return "Could not initialize the pixel buffer."
    end
    local pool = create(shm, 0, core.pool, "nhi", 0, fd, bytes)
    ffi.C.close(fd)
    for level = 0, 100 do
        local buffer = create(pool, 0, core.buffer, "niiiiu", 0, level * 4, 1, 1, 4, 0)
        buffers[level] = buffer
        listen(buffer, function() end)
    end
    destroy(pool, 1)
    if lib.wl_display_roundtrip(display) < 0 or callback_error then
        return callback_error or "Could not discover the connected monitors."
    end
end

function M.outputs()
    local found = {}
    for id, out in pairs(outputs) do if out.name then found[out.name] = id end end
    return found
end

function M.get(id)
    return outputs[id] and outputs[id].amount or -1
end

function M.set(id, amount)
    if id ~= 0 and not outputs[id] then return -1 end
    for output, out in pairs(outputs) do if id == 0 or output == id then apply(out, amount) end end
    return M.flush() and 0 or -1
end

function M.around(id, amount)
    if not outputs[id] then return -1 end
    apply(outputs[id], 0)
    for output, out in pairs(outputs) do if output ~= id and out.name then apply(out, amount) end end
    return M.flush() and 0 or -1
end

function M.flush()
    if lib.wl_display_flush(display) >= 0 then return true, false end
    return ffi.errno() == 11, true -- EAGAIN wants a writable descriptor.
end

function M.fd()
    return lib.wl_display_get_fd(display)
end

function M.prepare()
    while lib.wl_display_prepare_read(display) ~= 0 do
        if lib.wl_display_dispatch_pending(display) < 0 or callback_error then return false end
    end
    return true
end

function M.finish(readable)
    if readable then
        if lib.wl_display_read_events(display) < 0 then return false end
    else
        lib.wl_display_cancel_read(display)
    end
    return lib.wl_display_dispatch_pending(display) >= 0 and not callback_error
end

function M.close()
    if display ~= nil then lib.wl_display_disconnect(display); display = nil end
end

-- These C calls can dispatch Lua callbacks. Keep them outside JIT traces.
jit.off(M.open, true)
jit.off(M.prepare, true)
jit.off(M.finish, true)

return M
