local ffi = require("ffi")
local root = assert(arg[0]:match("^(.*)/[^/]+$"))
package.path = root .. "/?.lua;" .. package.path
local wayland = require("wayland")
local control = require("control")

ffi.cdef[[
int usleep(unsigned int);
char *strerror(int error);
]]

local function displays()
    local by_name = wayland.outputs()
    local names = {}
    for name in pairs(by_name) do names[#names + 1] = name end
    table.sort(names)
    return names, by_name
end

local previous_dim = {}
local surroundings = { active = false, dim = 25 }

local function report(name, dim)
    return ("%s at %d%% of normal brightness"):format(name, 100 - dim)
end

local function handle(command, name, value)
    local names, available = displays()
    if command == "status" and name == "" then
        local lines = {}
        for _, display in ipairs(names) do
            lines[#lines + 1] = report(display, wayland.get(available[display]))
        end
        return #lines == 0 and "No connected displays" or table.concat(lines, "\n")
    end
    if command == "stop" or (command == "off" and name == "") then
        surroundings.active = false
        wayland.set(0, 0)
        return "Cinema dimming off"
    end

    if command:sub(1, 7) == "around-" then
        local viewing = available[name]
        if not viewing then return nil, ("Display %q is not connected. Run cinema list."):format(name) end
        if #names < 2 then return nil, "Cinema mode needs at least two displays." end

        if command == "around-toggle" then
            surroundings.active = not surroundings.active
        else
            local step = value == "" and 10 or tonumber(value)
            if not step or step < 0 or step > 100 or step % 1 ~= 0 then
                return nil, "Brightness steps must be whole percentages from 0 to 100."
            end
            if command == "around-brighter" then step = -step end
            surroundings.dim = math.max(0, math.min(100, surroundings.dim + step))
            surroundings.active = true
        end

        if not surroundings.active then
            wayland.set(0, 0)
            return "Cinema dimming off"
        end
        if wayland.around(viewing, surroundings.dim) < 0 then
            return nil, "Could not update the viewing display."
        end
        return ("%s at normal brightness, other displays at %d%%"):format(name, 100 - surroundings.dim)
    end

    local output = available[name]
    if not output then
        return nil, ("Display %q is not connected. Run cinema list."):format(name)
    end
    local current = wayland.get(output)
    if command == "status" then return report(name, current) end

    local dim
    if command == "toggle" then
        dim = current == 0 and (previous_dim[name] or 25) or 0
    elseif command == "off" then
        dim = 0
    else
        local amount = tonumber(value)
        if value == "" and command ~= "set" then amount = 10 end
        if not amount or amount < 0 or amount > 100 or amount % 1 ~= 0 then
            return nil, "Brightness and step values must be whole percentages from 0 to 100."
        end
        if command == "set" then
            dim = 100 - amount
        else
            local step = command == "dimmer" and amount or -amount
            dim = math.max(0, math.min(100, current + step))
        end
    end

    if wayland.set(output, dim) < 0 then
        return nil, "The Wayland session disconnected."
    end
    if dim > 0 then previous_dim[name] = dim end
    return report(name, dim)
end

local commands = {
    toggle = true, off = true, brighter = true,
    dimmer = true, set = true, status = true, stop = true,
    ["around-toggle"] = true,
    ["around-brighter"] = true, ["around-dimmer"] = true,
}

local function serve(server)
    local initialized, message = pcall(wayland.open)
    local opened = initialized and message == nil
    while true do
        local client = control.accept(server, opened and wayland or nil)
        if client == -1 then break end
        if client >= 0 then
            local packet = control.read(client)
            local command, name, value
            if packet then command, name, value = packet:match("^([^\n]+)\n([^\n]*)\n([^\n]*)$") end
            local output, failure
            if not opened then
                failure = tostring(message)
            elseif commands[command] then
                local handled
                handled, output, failure = pcall(handle, command, name, value)
                if not handled then failure, output = tostring(output), nil end
            else
                failure = "Invalid cinema command."
            end
            local reply = (output and "0\n" or "1\n") .. (output or failure)
            control.write(client, reply)
            ffi.C.close(client)
            if not opened or command == "stop" then break end
        end
    end
    ffi.C.close(server)
    wayland.close()
end

local function fail(text)
    io.stderr:write("cinema: ", text, "\n")
    return 1
end

local function request(command, name, value)
    local client = control.open(false)
    if client == -111 or client == -2 then
        if (command == "off" and name == "") or command == "stop" then
            print("Cinema mode off")
            return 0
        end
        local server = control.open(true)
        if server >= 0 then
            local background = control.background()
            if background == 0 then
                serve(server)
                return 0
            end
            ffi.C.close(server)
            if background < 0 then return fail("Could not start the cinema background process.") end
        elseif server ~= -98 then
            return fail(ffi.string(ffi.C.strerror(-server)))
        end
        for _ = 1, 20 do
            client = control.open(false)
            if client >= 0 then break end
            ffi.C.usleep(5000)
        end
    end
    if client < 0 then return fail(ffi.string(ffi.C.strerror(-client))) end
    local packet = table.concat({ command, name, value }, "\n")
    local sent = control.write(client, packet)
    local response = sent and control.read(client)
    ffi.C.close(client)
    if not response then return fail("The cinema background process did not respond.") end
    local code, text = response:match("^([01])\n(.+)$")
    if code == "0" then print(text); return 0 end
    return fail(text or "The cinema background process returned an invalid response.")
end

local function main()
    local command, name, value = arg[1], arg[2] or "", arg[3] or ""
    if command == "--help" or not command then
        print([[
Usage: cinema COMMAND [DISPLAY] [VALUE]

around-toggle DISPLAY           Toggle dimming on the other displays.
around-brighter DISPLAY [STEP]  Brighten the other displays (default 10).
around-dimmer DISPLAY [STEP]    Dim the other displays (default 10).

list                     List connected displays.
toggle DISPLAY           Toggle dimming on the given display.
brighter DISPLAY [STEP]  Brighten by STEP percentage points (default 10).
dimmer DISPLAY [STEP]    Dim by STEP percentage points (default 10).
set DISPLAY PERCENT      Set a display to PERCENT of its normal brightness.
off [DISPLAY]            Restore normal brightness for one or all displays.
status [DISPLAY]         Report brightness for one or all displays.
stop                     Restore all displays and exit the background process.

Use @pointer as DISPLAY to resolve the monitor under the pointer on each command.]])
        return 0
    end
    -- Ignore tracking events from an adapter already loaded before the update.
    if command == "around-follow" then return 0 end
    if command == "list" and not arg[2] then
        local initialized, message = pcall(wayland.open)
        if not initialized or message ~= nil then
            wayland.close()
            return fail(tostring(message))
        end
        local names = displays()
        wayland.close()
        for _, name in ipairs(names) do print(name) end
        return 0
    end
    local accepts_value = command == "brighter" or command == "dimmer" or command == "set"
        or command == "around-brighter" or command == "around-dimmer"
    local needs_name = accepts_value or command == "toggle"
        or command == "around-toggle"
    if not commands[command] or arg[4] or (arg[3] and not accepts_value)
        or (needs_name and name == "") or (command == "set" and value == "")
        or (command == "stop" and arg[2]) or name:find("\n", 1, true) or value:find("\n", 1, true) then
        return fail("Invalid command. See cinema --help.")
    end
    if name == "@pointer" then
        local resolve = dofile(root .. "/pointer.lua")
        local output, error_message = resolve()
        if not output then return fail(error_message) end
        name = output
    end
    return request(command, name, value)
end

os.exit(main())
