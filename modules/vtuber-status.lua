-- The VTuber setup's state as systemd has it, and its tray item
-- (modules/vtuber.nix), through libsystemd's sd-bus.
--
-- Usage: vtuber-status get|settle TARGET UNIT...
--        vtuber-status tray CLI TARGET UNIT...
--
--   get     prints the setup's state line now
--   settle  prints it once the setup is off or failed, waiting for that
--   tray    a StatusNotifierItem with a com.canonical.dbusmenu menu; its
--           actions run CLI (the `vtuber` command)
--
-- The state line is "STATE[ STATUS]". STATE, from the setup's target and its
-- other units (the parts, and their window units):
--   off       none of them runs, and none failed in its last run
--   failed    none of them runs, and one failed in its last run
--   starting  the target's start job is under way
--   running   the target is active
--   stopping  units are still up, but the target is not, nor starting
-- STATUS is the status text (sd_notify STATUS=) of the first unit that is
-- starting, if it has one: what startup waits for.
--
-- Event-driven: systemd sends a client its unit signals once the client has
-- called Subscribe, for as long as the client stays connected.

local ffi = require("ffi")

-- sd-bus calls back into Lua from inside sd_bus_process, which LuaJIT
-- allows only from code it hasn't compiled.
jit.off()

ffi.cdef([[
typedef struct sd_bus sd_bus;
typedef struct sd_bus_message sd_bus_message;
typedef struct sd_bus_slot sd_bus_slot;
typedef struct {
  const char *name;
  const char *message;
  int _need_free;
} sd_bus_error;
typedef int (*sd_bus_message_handler_t)(sd_bus_message *m, void *userdata, sd_bus_error *ret_error);

int sd_bus_open_user(sd_bus **ret);
int sd_bus_process(sd_bus *bus, sd_bus_message **ret);
int sd_bus_wait(sd_bus *bus, uint64_t timeout_usec);
int sd_bus_request_name(sd_bus *bus, const char *name, uint64_t flags);
int sd_bus_add_object(sd_bus *bus, sd_bus_slot **slot, const char *path,
                      sd_bus_message_handler_t callback, void *userdata);
int sd_bus_match_signal(sd_bus *bus, sd_bus_slot **ret, const char *sender, const char *path,
                        const char *interface, const char *member,
                        sd_bus_message_handler_t callback, void *userdata);
int sd_bus_message_new_method_call(sd_bus *bus, sd_bus_message **m, const char *destination,
                                   const char *path, const char *interface, const char *member);
int sd_bus_message_new_method_return(sd_bus_message *call, sd_bus_message **m);
int sd_bus_message_new_signal(sd_bus *bus, sd_bus_message **m, const char *path,
                              const char *interface, const char *member);
int sd_bus_call(sd_bus *bus, sd_bus_message *m, uint64_t usec, sd_bus_error *ret_error,
                sd_bus_message **reply);
int sd_bus_call_async(sd_bus *bus, sd_bus_slot **slot, sd_bus_message *m,
                      sd_bus_message_handler_t callback, void *userdata, uint64_t usec);
int sd_bus_send(sd_bus *bus, sd_bus_message *m, uint64_t *cookie);
sd_bus_message *sd_bus_message_unref(sd_bus_message *m);
int sd_bus_message_get_type(sd_bus_message *m, uint8_t *type);
const char *sd_bus_message_get_path(sd_bus_message *m);
const char *sd_bus_message_get_interface(sd_bus_message *m);
const char *sd_bus_message_get_member(sd_bus_message *m);
int sd_bus_message_append_basic(sd_bus_message *m, char type, const void *p);
int sd_bus_message_append_array(sd_bus_message *m, char type, const void *ptr, size_t size);
int sd_bus_message_open_container(sd_bus_message *m, char type, const char *contents);
int sd_bus_message_close_container(sd_bus_message *m);
int sd_bus_message_read_basic(sd_bus_message *m, char type, void *p);
int sd_bus_message_enter_container(sd_bus_message *m, char type, const char *contents);
int sd_bus_message_exit_container(sd_bus_message *m);
int sd_bus_message_skip(sd_bus_message *m, const char *types);
void sd_bus_error_free(sd_bus_error *e);
char *strerror(int errnum);
]])

local sd = ffi.load("@libsystemd@")

local SYSTEMD = "org.freedesktop.systemd1"
local MANAGER_PATH = "/org/freedesktop/systemd1"
local MANAGER = "org.freedesktop.systemd1.Manager"
local UNIT = "org.freedesktop.systemd1.Unit"
local SERVICE = "org.freedesktop.systemd1.Service"
local PROPERTIES = "org.freedesktop.DBus.Properties"
local INTROSPECTABLE = "org.freedesktop.DBus.Introspectable"
local ITEM_PATH = "/StatusNotifierItem"
local ITEM = "org.kde.StatusNotifierItem"
local MENU_PATH = "/MenuBar"
local MENU = "com.canonical.dbusmenu"
local WATCHER = "org.kde.StatusNotifierWatcher"
local FOREVER = 0xFFFFFFFFFFFFFFFFULL
local METHOD_CALL = 1
local MENU_WINDOWS, MENU_SETUP = 1, 2

local function fail(message)
  io.stderr:write("vtuber-status: ", message, "\n")
  os.exit(1)
end

local function check(r, what)
  if r < 0 then
    fail(what .. ": " .. ffi.string(ffi.C.strerror(-r)))
  end
  return r
end

local function owned(m)
  return ffi.gc(m, sd.sd_bus_message_unref)
end

-- Message writing and reading. Types are D-Bus type characters.

local append = {}

function append.string(m, t, value)
  check(sd.sd_bus_message_append_basic(m, t:byte(), value), "appending")
end

function append.number(m, t, value)
  local box = ffi.new(t == "u" and "uint32_t[1]" or "int32_t[1]", value)
  check(sd.sd_bus_message_append_basic(m, t:byte(), box), "appending")
end

function append.boolean(m, value)
  append.number(m, "b", value and 1 or 0)
end

function append.open(m, t, contents)
  check(sd.sd_bus_message_open_container(m, t:byte(), contents), "opening a container")
end

function append.close(m)
  check(sd.sd_bus_message_close_container(m), "closing a container")
end

-- A variant of signature `signature` holding what `write(m)` appends.
function append.variant(m, signature, write)
  append.open(m, "v", signature)
  write(m)
  append.close(m)
end

local read = {}

function read.string(m, t)
  local box = ffi.new("const char *[1]")
  local r = check(sd.sd_bus_message_read_basic(m, t:byte(), box), "reading")
  return r > 0 and ffi.string(box[0]) or nil
end

function read.number(m, t)
  local box = ffi.new(t == "u" and "uint32_t[1]" or "int32_t[1]")
  local r = check(sd.sd_bus_message_read_basic(m, t:byte(), box), "reading")
  return r > 0 and tonumber(box[0]) or nil
end

-- Bus

local bus_box = ffi.new("sd_bus *[1]")
check(sd.sd_bus_open_user(bus_box), "connecting to the session bus")
local bus = bus_box[0]

-- Callbacks stay referenced for as long as the bus may call them.
local callbacks = {}

local function callback(fn)
  local c = ffi.cast("sd_bus_message_handler_t", function(m, _, _)
    local ok, result = pcall(fn, m)
    if not ok then
      fail(tostring(result))
    end
    return result or 0
  end)
  table.insert(callbacks, c)
  return c
end

local function new_call(destination, path, interface, member)
  local box = ffi.new("sd_bus_message *[1]")
  check(sd.sd_bus_message_new_method_call(bus, box, destination, path, interface, member), "creating a call")
  return owned(box[0])
end

-- Calls `m`; the reply.
local function call(m, what)
  local error = ffi.new("sd_bus_error")
  local reply = ffi.new("sd_bus_message *[1]")
  local r = sd.sd_bus_call(bus, m, 0, error, reply)
  if r < 0 then
    local message = error.message ~= nil and ffi.string(error.message) or ffi.string(ffi.C.strerror(-r))
    sd.sd_bus_error_free(error)
    fail(what .. ": " .. message)
  end
  return owned(reply[0])
end

local function send(m)
  check(sd.sd_bus_send(bus, m, nil), "sending")
end

local function signal(path, interface, member, write)
  local box = ffi.new("sd_bus_message *[1]")
  check(sd.sd_bus_message_new_signal(bus, box, path, interface, member), "creating a signal")
  local m = owned(box[0])
  if write then
    write(m)
  end
  send(m)
end

-- systemd

local mode, cli = arg[1], nil
local first = 2
if mode == "tray" then
  cli, first = arg[2], 3
elseif mode ~= "get" and mode ~= "settle" then
  mode = nil
end
local units = { select(first, unpack(arg)) }
if mode == nil or #units < 2 then
  io.stderr:write("usage: vtuber-status get|settle TARGET UNIT...\n",
    "       vtuber-status tray CLI TARGET UNIT...\n")
  os.exit(2)
end
local target = units[1]

local paths, by_path, by_name = {}, {}, {}
for i, name in ipairs(units) do
  local m = new_call(SYSTEMD, MANAGER_PATH, MANAGER, "LoadUnit")
  append.string(m, "s", name)
  local path = read.string(call(m, "loading " .. name), "o")
  paths[i], by_path[path], by_name[name] = path, true, true
end

-- Property `name` of `interface` on unit `path`, of basic type `t`.
local function property(path, interface, name, t)
  local m = new_call(SYSTEMD, path, PROPERTIES, "Get")
  append.string(m, "s", interface)
  append.string(m, "s", name)
  local reply = call(m, name .. " of " .. path)
  check(sd.sd_bus_message_enter_container(reply, ("v"):byte(), t), "reading " .. name)
  if t == "(uo)" then
    -- Job: (id, path); id 0 when the unit has none.
    check(sd.sd_bus_message_enter_container(reply, ("r"):byte(), "uo"), "reading " .. name)
    return read.number(reply, "u")
  end
  return read.string(reply, t)
end

local state, status = nil, ""

-- Reads the setup's state; whether it changed.
local function read_state()
  local target_active = property(paths[1], UNIT, "ActiveState", "s")
  local target_job = property(paths[1], UNIT, "Job", "(uo)") ~= 0
  local up, job, deactivating, failed = false, false, false, false
  local new_status = ""
  for i = 2, #paths do
    local active = property(paths[i], UNIT, "ActiveState", "s")
    up = up or not (active == "inactive" or active == "failed")
    job = job or property(paths[i], UNIT, "Job", "(uo)") ~= 0
    deactivating = deactivating or active == "deactivating"
    failed = failed or active == "failed"
    if new_status == "" and active == "activating" then
      new_status = property(paths[i], SERVICE, "StatusText", "s")
    end
  end
  local new_state
  if target_job then
    -- A stop job on an inactive target, or a start job on an active one,
    -- has nothing to wait for: it is done at once.
    new_state = target_active == "active" and "stopping" or "starting"
  elseif target_active == "active" then
    new_state = deactivating and "stopping" or "running"
  elseif up or job then
    new_state = "stopping"
  else
    new_state = failed and "failed" or "off"
  end
  if new_state ~= "starting" then
    new_status = ""
  end
  new_status = new_status:gsub("[\r\n]", " ")
  local changed = new_state ~= state or new_status ~= status
  state, status = new_state, new_status
  return changed
end

local function print_state()
  io.stdout:write(state, status ~= "" and " " .. status or "", "\n")
  io.stdout:flush()
end

local function settled()
  return state == "off" or state == "failed"
end

local function up()
  return state == "starting" or state == "running"
end

if mode == "get" then
  read_state()
  print_state()
  os.exit(0)
end

-- Tray

-- Where the setup's windows are (hidden, here, elsewhere) as of the menu's
-- last look; "" when Hyprland couldn't tell.
local windows = ""
local revision = 1

local function quote(word)
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

-- Runs CLI with `args` in the background.
local function run(args)
  local words = { quote(cli) }
  for _, a in ipairs(args) do
    table.insert(words, quote(a))
  end
  os.execute(table.concat(words, " ") .. " </dev/null &")
end

-- Asks Hyprland's config where the setup's windows are; whether the answer
-- changed.
local function read_windows()
  local pipe = io.popen(quote(cli) .. " windows 2>/dev/null </dev/null")
  local answer = pipe and pipe:read("*l") or ""
  if pipe then
    pipe:close()
  end
  if answer ~= "hidden" and answer ~= "here" and answer ~= "elsewhere" then
    answer = ""
  end
  local changed = answer ~= windows
  windows = answer
  return changed
end

local function layout_updated()
  revision = revision + 1
  signal(MENU_PATH, MENU, "LayoutUpdated", function(m)
    append.number(m, "u", revision)
    append.number(m, "i", 0)
  end)
end

-- Left click: while the setup is up or starting, show its windows here, or
-- hide them when they already are; while it is off, start it.
local function activate()
  if up() then
    run({ "windows", "toggle" })
  elseif settled() then
    run({ "start" })
  end
end

local function clicked(id)
  if id == MENU_WINDOWS and up() and windows ~= "" then
    run({ "windows", windows == "here" and "hide" or "show" })
  elseif id == MENU_SETUP and state ~= "stopping" then
    run({ up() and "stop" or "start" })
  end
end

local function title()
  local text = "VTuber setup: " .. (state == "failed" and "off (failed)" or state)
  return status ~= "" and text .. ". " .. status or text
end

-- One IconPixmap entry: a disc of color `rgb`, hollowed into a ring when
-- `hole` (inner radius as a fraction of the outer) is nonzero.
-- StatusNotifierItem pixmaps are ARGB32 in network byte order.
local function append_disc(m, size, rgb, hole)
  local data = ffi.new("uint8_t[?]", size * size * 4)
  local outer = size * 0.4
  local inner, center = outer * hole, (size - 1) / 2
  for y = 0, size - 1 do
    for x = 0, size - 1 do
      local d = math.sqrt((x - center) ^ 2 + (y - center) ^ 2)
      -- Coverage of a one-pixel-wide edge, for antialiasing.
      local alpha = math.min(math.max(outer + 0.5 - d, 0), 1)
      if hole > 0 then
        alpha = alpha * math.min(math.max(d - inner + 0.5, 0), 1)
      end
      local p = (y * size + x) * 4
      data[p] = math.floor(255 * alpha + 0.5)
      data[p + 1], data[p + 2], data[p + 3] = rgb[1], rgb[2], rgb[3]
    end
  end
  append.open(m, "r", "iiay")
  append.number(m, "i", size)
  append.number(m, "i", size)
  check(sd.sd_bus_message_append_array(m, ("y"):byte(), data, size * size * 4), "appending")
  append.close(m)
end

local RED, AMBER, GREY = { 0xe5, 0x39, 0x35 }, { 0xff, 0xb3, 0x00 }, { 0x9e, 0x9e, 0x9e }

-- A solid disc while the setup is up or coming up, a ring while it is down
-- or going down; red for live, amber for in between, grey for off, a red
-- ring for failed.
local function append_icon(m)
  local rgb, hole = GREY, 0.55
  if state == "running" then
    rgb, hole = RED, 0
  elseif state == "starting" then
    rgb, hole = AMBER, 0
  elseif state == "stopping" then
    rgb = AMBER
  elseif state == "failed" then
    rgb = RED
  end
  append.open(m, "a", "(iiay)")
  for _, size in ipairs({ 16, 22, 24, 32, 48, 64 }) do
    append_disc(m, size, rgb, hole)
  end
  append.close(m)
end

-- Properties, by object path: name -> { signature, write(m) }.
local properties = {
  [ITEM_PATH] = {
    interface = ITEM,
    Category = { "s", function(m) append.string(m, "s", "ApplicationStatus") end },
    Id = { "s", function(m) append.string(m, "s", "vtuber") end },
    Title = { "s", function(m) append.string(m, "s", title()) end },
    Status = { "s", function(m) append.string(m, "s", "Active") end },
    WindowId = { "i", function(m) append.number(m, "i", 0) end },
    IconName = { "s", function(m) append.string(m, "s", "") end },
    IconPixmap = { "a(iiay)", append_icon },
    ToolTip = {
      "(sa(iiay)ss)",
      function(m)
        append.open(m, "r", "sa(iiay)ss")
        append.string(m, "s", "")
        append.open(m, "a", "(iiay)")
        append.close(m)
        append.string(m, "s", title())
        append.string(m, "s", "")
        append.close(m)
      end,
    },
    ItemIsMenu = { "b", function(m) append.boolean(m, false) end },
    Menu = { "o", function(m) append.string(m, "o", MENU_PATH) end },
  },
  [MENU_PATH] = {
    interface = MENU,
    Version = { "u", function(m) append.number(m, "u", 3) end },
    TextDirection = { "s", function(m) append.string(m, "s", "ltr") end },
    Status = { "s", function(m) append.string(m, "s", "normal") end },
    IconThemePath = {
      "as",
      function(m)
        append.open(m, "a", "s")
        append.close(m)
      end,
    },
  },
}

local INTROSPECTION = {
  [ITEM_PATH] = [[<node><interface name="org.kde.StatusNotifierItem">
<property name="Category" type="s" access="read"/>
<property name="Id" type="s" access="read"/>
<property name="Title" type="s" access="read"/>
<property name="Status" type="s" access="read"/>
<property name="WindowId" type="i" access="read"/>
<property name="IconName" type="s" access="read"/>
<property name="IconPixmap" type="a(iiay)" access="read"/>
<property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
<property name="ItemIsMenu" type="b" access="read"/>
<property name="Menu" type="o" access="read"/>
<method name="Activate"><arg type="i"/><arg type="i"/></method>
<method name="SecondaryActivate"><arg type="i"/><arg type="i"/></method>
<method name="ContextMenu"><arg type="i"/><arg type="i"/></method>
<method name="Scroll"><arg type="i"/><arg type="s"/></method>
<signal name="NewTitle"/><signal name="NewIcon"/><signal name="NewToolTip"/>
<signal name="NewStatus"><arg type="s"/></signal>
</interface></node>]],
  [MENU_PATH] = [[<node><interface name="com.canonical.dbusmenu">
<property name="Version" type="u" access="read"/>
<property name="TextDirection" type="s" access="read"/>
<property name="Status" type="s" access="read"/>
<property name="IconThemePath" type="as" access="read"/>
<method name="GetLayout"><arg type="i" direction="in"/><arg type="i" direction="in"/>
<arg type="as" direction="in"/><arg type="u" direction="out"/>
<arg type="(ia{sv}av)" direction="out"/></method>
<method name="GetGroupProperties"><arg type="ai" direction="in"/><arg type="as" direction="in"/>
<arg type="a(ia{sv})" direction="out"/></method>
<method name="GetProperty"><arg type="i" direction="in"/><arg type="s" direction="in"/>
<arg type="v" direction="out"/></method>
<method name="Event"><arg type="i" direction="in"/><arg type="s" direction="in"/>
<arg type="v" direction="in"/><arg type="u" direction="in"/></method>
<method name="EventGroup"><arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/></method>
<method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
<method name="AboutToShowGroup"><arg type="ai" direction="in"/><arg type="ai" direction="out"/>
<arg type="ai" direction="out"/></method>
<signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
<signal name="ItemsPropertiesUpdated"><arg type="a(ia{sv})"/><arg type="a(ias)"/></signal>
</interface></node>]],
}

-- The label and whether it is enabled, of menu item `id`.
local function item(id)
  if id == MENU_WINDOWS then
    local label = ({ here = "Hide", elsewhere = "Bring here", hidden = "Show" })[windows]
      or "Windows unavailable (no Hyprland)"
    return label, up() and windows ~= ""
  end
  return up() and "Stop" or "Start", state ~= "stopping"
end

local function append_entry(m, key, signature, write)
  append.open(m, "e", "sv")
  append.string(m, "s", key)
  append.variant(m, signature, write)
  append.close(m)
end

-- The properties (a{sv}) of menu item `id` (0: the root).
local function append_item_properties(m, id)
  append.open(m, "a", "{sv}")
  if id == 0 then
    append_entry(m, "children-display", "s", function(v) append.string(v, "s", "submenu") end)
  else
    local label, enabled = item(id)
    append_entry(m, "label", "s", function(v) append.string(v, "s", label) end)
    append_entry(m, "enabled", "b", function(v) append.boolean(v, enabled) end)
  end
  append.close(m)
end

-- (ia{sv}av) of menu item `id`, with its children if it is the root.
local function append_layout(m, id)
  append.open(m, "r", "ia{sv}av")
  append.number(m, "i", id)
  append_item_properties(m, id)
  append.open(m, "a", "v")
  if id == 0 then
    for child = MENU_WINDOWS, MENU_SETUP do
      append.variant(m, "(ia{sv}av)", function(v) append_layout(v, child) end)
    end
  end
  append.close(m)
  append.close(m)
end

local function reply(m, write)
  local box = ffi.new("sd_bus_message *[1]")
  check(sd.sd_bus_message_new_method_return(m, box), "creating a reply")
  local r = owned(box[0])
  if write then
    write(r)
  end
  send(r)
  return 1
end

-- Reads an array of int32 ("ai").
local function read_ids(m)
  local ids = {}
  check(sd.sd_bus_message_enter_container(m, ("a"):byte(), "i"), "reading")
  while true do
    local id = read.number(m, "i")
    if id == nil then
      break
    end
    table.insert(ids, id)
  end
  check(sd.sd_bus_message_exit_container(m), "reading")
  return ids
end

local function str(p)
  return p ~= nil and ffi.string(p) or nil
end

local methods = {
  [ITEM] = {
    Activate = function(m)
      activate()
      return reply(m)
    end,
    SecondaryActivate = reply,
    ContextMenu = reply,
    Scroll = reply,
  },
  [MENU] = {
    GetLayout = function(m)
      local parent = read.number(m, "i")
      if parent ~= 0 and parent ~= MENU_WINDOWS and parent ~= MENU_SETUP then
        return 0
      end
      if parent == 0 then
        read_windows()
      end
      return reply(m, function(r)
        append.number(r, "u", revision)
        append_layout(r, parent)
      end)
    end,
    GetGroupProperties = function(m)
      local ids = read_ids(m)
      if #ids == 0 then
        ids = { MENU_WINDOWS, MENU_SETUP }
      end
      return reply(m, function(r)
        append.open(r, "a", "(ia{sv})")
        for _, id in ipairs(ids) do
          if id == MENU_WINDOWS or id == MENU_SETUP then
            append.open(r, "r", "ia{sv}")
            append.number(r, "i", id)
            append_item_properties(r, id)
            append.close(r)
          end
        end
        append.close(r)
      end)
    end,
    GetProperty = function(m)
      local id, name = read.number(m, "i"), read.string(m, "s")
      if not (id == MENU_WINDOWS or id == MENU_SETUP) or not (name == "label" or name == "enabled") then
        return 0
      end
      local label, enabled = item(id)
      return reply(m, function(r)
        if name == "label" then
          append.variant(r, "s", function(v) append.string(v, "s", label) end)
        else
          append.variant(r, "b", function(v) append.boolean(v, enabled) end)
        end
      end)
    end,
    Event = function(m)
      local id, event = read.number(m, "i"), read.string(m, "s")
      if event == "clicked" then
        clicked(id)
      end
      return reply(m)
    end,
    EventGroup = function(m)
      check(sd.sd_bus_message_enter_container(m, ("a"):byte(), "(isvu)"), "reading")
      while check(sd.sd_bus_message_enter_container(m, ("r"):byte(), "isvu"), "reading") > 0 do
        local id, event = read.number(m, "i"), read.string(m, "s")
        check(sd.sd_bus_message_skip(m, "vu"), "reading")
        check(sd.sd_bus_message_exit_container(m), "reading")
        if event == "clicked" then
          clicked(id)
        end
      end
      return reply(m, function(r)
        append.open(r, "a", "i")
        append.close(r)
      end)
    end,
    AboutToShow = function(m)
      local changed = read_windows()
      if changed then
        layout_updated()
      end
      return reply(m, function(r) append.boolean(r, changed) end)
    end,
    AboutToShowGroup = function(m)
      if read_windows() then
        layout_updated()
      end
      return reply(m, function(r)
        for _ = 1, 2 do
          append.open(r, "a", "i")
          append.close(r)
        end
      end)
    end,
  },
}

-- Method calls on the item's and the menu's objects.
local function on_object(m)
  local kind = ffi.new("uint8_t[1]")
  check(sd.sd_bus_message_get_type(m, kind), "reading")
  if kind[0] ~= METHOD_CALL then
    return 0
  end
  local path = str(sd.sd_bus_message_get_path(m))
  local interface, member = str(sd.sd_bus_message_get_interface(m)), str(sd.sd_bus_message_get_member(m))
  local own = properties[path]
  if interface == INTROSPECTABLE and member == "Introspect" then
    return reply(m, function(r) append.string(r, "s", INTROSPECTION[path]) end)
  end
  if interface == PROPERTIES and member == "Get" then
    local asked, name = read.string(m, "s"), read.string(m, "s")
    local p = asked == own.interface and name ~= "interface" and own[name]
    if not p then
      return 0
    end
    return reply(m, function(r) append.variant(r, p[1], p[2]) end)
  end
  if interface == PROPERTIES and member == "GetAll" then
    local asked = read.string(m, "s")
    return reply(m, function(r)
      append.open(r, "a", "{sv}")
      if asked == own.interface or asked == "" then
        for name, p in pairs(own) do
          if name ~= "interface" then
            append_entry(r, name, p[1], p[2])
          end
        end
      end
      append.close(r)
    end)
  end
  local handler = interface == own.interface and methods[interface][member]
  if not handler then
    return 0
  end
  return handler(m)
end

local item_name = ("org.kde.StatusNotifierItem-%d-1"):format(
  tonumber(io.open("/proc/self/stat"):read("*l"):match("^(%d+)")))

local function register()
  local m = new_call(WATCHER, "/StatusNotifierWatcher", WATCHER, "RegisterStatusNotifierItem")
  append.string(m, "s", item_name)
  -- Without a watcher yet this fails; its appearing registers again.
  check(sd.sd_bus_call_async(bus, nil, m, nil, nil, 0), "registering with the watcher")
end

-- systemd's signals

local function update()
  if not read_state() then
    return
  end
  if mode == "settle" then
    if settled() then
      print_state()
      os.exit(0)
    end
  elseif mode == "tray" then
    signal(ITEM_PATH, ITEM, "NewIcon")
    signal(ITEM_PATH, ITEM, "NewTitle")
    signal(ITEM_PATH, ITEM, "NewToolTip")
    layout_updated()
  end
end

-- Subscribed to the signals before the first look, so no change between the
-- two goes unseen.
check(sd.sd_bus_match_signal(bus, nil, SYSTEMD, nil, PROPERTIES, "PropertiesChanged",
  callback(function(m)
    if by_path[str(sd.sd_bus_message_get_path(m))] then
      update()
    end
  end), nil), "watching systemd")
check(sd.sd_bus_match_signal(bus, nil, SYSTEMD, MANAGER_PATH, MANAGER, nil,
  callback(function(m)
    local member = str(sd.sd_bus_message_get_member(m))
    if member == "Reloading" then
      update()
    elseif member == "JobNew" or member == "JobRemoved" then
      -- (id, job path, unit name[, result])
      read.number(m, "u")
      read.string(m, "o")
      if by_name[read.string(m, "s")] then
        update()
      end
    end
  end), nil), "watching systemd")
call(new_call(SYSTEMD, MANAGER_PATH, MANAGER, "Subscribe"), "subscribing to systemd's signals")

if mode == "tray" then
  local object = callback(on_object)
  check(sd.sd_bus_add_object(bus, nil, ITEM_PATH, object, nil), "adding the item")
  check(sd.sd_bus_add_object(bus, nil, MENU_PATH, object, nil), "adding the menu")
  check(sd.sd_bus_request_name(bus, item_name, 0), "requesting " .. item_name)
  check(sd.sd_bus_match_signal(bus, nil, "org.freedesktop.DBus", "/org/freedesktop/DBus",
    "org.freedesktop.DBus", "NameOwnerChanged",
    callback(function(m)
      local name, _, new_owner = read.string(m, "s"), read.string(m, "s"), read.string(m, "s")
      if name == WATCHER and new_owner ~= "" then
        register()
      end
    end), nil), "watching for the watcher")
end

read_state()
if mode == "settle" and settled() then
  print_state()
  os.exit(0)
end
if mode == "tray" then
  register()
end

while true do
  local r = check(sd.sd_bus_process(bus, nil), "processing the bus")
  if r == 0 then
    r = sd.sd_bus_wait(bus, FOREVER)
    if r < 0 and r ~= -4 then
      check(r, "waiting on the bus")
    end
  end
end
