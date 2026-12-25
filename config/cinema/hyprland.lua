-- Hyprland bindings, loaded by config/hyprland.nix.
local cinema = "@cinema@"
local function quote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function command(action, output, step)
    hl.exec_cmd(quote(cinema) .. " " .. action .. " " .. quote(output) .. (step and " " .. step or ""))
end

local function run(action, step)
    local monitor = hl.get_monitor_at_cursor()
    if not monitor then return end
    command(action, monitor.name, step)
end

-- Hyprland forwards wheel events that arrive during its bind cooldown.
-- Disable that cooldown only while the Cinema modifier chord is held.
local delay_key = "binds.scroll_event_delay"
local original_delay
local function set_cinema_delay(held)
    if held and original_delay == nil then
        original_delay = hl.get_config(delay_key)
        if original_delay ~= 0 then hl.config({ [delay_key] = 0 }) end
    elseif not held and original_delay ~= nil then
        if original_delay ~= 0 and hl.get_config(delay_key) == 0 then
            hl.config({ [delay_key] = original_delay })
        end
        original_delay = nil
    end
end

local function watch_modifiers()
    local super = hl.is_key_down("Super_L") or hl.is_key_down("Super_R")
    local alt = hl.is_key_down("Alt_L") or hl.is_key_down("Alt_R")
    local control = hl.is_key_down("Control_L") or hl.is_key_down("Control_R")
    set_cinema_delay(super and not alt and not control)
end

hl.on("input.keyboard.key", watch_modifiers)
hl.timer(watch_modifiers, { timeout = 20, type = "repeat" })

hl.on("config.unload", function()
    set_cinema_delay(false)
    hl.exec_cmd(quote(cinema) .. " off")
end)

local function wheel(keys, action, step)
    hl.bind(keys, function() run(action, step) end, { auto_consuming = true })
end

-- Replace the workspace wheel bindings when the adapter is loaded after them.
hl.unbind("SUPER + mouse_up")
hl.unbind("SUPER + mouse_down")
wheel("SUPER + mouse_up", "around-brighter")
wheel("SUPER + mouse_down", "around-dimmer")
wheel("SUPER + SHIFT + mouse_up", "around-brighter", 1)
wheel("SUPER + SHIFT + mouse_down", "around-dimmer", 1)
hl.bind("SUPER + ALT + C", function() run("around-toggle") end)
