-- Distortions of the screen around the cursor: a shallow well that draws it in
-- while Ctrl is held alone, a black hole while Ctrl+Shift is, and while Ctrl+Alt
-- is, the warp that turns 😳 into 🫪, which scrolling resizes. Any other input,
-- or releasing Ctrl, drains them, and only a fresh press of Ctrl brings them
-- back.
--
-- Key events are only used to track which keys are held, in memory. They must
-- never be logged, saved or sent anywhere.
--
-- config/hyprland.nix loads this file after the Cinema adapter: Cinema changes
-- binds.scroll_event_delay while Super is held, and its key listener has to put
-- it back before the one here reads it.

-- Without patches/hyprland-screen-shader-uniforms.patch, as in a Hyprland still
-- running from before it was added, there is no lens.
if hl.set_screen_shader_uniforms == nil then
  return
end

local tuning = {
  -- Seconds Ctrl is held before the shader loads, so shortcuts never load it.
  delay = 0.18,

  -- settle, in each: seconds to grow into the mode, or change to it from
  -- another.

  well = {
    -- How much the picture shrinks at the cursor: to 1 / (1 + depth) of its
    -- size. From about 1.5, shimmer included, it folds over itself.
    depth = 0.6,
    -- Distance at which the pull has faded out, in pixels.
    radius = 340,
    -- How far the depth wavers, as a fraction of it.
    shimmer = 0.04,
    settle = 1.0,
  },

  hole = {
    -- Radius of the Einstein ring, in pixels.
    ring = 135,
    -- Radius of the dark disc, as a fraction of the ring's.
    horizon = 0.52,
    -- Brightness of the light around the ring and the disc, 0 to 1.
    glow = 0.75,
    -- Distance at which the bending has faded out, in ring radii.
    reach = 5.0,
    -- How far the ring wavers, as a fraction of its radius.
    shimmer = 0.02,
    settle = 0.9,
  },

  face = {
    -- How far the face goes from 😳, at 0, to 🫪, at 1.
    strength = 1,
    -- Radius of the face, in pixels: to begin with, and its limits.
    size = 150,
    smallest = 40,
    largest = 500,
    -- What a scroll step multiplies or divides the size by.
    step = 1.12,
    -- Seconds to reach a new size.
    resize = 0.25,
    settle = 0.7,
  },

  -- Seconds to drain.
  drain = 0.45,

  -- Speed of the shimmer; 1 is a swell every few seconds.
  shimmer_speed = 1.0,
}

-- Window classes, in any case, of games that classify() doesn't recognize.
-- `hyprctl activewindow` shows a window's class.
local game_classes = {
  "HytaleClient",
  "org.vinegarhq.Sober",
  "sober",
}

-- Substituted by config/hyprland.nix.
local shader_path = "@shader@"

local RELEASED = 0
-- XKB keycodes.
local CTRL = { [37] = true, [105] = true }
local SHIFT = { [50] = true, [62] = true }
local ALT = { [64] = true, [108] = true }

-- What moves, and where each mode takes it. hyprland-lens.frag draws all modes
-- together, so one gives way to another smoothly. The face's size moves too,
-- on its own: see `face_size`.
local FIELDS = { "depth", "ring", "horizon", "glow", "face" }
local NOTHING = { depth = 0, ring = 0, horizon = 0, glow = 0, face = 0, settle = tuning.drain }
local WELL = { depth = tuning.well.depth, ring = 0, horizon = 0, glow = 0, face = 0, settle = tuning.well.settle }
local HOLE = {
  depth = 0, ring = tuning.hole.ring, horizon = tuning.hole.horizon, glow = tuning.hole.glow, face = 0,
  settle = tuning.hole.settle,
}
local FACE = { depth = 0, ring = 0, horizon = 0, glow = 0, face = tuning.face.strength, settle = tuning.face.settle }

local function within_limits(size)
  return math.min(math.max(size, tuning.face.smallest), tuning.face.largest)
end

-- The size the face has or is moving to. The environment of Hyprland's process
-- carries it across config reloads.
local SIZE_VARIABLE = "HYPRLAND_LENS_FACE_SIZE"
local face_size = within_limits(tonumber(os.getenv(SIZE_VARIABLE)) or tuning.face.size)

-- Seconds of a clock that doesn't jump, in steps of 0.01. Lua has only the CPU
-- time and whole seconds.
local function now()
  local f = io.open("/proc/uptime")
  local text = f:read("l")
  f:close()
  return tonumber(text:match("^%S+"))
end

-- Settings changed for the effect, by key: what they were and what they are
-- set to meanwhile.
local borrowed = {}

local function borrow(settings)
  for key, value in pairs(settings) do
    if borrowed[key] == nil then
      borrowed[key] = { original = hl.get_config(key), value = value }
      hl.config({ [key] = value })
    end
  end
end

-- Leaves alone a setting something else has changed since.
local function give_back(keys)
  for _, key in ipairs(keys) do
    local setting = borrowed[key]
    if setting ~= nil then
      borrowed[key] = nil
      if hl.get_config(key) == setting.value then
        hl.config({ [key] = setting.original })
      end
    end
  end
end

-- Hyprland passes over binds for scrolls that closely follow another.
local INPUT_SETTINGS = { ["binds.scroll_event_delay"] = 0 }
local INPUT_KEYS = { "binds.scroll_event_delay" }
-- What the shader's pointer_position and uniforms_age need to work and to
-- animate.
local RENDER_SETTINGS = {
  ["debug.damage_tracking"] = 0,
  ["debug.vfr"] = false,
  ["decoration.screen_shader"] = shader_path,
}
local RENDER_KEYS = { "decoration.screen_shader", "debug.damage_tracking", "debug.vfr" }

-- A critically damped spring is within 1% of its target after 6.6 / rate.
local SETTLED = 6.6
-- And within 0.3%, less than a pixel of the ring, after 8 / rate.
local GONE = 8

-- Hyprland keeps these until the config is reloaded, for every load of the shader.
hl.set_screen_shader_uniforms({
  shimmer_speed = tuning.shimmer_speed,
  well_radius = tuning.well.radius,
  well_shimmer = tuning.well.shimmer,
  hole_reach = tuning.hole.reach,
  hole_shimmer = tuning.hole.shimmer,
})

-- The motion on screen, or nil. Each of FIELDS, and "size", moves from `from`, at
-- `velocity` per second, to `target` as a critically damped spring of `rate` per
-- second. `age` is how long something had been on screen when it began.
-- hyprland-lens.frag evaluates the same springs, by the same clock: the time
-- since their uniforms were set.
local motion

-- A field's value and velocity `t` seconds into its motion.
local function reached(spring, t)
  local decay = math.exp(-spring.rate * t)
  local offset = spring.from - spring.target
  local pull = spring.velocity + spring.rate * offset
  return spring.target + (offset + pull * t) * decay, (spring.velocity - spring.rate * pull * t) * decay
end

-- Without this, a frame could be drawn with the shader and without the settings
-- it needs, or the reverse.
local function refresh()
  hl.exec_scheduled_prop_refresh_immediately()
end

local function unload()
  motion = nil
  give_back(RENDER_KEYS)
  refresh()
end

-- Moves what is on screen, from the state it has reached, to `target` and
-- `face_size`. Only the first move from nothing loads the shader.
local function move_to(target)
  local t = motion and hl.get_screen_shader_uniforms_age() or 0
  local m = { age = motion and motion.age + t or 0 }
  for _, field in ipairs(FIELDS) do
    local from, velocity = 0, 0
    if motion ~= nil then
      from, velocity = reached(motion[field], t)
    end
    if target == NOTHING and velocity * from > 0 then
      -- Growth stops at once instead of carrying on past the size reached.
      velocity = 0
    end
    m[field] = { from = from, velocity = velocity, target = target[field], rate = SETTLED / target.settle }
  end
  local size, velocity = face_size, 0
  if motion ~= nil then
    size, velocity = reached(motion.size, t)
  end
  m.size = { from = size, velocity = velocity, target = face_size, rate = SETTLED / tuning.face.resize }

  local uniforms = { shown_before = m.age }
  for _, field in ipairs({ "size", table.unpack(FIELDS) }) do
    local spring = m[field]
    uniforms[field .. "_spring"] = { spring.from, spring.velocity, spring.target, spring.rate }
  end
  hl.set_screen_shader_uniforms(uniforms)
  if motion == nil then
    borrow(RENDER_SETTINGS)
    refresh()
  end
  motion = m
end

-- XKB keycodes of the keys held.
local held = {}

local function any_held(keys)
  for code in pairs(keys) do
    if held[code] then
      return true
    end
  end
  return false
end

-- Forgets keys whose release was missed. hl.is_key_down doesn't know the
-- latest event yet inside a listener for it.
local function drop_released(except)
  for code in pairs(held) do
    if code ~= except and not hl.is_key_down(code) then
      held[code] = nil
    end
  end
end

-- "off": nothing on screen, and nothing will be until Ctrl is pressed afresh
-- "waiting": Ctrl is held, for less than `tuning.delay` yet. The shader is loaded
--   only if this follows "draining".
-- "on": `mode`, one of WELL, HOLE and FACE, is on screen or growing
-- "draining"
local state = "off"
local mode
-- Whether Ctrl was pressed afresh during "draining", and nothing has drained the
-- lens since.
local again = false
-- When Ctrl was last pressed afresh.
local pressed_at = 0

-- The mode the keys held ask for, or nil.
local function wanted_mode()
  for code in pairs(held) do
    if not (CTRL[code] or SHIFT[code] or ALT[code]) then
      return nil
    end
  end
  local shift, alt = any_held(SHIFT), any_held(ALT)
  if not any_held(CTRL) or (shift and alt) then
    return nil
  end
  return shift and HOLE or alt and FACE or WELL
end

-- Fires once when set; repeats only in name, so that it can be set again.
local alarm
local watch
-- Whether input is being watched for something that drains the lens.
local armed = false

local function set_alarm(seconds)
  alarm:set_timeout(math.max(math.ceil(seconds * 1000), 1))
end

local function arm()
  armed = true
  borrow(INPUT_SETTINGS)
  watch:set_enabled(true)
end

local function disarm()
  armed = false
  again = false
  give_back(INPUT_KEYS)
  watch:set_enabled(false)
end

local function wait()
  state = "waiting"
  set_alarm(pressed_at + tuning.delay - now())
end

local function grow()
  state = "on"
  mode = wanted_mode()
  move_to(mode)
end

local function drain()
  if not armed then
    return
  end
  disarm()
  if state == "waiting" then
    state = "off"
    alarm:set_enabled(false)
    if motion ~= nil then
      unload()
    end
  elseif state == "on" then
    state = "draining"
    move_to(NOTHING)
    set_alarm(tuning.drain * GONE / SETTLED)
  end
end

local function clear()
  disarm()
  state = "off"
  alarm:set_enabled(false)
  if motion ~= nil then
    unload()
  end
end

alarm = hl.timer(function()
  alarm:set_enabled(false)
  if state == "waiting" then
    grow()
  elseif state == "draining" then
    if again then
      again = false
      wait()
    else
      state = "off"
      unload()
    end
  end
end, { timeout = 1000, type = "repeat" })
alarm:set_enabled(false)

local function follow_keys()
  local wanted = wanted_mode()
  if wanted == nil then
    drain()
  elseif state == "on" and mode ~= wanted then
    grow()
  end
end

local function resize(factor)
  local size = within_limits(face_size * factor)
  if size == face_size then
    return
  end
  face_size = size
  if state == "on" then
    move_to(FACE)
  end
end

watch = hl.timer(function()
  drop_released()
  follow_keys()
end, { timeout = 200, type = "repeat" })
watch:set_enabled(false)

local function read_start(path, format)
  local f = io.open(path, "rb")
  if f == nil then
    return ""
  end
  local text = f:read(format)
  f:close()
  return text or ""
end

local listed = {}
for _, class in ipairs(game_classes) do
  listed[class:lower()] = true
end

local function classify(w)
  local class = (w.class or ""):lower()
  if class == "steam" then
    return false
  end
  if listed[class] or class:find("^steam_app_") or class == "steam_proton" or class:find("%.exe$") then
    return true
  end
  if (w.pid or 0) <= 0 then
    return false
  end
  local process = "/proc/" .. w.pid
  -- Steam sets these for what it launches, native games included.
  local environment = "\0" .. read_start(process .. "/environ", "a")
  if environment:find("\0SteamAppId=", 1, true) or environment:find("\0SteamGameId=", 1, true) then
    return true
  end
  -- The first mapping is of the executable, whose path Lua can't get from the
  -- "exe" link.
  return read_start(process .. "/maps", "l"):find("/steamapps/", 1, true) ~= nil
end

-- The focused window's address, and whether it is a game.
local focused
local game = false

local function focus(w)
  focused = w and w.address
  game = w ~= nil and classify(w)
  if game then
    clear()
  end
end

-- Closing the last window can leave `focused` behind.
local function game_focused()
  local w = hl.get_active_window()
  if (w and w.address) ~= focused then
    focus(w)
  end
  return game
end

hl.on("window.active", focus)
hl.on("window.class", function(w)
  if w.address == focused then
    focus(w)
  end
end)

hl.on("input.keyboard.key", function(code, _, key_state)
  local pressed = key_state ~= RELEASED
  if pressed and CTRL[code] then
    drop_released(code)
    local fresh = not any_held(CTRL)
    held[code] = true
    if fresh and wanted_mode() ~= nil and not game_focused() then
      pressed_at = now()
      arm()
      if state == "draining" then
        again = true
      else
        wait()
      end
    end
    return
  end
  held[code] = pressed or nil
  follow_keys()
end)

local function bind(input, callback, non_consuming)
  hl.bind(input, callback, {
    non_consuming = non_consuming, dont_inhibit = true, locked = true, submap_universal = true,
  })
end

for _, modifiers in ipairs({ "CTRL", "CTRL + SHIFT", "CTRL + ALT" }) do
  for button = 272, 279 do
    bind(modifiers .. " + mouse:" .. button, drain, true)
  end
end
-- Scrolling sideways leaves the face as it is.
for direction, factor in pairs({ up = tuning.face.step, down = 1 / tuning.face.step, left = 1, right = 1 }) do
  bind("CTRL + mouse_" .. direction, drain, true)
  bind("CTRL + SHIFT + mouse_" .. direction, drain, true)
  bind("CTRL + ALT + mouse_" .. direction, function()
    if not armed or wanted_mode() ~= FACE then
      return { pass_event = true }
    end
    resize(factor)
  end, false)
end

hl.on("config.unload", function()
  clear()
  hl.env(SIZE_VARIABLE, string.format("%.3f", face_size))
end)

-- After a config reload: keys may be held already, and a game focused.
for code = 8, 255 do
  if hl.is_key_down(code) then
    held[code] = true
  end
end
focus(hl.get_active_window())
