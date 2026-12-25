-- A resolver supplies a Wayland output name. The dimming backend is independent
-- of global pointer APIs and doesn't listen for other applications' input.

local function capture(command)
    local pipe = io.popen(command, "r")
    if not pipe then return nil end
    local text = pipe:read("*a")
    pipe:close()
    return text
end

local function active_hyprland()
    local display = (os.getenv("WAYLAND_DISPLAY") or "wayland-0"):match("[^/]+$")
    local known = capture("hyprctl instances 2>/dev/null") or ""
    local instance
    for line in known:gmatch("[^\n]+") do
        local id = line:match("^instance ([%w_%-]+):$")
        if id then instance = id end
        if line:match("^%s*wl socket:%s*(%S+)%s*$") == display then return instance end
    end
end

local function hyprland_output(instance)
    if not instance or not instance:match("^[%w_%-]+$") then return nil end
    local reply = capture("hyprctl -i " .. instance .. " --batch 'cursorpos; monitors' 2>/dev/null") or ""
    local x, y = reply:match("^%s*(-?[%d.]+),%s*(-?[%d.]+)")
    x, y = tonumber(x), tonumber(y)
    if not x or not y then return nil end

    local from = reply:find("\nMonitor ", 1, true)
    while from do
        local following = reply:find("\nMonitor ", from + 1, true)
        local block = reply:sub(from + 1, following and following - 1 or #reply)
        local name = block:match("^Monitor (%S+)")
        local w, h, left, top = block:match("%s(%d+)x(%d+)@[%d.]+ at (-?%d+)x(-?%d+)")
        local scale = tonumber(block:match("\n%s*scale:%s*([%d.]+)"))
        local transform = tonumber(block:match("\n%s*transform:%s*(%d+)"))
        if w and scale and scale > 0 and transform then
            w, h, left, top = tonumber(w), tonumber(h), tonumber(left), tonumber(top)
            if transform % 2 == 1 then w, h = h, w end
            w, h = math.floor(w / scale + 0.5), math.floor(h / scale + 0.5)
            if x >= left and x < left + w and y >= top and y < top + h then return name end
        end
        from = following
    end
end

return function()
    local resolver = os.getenv("CINEMA_POINTER_RESOLVER")
    if resolver and resolver ~= "" then
        local result = capture("'" .. resolver:gsub("'", "'\\''") .. "'")
        if result then
            local output = result:match("^%s*([^%s]+)%s*$")
            if output then return output end
        end
        return nil, "The configured pointer resolver did not return a display name."
    end

    local instance = os.getenv("HYPRLAND_INSTANCE_SIGNATURE")
    if instance and instance ~= "" then
        local output = hyprland_output(instance) or hyprland_output(active_hyprland())
        if output then return output end
        return nil, "Could not resolve the Hyprland display under the pointer."
    end
    return nil, "Define CINEMA_POINTER_RESOLVER for this desktop, or pass a display from cinema list."
end
