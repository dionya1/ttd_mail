if not game:IsLoaded() then game.Loaded:Wait() end
if not getgenv then getgenv = function() return _G end end
if getgenv().__TTDAutoMail then getgenv().__TTDAutoMail.Stop() end

-- ==== CONFIG ==============================================================
-- Edit this block. In a W Service Universal folder there is no settings form,
-- so the script's own config is the one place to change.
--   mingems        send the WHOLE balance once it reaches this number
--   user_receivers one of these is picked at random for every gift
getgenv().AutoMailSettings = getgenv().AutoMailSettings or {
    mingems = "1000000",
    user_receivers = { "Pal04kaa" },
    sendMessage = "gift",
    DisableAccepting = false,
}
-- ==========================================================================

-- W Service (universal folder) adds this table to the script's environment.
-- Outside W Service it is simply nil, so the same file still runs in an executor.
local WS = rawget(getfenv(0), "WService") or (getgenv and getgenv().WService) or nil
local function ws_finish(reason)
    if WS and WS.finish then pcall(WS.finish, reason) end
end
local function ws_track(fields)
    if WS and WS.track then pcall(WS.track, fields) end
end

local DEFAULTS = {
    AutoWalk = true,      -- walk to the Post Office when out of the zone
    CheckInterval = 4,    -- idle poll while out of the zone (s)
    ClaimDelay = 2.5,     -- base pause between claims (s)
    ClaimJitter = 2.0,    -- extra random pause (s)
    DryRun = false,       -- true = log what would be claimed, click nothing
    AntiAfk = true,       -- stop Roblox's 20-minute idle kick

    -- Sending ------------------------------------------------------------
    AutoSend = true,                      -- send gifts when there is something to send
    mingems = "1000000",                  -- start sending once the balance reaches this
    user_receivers = { "" },              -- one receiver is picked at random each send
    sendMessage = "gift",                 -- package message
    SendDelay = 8,                        -- pause before the next send attempt (s)
    SendJitter = 4,                       -- extra random pause before the next send (s)
    DisableAccepting = false,             -- after sending: turn every "Accepting" row to No
                                          -- (the game flags the burst of those remotes: keep off
                                          --  unless you really want packages rejected)
}

-- A config table from getgenv() may hold only a few keys; everything it does
-- not name keeps the default, so a short config never leaves a nil behind.
local Settings = {}
for key, value in pairs(DEFAULTS) do Settings[key] = value end
local custom = getgenv().AutoMailSettings
if type(custom) == "table" then
    for key, value in pairs(custom) do Settings[key] = value end
    getgenv().AutoMailSettings = Settings
end

local Players = game:GetService("Players")
local RS = game:GetService("ReplicatedStorage")
local LP = Players.LocalPlayer
local PathfindingService = game:GetService("PathfindingService")
local MF = require(RS:WaitForChild("MultiboxFramework"))
local Network = MF.Network

local CANARY = "please ban me"

local running = true
local claimedIds = {}
local loggedOnce = {}
local lastSendTry = 0
local finished = false -- set after a gift goes out: no more claiming, no more sending

local function log(...) print("[AutoMail]", ...) end
local function logOnce(key, ...)
    if loggedOnce[key] then return end
    loggedOnce[key] = true
    log(...)
end

-- 1. canary filter ---------------------------------------------------------
-- One narrow wrapper around Fire. It is kept as a global so the loop can
-- re-assert it if the framework ever rebuilds its Network table.
local function ensureFilter()
    local state = getgenv().__TTDCanaryState
    if not state then
        state = { original = Network.Fire, blocked = 0 }
        state.wrapper = function(name, ...)
            if name == CANARY then
                state.blocked = state.blocked + 1
                return
            end
            return state.original(name, ...)
        end
        getgenv().__TTDCanaryState = state
    end
    if Network.Fire ~= state.wrapper then
        Network.Fire = state.wrapper
    end
    return state
end
local canaryState = ensureFilter()

-- 1b. anti-AFK --------------------------------------------------------------
local afkConnection
if Settings.AntiAfk ~= false then
    local VirtualUser = game:GetService("VirtualUser")
    afkConnection = LP.Idled:Connect(function()
        VirtualUser:CaptureController()
        VirtualUser:ClickButton2(Vector2.new())
        log("anti-afk: idle input sent")
    end)
end

-- 2. zone ------------------------------------------------------------------
local zonePart
task.spawn(function()
    while running do
        if not zonePart or not zonePart.Parent then
            zonePart = nil
            local ok, zoneParts = pcall(function() return require(RS:WaitForChild("ZoneParts")) end)
            if ok and type(zoneParts) == "table" then
                local ok2, part = pcall(function() return zoneParts.Wait("PostOfficeZone") end)
                if ok2 and part then zonePart = part end
            end
        end
        task.wait(2)
    end
end)

local function inZone(rootOrPos, inset)
    if not zonePart or not zonePart.Parent or not rootOrPos then return false end
    local pos = typeof(rootOrPos) == "Vector3" and rootOrPos or rootOrPos.Position
    local ok, rel = pcall(function() return zonePart.CFrame:PointToObjectSpace(pos) end)
    if not ok then return false end
    local half = zonePart.Size / 2 - Vector3.one * (inset or 1.5)
    return math.abs(rel.X) <= half.X
        and math.abs(rel.Y) <= half.Y
        and math.abs(rel.Z) <= half.Z
end

local function frameOpen()
    local gui = LP:FindFirstChild("PlayerGui")
    local lobbyGui = gui and gui:FindFirstChild("Lobby")
    local po = lobbyGui and lobbyGui:FindFirstChild("PostOffice")
    return po ~= nil and po.Visible
end

local function getCharacter()
    local char = LP.Character
    if not char then return nil, nil end
    return char:FindFirstChildOfClass("Humanoid"), char:FindFirstChild("HumanoidRootPart")
end

-- 3. walking ---------------------------------------------------------------
local AGENTS = {
    { AgentRadius = 2,   AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4 },
    { AgentRadius = 1.5, AgentHeight = 5, AgentCanJump = true, WaypointSpacing = 4 },
    { AgentRadius = 1,   AgentHeight = 4, AgentCanJump = true, WaypointSpacing = 3 },
}

local function flat(v) return Vector3.new(v.X, 0, v.Z) end

local HAZARD_MARGIN = 2
local hazards, blockerFolder = {}, nil

local function isHazard(part)
    if part == zonePart or not part:IsA("BasePart") then return false end
    if part.CanCollide or not part.CanTouch then return false end
    local parent = part.Parent
    if part.Name == "PortalFill" then return true end
    if part.Name == "Area" and parent and parent.Name == "Lift" then return true end
    if parent and parent.Name == "Zone" then return true end
    if part:FindFirstAncestor("Teleports") or part:FindFirstAncestor("AdminAbuseTeleporters") then
        return math.max(part.Size.X, part.Size.Y, part.Size.Z) >= 3
    end
    return false
end

local function insideBox(cf, size, pos, margin)
    local rel = cf:PointToObjectSpace(pos)
    local half = size / 2 + Vector3.new(margin, margin, margin)
    return math.abs(rel.X) <= half.X and math.abs(rel.Y) <= half.Y and math.abs(rel.Z) <= half.Z
end

local function buildHazards()
    if blockerFolder and blockerFolder.Parent then return end
    local stale = workspace:FindFirstChild("__AutoMailBlockers")
    if stale then stale:Destroy() end
    hazards = {}
    blockerFolder = Instance.new("Folder")
    blockerFolder.Name = "__AutoMailBlockers"
    local map = zonePart:FindFirstAncestor("Lobby") or workspace
    local _, root = getCharacter()
    for _, d in ipairs(map:GetDescendants()) do
        if isHazard(d) then
            table.insert(hazards, { cf = d.CFrame, size = d.Size })
            if not (root and insideBox(d.CFrame, d.Size, root.Position, HAZARD_MARGIN + 2)) then
                local b = Instance.new("Part")
                b.Anchored, b.CanCollide, b.CanTouch = true, true, false
                b.Transparency, b.CastShadow = 1, false
                b.Size = d.Size + Vector3.new(HAZARD_MARGIN, HAZARD_MARGIN, HAZARD_MARGIN) * 2
                b.CFrame = d.CFrame
                b.Parent = blockerFolder
            end
        end
    end
    blockerFolder.Parent = workspace
    log("hazard zones blocked:", #hazards)
end

local function clearHazards()
    if blockerFolder then blockerFolder:Destroy() end
    blockerFolder, hazards = nil, {}
end

local function pathCrossesHazard(waypoints)
    for _, wp in ipairs(waypoints) do
        for _, h in ipairs(hazards) do
            if insideBox(h.cf, h.size, wp.Position, HAZARD_MARGIN) then return true end
        end
    end
    return false
end

local function rayParams()
    local params = RaycastParams.new()
    params.FilterType = Enum.RaycastFilterType.Exclude
    local ignore = { zonePart.Parent }
    if LP.Character then table.insert(ignore, LP.Character) end
    if blockerFolder then table.insert(ignore, blockerFolder) end
    params.FilterDescendantsInstances = ignore
    return params
end

local function groundGoals(root)
    local params = rayParams()
    local bottom = zonePart.Position.Y - zonePart.Size.Y / 2
    local goals = {}
    for _, radius in ipairs({ 4, 5, 3 }) do
        for i = 0, 7 do
            local a = i * math.pi / 4
            local probe = zonePart.Position + Vector3.new(math.cos(a) * radius, 0, math.sin(a) * radius)
            local hit = workspace:Raycast(probe + Vector3.new(0, 15, 0), Vector3.new(0, -60, 0), params)
            if hit and hit.Normal.Y > 0.7 and hit.Position.Y <= bottom + 4 then
                table.insert(goals, hit.Position)
            end
        end
    end
    if #goals == 0 then
        table.insert(goals, Vector3.new(zonePart.Position.X + 5, bottom, zonePart.Position.Z))
    end
    table.sort(goals, function(a, b)
        return flat(a - root.Position).Magnitude < flat(b - root.Position).Magnitude
    end)
    return goals
end

local function findPath(root)
    local goals = groundGoals(root)
    for _, agent in ipairs(AGENTS) do
        for g = 1, math.min(4, #goals) do
            local path = PathfindingService:CreatePath(agent)
            local ok = pcall(function() path:ComputeAsync(root.Position, goals[g]) end)
            if ok and path.Status == Enum.PathStatus.Success
                and not pathCrossesHazard(path:GetWaypoints()) then
                return path, goals[g]
            end
        end
    end
    return nil, goals[1]
end

local function unseat(hum)
    if hum.Sit or hum.SeatPart then
        hum.Sit = false
        hum.Jump = true
        task.wait(0.3)
    end
end

local function followPath(path, hum, root)
    local waypoints = path:GetWaypoints()
    local current, blocked = 1, false
    local conn = path.Blocked:Connect(function(idx)
        if idx >= current then blocked = true end
    end)
    local function finish(result) conn:Disconnect() return result end

    for i = 2, #waypoints do
        current = i
        local wp = waypoints[i]
        if wp.Action == Enum.PathWaypointAction.Jump then hum.Jump = true end
        hum:MoveTo(wp.Position)
        local started, lastPos, lastMove = tick(), root.Position, tick()
        while true do
            if not running then return finish("replan") end
            if hum.Health <= 0 or not root.Parent then return finish("dead") end
            if inZone(root) or frameOpen() then return finish("arrived") end
            if blocked then return finish("replan") end
            if flat(root.Position - wp.Position).Magnitude < 2.5 then break end
            if (root.Position - lastPos).Magnitude > 0.6 then
                lastPos, lastMove = root.Position, tick()
            elseif tick() - lastMove > 0.8 then
                hum.Jump = true
                hum:MoveTo(wp.Position)
            end
            if tick() - lastMove > 3 or tick() - started > 10 then
                return finish("stuck")
            end
            task.wait(0.1)
        end
    end
    return finish((inZone(root) or frameOpen()) and "arrived" or "replan")
end

local function wiggle(hum, root)
    local look = flat(root.CFrame.LookVector)
    if look.Magnitude < 0.1 then look = Vector3.new(0, 0, 1) end
    look = look.Unit
    local side = Vector3.new(-look.Z, 0, look.X) * (math.random() < 0.5 and -1 or 1)
    hum:MoveTo(root.Position - look * 4 + side * 4)
    hum.Jump = true
    task.wait(0.8)
end

local function steerToward(goal, hum, root, seconds)
    local params = rayParams()
    local t = tick()
    while running and tick() - t < seconds and not inZone(root) and not frameOpen() do
        if hum.Health <= 0 or not root.Parent then return end
        local dir = flat(goal - root.Position)
        if dir.Magnitude < 1 then break end
        dir = dir.Unit
        local chosen = dir
        for _, angle in ipairs({ 0, 35, -35, 70, -70, 110, -110 }) do
            local d = CFrame.Angles(0, math.rad(angle), 0):VectorToWorldSpace(dir)
            if not workspace:Raycast(root.Position, d * 5, params) then
                chosen = d
                break
            end
        end
        hum:MoveTo(root.Position + chosen * 8)
        if workspace:Raycast(root.Position - Vector3.new(0, 1.5, 0), chosen * 3, params) then
            hum.Jump = true
        end
        task.wait(0.4)
    end
end

local function walkToPostOffice()
    local hum, root = getCharacter()
    if not hum or not root or not zonePart then return false end
    buildHazards()
    unseat(hum)

    local failures = 0
    local deadline = tick() + 90
    while running and tick() < deadline do
        hum, root = getCharacter()
        if not hum or not root or hum.Health <= 0 then return false end
        if inZone(root) or frameOpen() then return true end
        local path, goal = findPath(root)
        if path then
            logOnce("route", "route found:", #path:GetWaypoints(), "waypoints")
            local result = followPath(path, hum, root)
            if result == "arrived" then
                hum:MoveTo(goal)
                local t = tick()
                while running and tick() - t < 3 and flat(root.Position - goal).Magnitude > 1.5 do
                    task.wait(0.1)
                end
                return inZone(root) or frameOpen()
            end
            if result == "dead" then return false end
            if result == "stuck" then
                failures = failures + 1
                wiggle(hum, root)
            end
        else
            failures = failures + 1
            logOnce("pathfail", "no route from here -- walking straight and steering")
            steerToward(goal, hum, root, 4)
        end
        if failures >= 3 then
            failures = 0
            steerToward(goal, hum, root, 3)
        end
    end
    return inZone(root) or frameOpen()
end

local function findStepOutPoint(root)
    if not zonePart then return nil end
    local params = rayParams()
    local center = zonePart.Position
    local best, bestDistance = nil, nil
    for _, radius in ipairs({ 16, 20, 24, 28, 34 }) do
        for i = 0, 15 do
            local angle = i * math.pi / 8
            local direction = Vector3.new(math.cos(angle), 0, math.sin(angle))
            local probe = Vector3.new(center.X, root.Position.Y + 12, center.Z) + direction * radius
            local ground = workspace:Raycast(probe, Vector3.new(0, -45, 0), params)
            if ground and ground.Normal.Y > 0.6 and not inZone(ground.Position) then
                local delta = flat(ground.Position - root.Position)
                if delta.Magnitude > 1 then
                    local blocked = workspace:Raycast(
                        root.Position + Vector3.new(0, 2, 0),
                        delta.Unit * delta.Magnitude,
                        params
                    )
                    if not blocked and (bestDistance == nil or delta.Magnitude < bestDistance) then
                        best, bestDistance = ground.Position, delta.Magnitude
                    end
                end
            end
        end
        if best then break end
    end
    return best
end

local function walkToPoint(point, timeout)
    local hum, root = getCharacter()
    if not hum or not root then return false end
    local deadline = tick() + (timeout or 20)
    local lastPos, lastMove = root.Position, tick()
    while running and tick() < deadline do
        hum, root = getCharacter()
        if not hum or not root or hum.Health <= 0 then return false end
        if flat(root.Position - point).Magnitude < 3 then return true end
        hum:MoveTo(point)
        task.wait(0.4)
        if (root.Position - lastPos).Magnitude > 0.7 then
            lastPos, lastMove = root.Position, tick()
        elseif tick() - lastMove > 1.2 then
            hum.Jump = true
            lastMove = tick()
        end
    end
    return flat(root.Position - point).Magnitude < 3
end

local function leaveAndReturn()
    local hum, root = getCharacter()
    if not hum or not root then return false end
    local point = findStepOutPoint(root)
    if not point then
        logOnce("noexit", "no clear spot outside the zone to step to.")
        return false
    end
    log("stepping out of the zone...")
    if not walkToPoint(point, 20) then
        logOnce("exitfail", "could not walk out of the zone.")
        return false
    end
    task.wait(0.4 + math.random() * 0.6)
    log("going back in...")
    return walkToPostOffice()
end

-- 4. rendered list ---------------------------------------------------------
local function getReceiveFrame()
    local gui = LP:FindFirstChild("PlayerGui")
    local lobbyGui = gui and gui:FindFirstChild("Lobby")
    local po = lobbyGui and lobbyGui:FindFirstChild("PostOffice")
    if not po or not po.Visible then return nil, nil end
    local rp = po.Menus and po.Menus:FindFirstChild("ReceivePackages")
    if not rp or not rp.Visible then return po, nil end
    return po, rp:FindFirstChild("ScrollingFrame")
end

local function openReceiveTab(po)
    local holder = po.ButtonSelection and po.ButtonSelection:FindFirstChild("Packages")
    local button = holder and holder:FindFirstChild("Packages")
    if not button then return false end
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false end
    local before = getthreadidentity()
    setthreadidentity(2)
    local ok = pcall(function()
        for _, connection in ipairs(connections) do
            connection.Function(button)
            task.wait(0.05 + math.random() * 0.05)
        end
    end)
    setthreadidentity(before)
    return ok
end

local function pendingPackages(scrolling)
    local list = {}
    if not scrolling then return list end
    for _, child in ipairs(scrolling:GetChildren()) do
        if child:IsA("GuiObject") then
            local pkg = child:FindFirstChild("Package")
            local claim = pkg and pkg:FindFirstChild("Options") and pkg.Options:FindFirstChild("Claim")
            if claim and not claimedIds[child.Name] then
                table.insert(list, { id = child.Name, button = claim })
            end
        end
    end
    return list
end

-- 5. claim through the button's own handler --------------------------------
local function pressClaim(button)
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false, "no connections" end
    local before = getthreadidentity()
    setthreadidentity(2)
    local ok, err = pcall(function()
        for _, connection in ipairs(connections) do
            connection.Function(button)
            task.wait(0.05 + math.random() * 0.08)
        end
    end)
    setthreadidentity(before)
    return ok, err
end

local function claimOnce()
    if not running then return false end
    local _, scrolling = getReceiveFrame()
    if not scrolling then return false end
    local pending = pendingPackages(scrolling)
    if #pending == 0 then return false end

    local entry = pending[1]
    if Settings.DryRun then
        log("dry run: would claim", entry.id)
        claimedIds[entry.id] = true
        return true
    end

    local ok, err = pressClaim(entry.button)
    claimedIds[entry.id] = true
    if ok then
        log("claimed", entry.id, "| canary blocked:", canaryState.blocked)
    else
        log("claim failed", entry.id, tostring(err))
    end
    return true
end

-- 6. send -------------------------------------------------------------------
local function getSendFrame()
    local gui = LP:FindFirstChild("PlayerGui")
    local lobbyGui = gui and gui:FindFirstChild("Lobby")
    local po = lobbyGui and lobbyGui:FindFirstChild("PostOffice")
    if not po or not po.Visible then return nil, nil end
    local sp = po.Menus and po.Menus:FindFirstChild("SendPackages")
    if not sp or not sp.Visible then return po, nil end
    return po, sp
end

local function openSendTab(po)
    local holder = po.ButtonSelection and po.ButtonSelection:FindFirstChild("Send")
    local button = holder and holder:FindFirstChild("SendButton")
    if not button then return false end
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false end
    local before = getthreadidentity()
    setthreadidentity(2)
    local ok = pcall(function()
        for _, connection in ipairs(connections) do
            connection.Function(button)
            task.wait(0.05 + math.random() * 0.05)
        end
    end)
    setthreadidentity(before)
    return ok
end

-- Settings tab: the "Accepting ..." rows are Yes/No pairs. Pressing No turns
-- that category off, so the account stops accepting packages.
local function openSettingsTab(po)
    local holder = po:FindFirstChild("SettingsBtn")
    local button = holder and (holder:FindFirstChild("SettingsButton") or holder:FindFirstChild("SettingsPicture", true))
    if not button then return false end
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false end
    local before = getthreadidentity()
    setthreadidentity(2)
    local ok = pcall(function()
        for _, connection in ipairs(connections) do
            connection.Function(button)
            task.wait(0.05 + math.random() * 0.05)
        end
    end)
    setthreadidentity(before)
    return ok
end

local function disableAccepting(po)
    if Settings.DisableAccepting == false then return false end
    local settingsFrame = po.Menus and po.Menus:FindFirstChild("Settings")
    local panel = settingsFrame and settingsFrame:FindFirstChild("Settings")
    if not panel then
        logOnce("nosettings", "Settings panel not found -- accepting left as is.")
        return false
    end
    if not settingsFrame.Visible then
        openSettingsTab(po)
        task.wait(1.2)
    end
    local pressed = 0
    local before = getthreadidentity()
    setthreadidentity(2)
    for _, button in ipairs(panel:GetDescendants()) do
        if button:IsA("GuiButton") and button.Name == "NoButton" then
            local connections = getconnections(button.Activated)
            for _, connection in ipairs(connections) do
                pcall(connection.Function, button)
                task.wait(0.1)
            end
            pressed = pressed + 1
            -- one press every ~2 s: the game flags a burst of these remotes
            task.wait(1.6 + math.random() * 0.8)
        end
    end
    setthreadidentity(before)
    log("accepting off: pressed", pressed, "No buttons")
    return pressed > 0
end

-- Click a button the way the engine does: every Activated handler runs, in
-- its own thread (game handlers can yield while they wait on a dialog).
local function clickButton(button)
    local connections = getconnections(button.Activated)
    if #connections == 0 then return false end
    task.spawn(function()
        local before = getthreadidentity()
        setthreadidentity(2)
        for _, connection in ipairs(connections) do
            pcall(connection.Function, button)
            task.wait(0.08)
        end
        setthreadidentity(before)
    end)
    return true
end

local function chooseReceiver()
    local list = {}
    for _, name in ipairs(Settings.user_receivers or {}) do
        if type(name) == "string" and name:match("%S") then
            table.insert(list, (name:gsub("^%s+", ""):gsub("%s+$", "")))
        end
    end
    if #list == 0 then return nil end
    return list[math.random(1, #list)]
end

local function leaderValue(name)
    local stats = LP:FindFirstChild("leaderstats")
    local value = stats and stats:FindFirstChild(name)
    return value and value.Value or nil
end

local function canSend()
    if finished then return false end
    if Settings.DryRun or Settings.AutoSend == false then return false end
    local amount = tonumber(Settings.mingems)
    if not amount or amount <= 0 then return false end
    local gems = leaderValue("Gems")
    local coins = leaderValue("Coins")
    if not gems or gems < amount then return false end
    if coins and coins < 100 then
        logOnce("nocoins", "not enough coins for the 100-coin fee.")
        return false
    end
    local waitFor = (Settings.SendDelay or 8) + math.random() * (Settings.SendJitter or 4)
    return tick() - lastSendTry >= waitFor
end

-- W Service: an account that starts below the threshold has nothing to send,
-- so it is done immediately -- finish it and let a spare take the slot.
local function finishIfBelowThreshold()
    if not (WS and WS.finish) then return false end
    local need = tonumber(Settings.mingems)
    if not need or need <= 0 then return false end
    local gems
    for _ = 1, 60 do
        gems = leaderValue("Gems")
        if gems ~= nil then break end
        task.wait(0.5)
    end
    if gems == nil then return false end
    if gems >= need then return false end
    local reason = ("only %d gems, need %d"):format(gems, need)
    ws_finish(reason)
    log("finished at start:", reason)
    finished = true
    running = false
    return true
end

-- One gift through the real UI: fill the fields, press Send, wait for the
-- game's confirmation, verify what it says, press Confirm.
local function sendOnce()
    if not running then return false end
    local po, sp = getSendFrame()
    if not sp then return false end

    local receiver = chooseReceiver()
    if not receiver then
        logOnce("norecv", "user_receivers has no names.")
        return false
    end
    -- Everything on the balance goes out in one package.
    local amount = leaderValue("Gems")
    if not amount or amount <= 0 then return false end

    if Settings.DryRun then
        log("dry run: would send", amount, "gems to", receiver)
        lastSendTry = tick()
        return true
    end

    local alert = po.Menus.Alerts.ConfirmSend

    local beforeGems = amount
    local gemBox = sp.YourGems.GemAmount.GemAmount
    local user = sp.SendingFrame.Username
    local msg = sp.SendingFrame.MessageBox
    user.Text = receiver
    msg.Text = Settings.sendMessage or "gift"

    -- The game only arms the gem amount after a real focus/blur cycle on
    -- the box: focus, type, blur, then leave the value in place for the
    -- Send handler to read. Without this the Send click is silently ignored.
    gemBox:CaptureFocus()
    task.wait(0.12)
    gemBox.Text = tostring(amount)
    task.wait(0.12)
    gemBox:ReleaseFocus(true)
    task.wait(0.15)
    gemBox.Text = tostring(amount)
    task.wait(0.1)

    lastSendTry = tick()
    clickButton(sp.SendingFrame.Send.SendButton)

    local started = tick()
    local matched = false
    local info = ""
    while running and tick() - started < 8 do
        if alert.Visible then
            info = alert.Info and alert.Info.Text or ""
            if info:find(receiver, 1, true) and info:find(tostring(amount), 1, true) then
                matched = true
                break
            end
        end
        task.wait(0.15)
    end
    if not matched then
        logOnce("nosend", "no confirmation dialog -- rank limit or rejected target.")
        return false
    end

    clickButton(alert.Options.Confirm)
    task.wait(2.5)

    local gemsAfter = leaderValue("Gems")
    local coinsAfter = leaderValue("Coins")
    local ok = gemsAfter ~= nil and beforeGems ~= nil and gemsAfter < beforeGems
    log((ok and "sent " or "send not confirmed: "), amount, "gems ->", receiver, "| gems:", gemsAfter, "coins:", coinsAfter, "| dialog:", info)
    if not ok then logOnce("sendfail", "gift was not confirmed -- check the dialog text.") end
    ws_track({ Gems = gemsAfter or 0, Coins = coinsAfter or 0, Sent = ok and amount or 0 })
    -- the game leaves the dialog visible with its one-shot handler already
    -- fired; hide it locally before anything else touches the UI
    alert.Visible = false
    task.wait(0.4)
    if ok then
        if Settings.DisableAccepting then
            -- slow, one press every ~2 s: a burst of these remotes is what the
            -- game flags, and it is why this is off by default
            disableAccepting(po)
        end
        local reason = ("sent %d gems to %s"):format(amount, receiver)
        if WS and WS.finish then
            -- W Service: only finish once there is no package left to take.
            -- While packages remain the account keeps working: claim the rest,
            -- and its balance will pass mingems again.
            task.wait(0.3)
            openReceiveTab(po)
            task.wait(0.8)
            local _, scroll = getReceiveFrame()
            local left = scroll and #pendingPackages(scroll) or 0
            if left > 0 then
                log("sent;", left, "package(s) still waiting -- continuing to accept")
            else
                finished = true
                ws_finish(reason)
                log("finished:", reason)
                running = false
            end
        else
            -- plain executor: keep draining. Next time the balance is back
            -- above mingems, the loop sends the whole balance again.
            log("sent; waiting for the balance to pass", tostring(Settings.mingems), "again")
        end
    end
    return true
end

-- 7. loop ------------------------------------------------------------------
getgenv().__TTDAutoMail = {
    Stop = function()
        running = false
        clearHazards()
        if afkConnection then afkConnection:Disconnect() afkConnection = nil end
        log("stopped | canaries blocked this session:", canaryState.blocked)
    end,
    Status = function()
        local hum, root = getCharacter()
        local _, scrolling = getReceiveFrame()
        local gui = LP:FindFirstChild("PlayerGui")
        local lobbyGui = gui and gui:FindFirstChild("Lobby")
        local po = lobbyGui and lobbyGui:FindFirstChild("PostOffice")
        return {
            running = running,
            canaryBlocked = canaryState.blocked,
            inZone = inZone(root),
            zoneFound = zonePart ~= nil,
            frameVisible = scrolling ~= nil,
            pending = scrolling and #pendingPackages(scrolling) or 0,
            position = root and tostring(root.Position) or nil,
            health = hum and hum.Health or nil,
            sendTab = po and po.Menus and po.Menus.SendPackages.Visible or false,
            gems = leaderValue("Gems"),
            coins = leaderValue("Coins"),
        }
    end,
}

task.spawn(function()
    log("started.")
    ws_track({ Gems = leaderValue("Gems") or 0, Coins = leaderValue("Coins") or 0 })
    if finishIfBelowThreshold() then return end
    local walking = false
    local lastTabTry = 0
    local lastExitTry = 0
    while running do
        ensureFilter()
        local hum, root = getCharacter()

        if not zonePart then
            logOnce("nozone", "waiting for the lobby zone part...")
            task.wait(2)
        elseif not root or not hum then
            task.wait(1)
        elseif Settings.AutoWalk and not finished and not (inZone(root) or frameOpen()) then
            if not walking then
                walking = true
                log("walking to the Post Office...")
            end
            walkToPostOffice()
            if inZone(root) or frameOpen() then
                walking = false
                log("arrived at the Post Office.")
            end
            task.wait(0.5)
        else
            walking = false
            local po, scrolling = getReceiveFrame()
            if not po then
                if Settings.AutoWalk and not finished and inZone(root) and tick() - lastExitTry > 12 then
                    lastExitTry = tick()
                    log("frame closed -- stepping out and coming back in.")
                    leaveAndReturn()
                else
                    logOnce("closed", "at the Post Office, waiting for the game to open the frame.")
                end
            else
                -- active tab work
                local hasMail = scrolling and #pendingPackages(scrolling) > 0
                -- send first: once the balance can go out, stop taking mail
                -- until the package is gone, then keep claiming the rest
                if canSend() then
                    if not po.Menus.SendPackages.Visible then
                        openSendTab(po)
                        task.wait(0.6)
                    end
                    if po.Menus.SendPackages.Visible then
                        sendOnce()
                        task.wait(Settings.SendDelay + math.random() * Settings.SendJitter)
                    else
                        logOnce("sendtab", "could not open the Send tab.")
                    end
                elseif scrolling and hasMail then
                    while running and claimOnce() do
                        task.wait(Settings.ClaimDelay + math.random() * Settings.ClaimJitter)
                    end
                elseif not scrolling then
                    if tick() - lastTabTry > 3 then
                        lastTabTry = tick()
                        if openReceiveTab(po) then
                            logOnce("tab", "switched to the Packages (receive) tab.")
                        else
                            logOnce("tabfail", "could not find the Packages tab button.")
                        end
                        task.wait(0.6)
                    else
                        task.wait(0.5)
                    end
                end
            end
            task.wait(Settings.CheckInterval)
        end
    end
end)
