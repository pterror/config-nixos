-- The VTuber setup's windows (modules/vtuber.nix): the main window of each
-- of its windowed parts, identified when it opens (at startup, or when the
-- program recreates it) and recorded by address. Every other window --
-- dialogs, OBS's projectors and Stats, a program started by hand -- is an
-- ordinary window. The setup's windows are shown or hidden together: one
-- state of the setup, kept in a file, so it holds while no main window
-- exists (VTube Studio remapping its window) and across config reloads.
-- Shown, they float at their own size over the user's layout; hidden, they
-- are parked on a special workspace no key opens.
--
-- State, in the setup's runtime directory: "shown" while its windows are
-- shown (the setup's pre-start removes it); per part, in the part's runtime
-- directory, "active" from its unit's `prepare` step to its `release` step,
-- and "window", the address of its identified main window.
--
-- The Hyprland config loads this file and keeps what it returns as the
-- global `vtuber`; modules/vtuber.nix substitutes the @...@ values.

-- `text` as a literal in a window rule's regex.
local function regex_literal(text)
  return (text:gsub("[\\%[{%(%)%^%$%?%*%+|%.]", "\\%0"))
end

local workspace = "@workspace@"
local window_event = "@windowEvent@"
local rule_prefix = "@name@-hidden-"
local base = os.getenv("XDG_RUNTIME_DIR") .. "/@name@"
local shown_marker = base .. "/shown"
local slice = "/@slice@/"
local obs_version = "@obsVersion@"
-- `dir`: the part's runtime directory, under the setup's.
local parts = {
  { class = "@vtsClass@", titles = { "VTube Studio" }, dir = "@vtsDir@" },
  -- OBS's main window is titled "OBS [Studio ]VERSION - Profile: ..."
  -- (OBSBasic::UpdateTitleBar); its other parentless windows (projectors,
  -- Stats) are titled otherwise.
  { class = "@obsClass@", titles = { "OBS " .. obs_version, "OBS Studio " .. obs_version }, dir = "@obsDir@" },
}
for _, p in ipairs(parts) do
  p.dir = base .. "/" .. p.dir
  p.class_regex = "^" .. regex_literal(p.class) .. "$"
  local titles = {}
  for i, title in ipairs(p.titles) do
    titles[i] = regex_literal(title)
  end
  p.title_regex = "^(" .. table.concat(titles, "|") .. ")( .*)?$"
end
local by_class = {}
for _, p in ipairs(parts) do
  by_class[p.class] = p
end

-- Per part, parks its main window as it maps while the setup's
-- windows are hidden and that window isn't identified yet, so it
-- never flashes up where the user is: at startup, and when the
-- program recreates it. Disabled otherwise, so no later window
-- of the program ever meets it.
local rules = {}
for _, p in ipairs(parts) do
  rules[p] = hl.window_rule({
    name = rule_prefix .. p.class,
    enabled = false,
    match = {
      class = p.class_regex,
      title = p.title_regex,
      transient = false,
      modal = false,
      dialog = false,
    },
    workspace = workspace .. " silent",
  })
end

local self = {}

local function read(path)
  local f = io.open(path)
  if not f then
    return nil
  end
  local text = f:read("a")
  f:close()
  return text
end

local function exists(path)
  local f = io.open(path)
  if f then
    f:close()
  end
  return f ~= nil
end

local function active(p)
  return exists(p.dir .. "/active")
end

local function setup_active()
  for _, p in ipairs(parts) do
    if active(p) then
      return true
    end
  end
  return false
end

function self.shown()
  return setup_active() and exists(shown_marker)
end

local function set_shown(shown)
  if shown then
    local f = io.open(shown_marker, "w")
    if f then
      f:close()
    end
  else
    os.remove(shown_marker)
  end
end

-- The cgroup (v2) path of process `pid`, or nil.
local function cgroup_of(pid)
  local text = read("/proc/" .. pid .. "/cgroup")
  return text and text:match("0::([^\n]*)")
end

-- Whether process `pid` is in the setup's slice, where all of its
-- parts run. Hyprland takes a window's pid from its client's
-- socket (X11: through XWayland's X-Resource extension), not
-- from what the client claims; 0 when it couldn't.
local function in_setup(pid)
  if pid == nil or pid <= 0 then
    return false
  end
  local cgroup = cgroup_of(pid)
  return cgroup ~= nil and cgroup:find(slice, 1, true) ~= nil
end

local function title_matches(p, title)
  for _, prefix in ipairs(p.titles) do
    if title:sub(1, #prefix) == prefix then
      local rest = title:sub(#prefix + 1)
      if rest == "" or rest:sub(1, 1) == " " then
        return true
      end
    end
  end
  return false
end

-- Whether `w` is the main window of one of the setup's parts:
-- the part's class and main-window title, not transient, modal
-- or a dialog, and of a process in the setup's slice.
local function is_main_window(w)
  local p = by_class[w.class]
  return p ~= nil and title_matches(p, w.title)
    and not (w.transient or w.modal or w.dialog)
    and in_setup(w.pid)
end

local function identified(p)
  return (read(p.dir .. "/window") or ""):match("^(%S+)")
end

-- Replaced whole (written aside, then renamed over), so the
-- setup's steps never read it half written.
local function save(p, address)
  local path = p.dir .. "/window"
  if address == nil then
    os.remove(path)
    return
  end
  local temporary = path .. ".new"
  local f = io.open(temporary, "w")
  if f then
    f:write(address, "\n")
    f:close()
    os.rename(temporary, path)
  end
end

local function window_at(address)
  for _, w in ipairs(hl.get_windows()) do
    if w.address == address then
      return w
    end
  end
  return nil
end

local function window_of(p)
  local address = identified(p)
  return address and window_at(address)
end

-- The setup's windows: the identified main windows that exist.
local function members()
  local found = {}
  for _, p in ipairs(parts) do
    local w = active(p) and window_of(p)
    if w then
      table.insert(found, w)
    end
  end
  return found
end

function self.member(w)
  local p = by_class[w.class]
  return p ~= nil and active(p) and identified(p) == w.address
end

local function unidentified(p)
  return active(p) and window_of(p) == nil
end

function self.sync()
  local hide = not self.shown()
  for p, rule in pairs(rules) do
    local on = hide and unidentified(p)
    if rule:is_enabled() ~= on then
      rule:set_enabled(on)
    end
  end
end

local function changed()
  hl.dispatch(hl.dsp.event(window_event))
end

local function hidden(w)
  return w.workspace ~= nil and w.workspace.name == workspace
end

local function here(w)
  local target = hl.get_active_workspace()
  return target ~= nil and w.workspace ~= nil and w.workspace.name == target.name
end

-- A floating window can retain off-screen coordinates after a workspace move.
local function offscreen(w)
  local monitor = w.monitor
  if not w.floating or monitor == nil then
    return false
  end
  local at, size = w.at, w.size
  return at.x + size.x <= monitor.x or at.x >= monitor.x + monitor.width
    or at.y + size.y <= monitor.y or at.y >= monitor.y + monitor.height
end

local function move(w, target)
  hl.dispatch(hl.dsp.window.move({ workspace = target, follow = false, window = w }))
end

-- Moves `windows` that are not on the active workspace to it.
local function bring(windows)
  local target = hl.get_active_workspace()
  for _, w in ipairs(windows) do
    if not here(w) then
      move(w, target)
    end
  end
end

-- Where the setup's windows are: "hidden", "here" (shown, all on
-- the active workspace and on-screen) or "elsewhere".
function self.windows()
  if not self.shown() then
    return "hidden"
  end
  for _, w in ipairs(members()) do
    if not here(w) or offscreen(w) then
      return "elsewhere"
    end
  end
  return "here"
end

function self.show()
  set_shown(true)
  self.sync()
  local windows = members()
  bring(windows)
  for _, w in ipairs(windows) do
    if here(w) and offscreen(w) then
      hl.dispatch(hl.dsp.window.center({ window = w }))
    end
  end
end

function self.hide()
  set_shown(false)
  self.sync()
  for _, w in ipairs(members()) do
    if not hidden(w) then
      move(w, workspace)
    end
  end
end

-- Hides the windows when they are shown here, else shows them
-- here.
function self.toggle()
  if self.windows() == "here" then
    self.hide()
  else
    self.show()
  end
  return self.windows()
end

-- Closing a setup window would end the whole setup, so hide the
-- setup's windows instead.
function self.close_or_hide()
  local w = hl.get_active_window()
  if w and self.member(w) then
    self.hide()
  else
    hl.dispatch(hl.dsp.window.close())
  end
end

-- The workspace a setup window other than `except` is shown on.
local function shown_on(except)
  for _, w in ipairs(members()) do
    if w.address ~= except.address and not hidden(w) then
      return w.workspace
    end
  end
  return nil
end

-- Puts a setup window where the setup's windows are: floating,
-- parked while hidden, and while shown on the workspace the
-- others are shown on (else the active one).
local function place(w)
  if not w.floating then
    hl.dispatch(hl.dsp.window.float({ action = "enable", window = w }))
  end
  if not self.shown() then
    if not hidden(w) then
      move(w, workspace)
    end
  else
    local target = shown_on(w) or hl.get_active_workspace()
    if target ~= nil and (w.workspace == nil or w.workspace.name ~= target.name) then
      move(w, target)
    end
  end
end

-- A window the parking rule parked that isn't the setup's (one of
-- its programs started by hand while a setup window wasn't
-- identified yet) goes where it would have opened: the active
-- workspace, focused.
local function unpark(w)
  bring({ w })
  hl.dispatch(hl.dsp.focus({ window = w }))
end

-- Makes `w` its part's setup window if it is its main window and
-- that part's isn't identified; true if it did.
local function identify(w)
  local p = by_class[w.class]
  if not (p ~= nil and is_main_window(w) and unidentified(p)) then
    return false
  end
  save(p, w.address)
  place(w)
  self.sync()
  changed()
  return true
end

-- The part `w` is identified as the window of, if it is a setup
-- window.
local function identified_as(w)
  for _, p in ipairs(parts) do
    if identified(p) == w.address then
      return p
    end
  end
  return nil
end

local function forget(p)
  save(p, nil)
  self.sync()
  changed()
end

-- After a config reload or a Hyprland restart: parts whose window
-- isn't identified (addresses change with a restart) identify it
-- among the windows that exist.
for _, w in ipairs(hl.get_windows()) do
  identify(w)
end

-- Whether `title` is the main-window title the setup expects of
-- the part of `class`.
function self.recognizes(class, title)
  local p = by_class[class]
  return p ~= nil and title_matches(p, title)
end

-- Titles of the windows of `class` from the setup's processes
-- that look like a part's main window (not transient, modal or a
-- dialog) but aren't identified as the setup's, one per line.
-- For a part that opens no other such window while starting, a
-- sign that its main window's title isn't what the setup expects
-- (vtuber.sh: part_wait_window).
function self.unrecognized(class)
  local titles = {}
  for _, w in ipairs(hl.get_windows()) do
    if w.class == class and not (w.transient or w.modal or w.dialog)
      and not self.member(w) and in_setup(w.pid) then
      table.insert(titles, w.title)
    end
  end
  return table.concat(titles, "\n")
end

hl.on("window.open", function(w)
  if identify(w) then
    return
  end
  if hidden(w) and not self.member(w) then
    unpark(w)
  end
  if by_class[w.class] ~= nil and in_setup(w.pid) then
    -- For part_wait_window: see unrecognized().
    changed()
  end
end)

-- A setup window that stops being its part's main window (a
-- change of class, title or traits) is an ordinary window from
-- then on; a window that becomes one is identified as at open.
hl.on("window.update_rules", function(w)
  local p = identified_as(w)
  if p ~= nil then
    if p.class ~= w.class or not is_main_window(w) then
      forget(p)
      if hidden(w) then
        unpark(w)
      end
    end
  elseif by_class[w.class] ~= nil then
    identify(w)
  end
end)

-- The program recreating its main window: the next one is
-- identified as at startup.
hl.on("window.destroy", function(w)
  local p = identified_as(w)
  if p ~= nil then
    forget(p)
  elseif by_class[w.class] ~= nil then
    -- For part_wait_window: unrecognized() changes.
    changed()
  end
end)

self.sync()
return self
